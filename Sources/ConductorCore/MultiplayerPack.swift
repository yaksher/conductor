import Foundation
import zlib

/// Checks the resource claims in a pack before passing it to Git. Git is
/// responsible for validating the object IDs, graph, delta instructions and
/// checksum. The wire size alone cannot bound the work of inflating a pack.
enum MultiplayerPack {
    static let wireLimit = 64 * 1024 * 1024
    private static let expandedLimit = 256 * 1024 * 1024
    private static let objectLimit = 250_000
    private static let depthLimit = 50

    static func validate(_ data: Data, hashBytes: Int) throws {
        guard data.count <= wireLimit else {
            throw MultiplayerGitError("The Git pack exceeds the 64 MiB transfer limit.")
        }
        try data.withUnsafeBytes { raw in
            var reader = Reader(bytes: raw.bindMemory(to: UInt8.self), end: data.count - hashBytes)
            try reader.validate()
        }
    }

    private struct Reader {
        let bytes: UnsafeBufferPointer<UInt8>
        let end: Int
        var offset = 0
        var expanded = 0
        var depths: [Int: Int] = [:]
        var output = [UInt8](repeating: 0, count: 64 * 1024)

        mutating func validate() throws {
            guard end >= 12, bytes.prefix(4).elementsEqual("PACK".utf8) else { throw malformed }
            offset = 4
            let version = try read32()
            let count = try read32()
            guard [2, 3].contains(version), (1...MultiplayerPack.objectLimit).contains(count) else {
                throw malformed
            }
            for _ in 0..<count {
                let start = offset
                var header = try readByte()
                let type = (header >> 4) & 7
                var size = header & 15
                var shift = 4
                while header & 128 != 0 {
                    header = try readByte()
                    let part = header & 127
                    guard shift < Int.bitWidth - 1,
                          part <= (MultiplayerPack.expandedLimit - size) >> shift else { throw tooLarge }
                    size += part << shift
                    shift += 7
                }
                try charge(size)

                let depth: Int
                switch type {
                case 1...4:
                    depth = 0
                case 6:
                    // This protocol sends complete packs with offset deltas.
                    // The offset must identify an earlier object in this pack.
                    let base = try readDeltaBase(from: start)
                    guard let baseDepth = depths[base], baseDepth < MultiplayerPack.depthLimit else { throw malformed }
                    depth = baseDepth + 1
                default:
                    throw malformed
                }
                depths[start] = depth
                try inflateObject(size: size, isDelta: depth > 0)
            }
            guard offset == end else { throw malformed }
        }

        private mutating func read32() throws -> Int {
            var value = 0
            for _ in 0..<4 { value = (value << 8) | (try readByte()) }
            return value
        }

        private mutating func readByte() throws -> Int {
            guard offset < end else { throw malformed }
            defer { offset += 1 }
            return Int(bytes[offset])
        }

        private mutating func readDeltaBase(from start: Int) throws -> Int {
            var byte = try readByte()
            var distance = byte & 127
            while byte & 128 != 0 {
                guard distance < start else { throw malformed }
                byte = try readByte()
                distance = ((distance + 1) << 7) | (byte & 127)
            }
            guard distance > 0, distance <= start - 12 else { throw malformed }
            return start - distance
        }

        private mutating func charge(_ size: Int) throws {
            guard size <= MultiplayerPack.expandedLimit - expanded else { throw tooLarge }
            expanded += size
        }

        private mutating func inflateObject(size: Int, isDelta: Bool) throws {
            guard offset < end, let base = bytes.baseAddress else { throw malformed }
            var stream = z_stream()
            guard inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
                throw malformed
            }
            defer { inflateEnd(&stream) }
            stream.next_in = UnsafeMutablePointer(mutating: base.advanced(by: offset))
            stream.avail_in = UInt32(end - offset)
            var readDeltaSizes = false
            while true {
                let status = output.withUnsafeMutableBufferPointer { buffer in
                    stream.next_out = buffer.baseAddress
                    stream.avail_out = UInt32(buffer.count)
                    return inflate(&stream, Z_NO_FLUSH)
                }
                guard stream.total_out <= size else { throw malformed }
                if isDelta && !readDeltaSizes {
                    var position = 0
                    let available = Int(stream.total_out)
                    _ = try deltaSize(at: &position, available: available)
                    try charge(deltaSize(at: &position, available: available))
                    readDeltaSizes = true
                }
                if status == Z_STREAM_END { break }
                guard status == Z_OK else { throw malformed }
            }
            guard stream.total_out == size else { throw malformed }
            offset += Int(stream.total_in)
        }

        private func deltaSize(at position: inout Int, available: Int) throws -> Int {
            var value = 0
            var shift = 0
            while position < available {
                let byte = Int(output[position])
                position += 1
                let part = byte & 127
                guard shift < Int.bitWidth - 1,
                      part <= (MultiplayerPack.expandedLimit - value) >> shift else { throw tooLarge }
                value += part << shift
                if byte & 128 == 0 { return value }
                shift += 7
            }
            throw malformed
        }

        private var malformed: MultiplayerGitError {
            MultiplayerGitError("The incoming Git pack is malformed or uses an unsupported layout.")
        }

        private var tooLarge: MultiplayerGitError {
            MultiplayerGitError("The expanded Git pack exceeds the 256 MiB transfer limit.")
        }
    }
}

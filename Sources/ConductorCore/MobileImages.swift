import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Image data travels with one mutation. The phone never names a file or receives
/// a reusable upload reference. Serialize raster decoding away from the engine.
actor MobileImageDecoder {
    static let shared = MobileImageDecoder()
    static let bodyLimit = 6 * 1024 * 1024
    static let byteLimit = 4 * 1024 * 1024
    static let countLimit = 3

    func decode(_ images: [String]) throws -> [MobileImage] {
        guard (1...Self.countLimit).contains(images.count) else { throw MobileImageError.invalid }
        var remaining = Self.byteLimit
        return try images.map { url in
            try Task.checkCancellation()
            return try autoreleasepool {
                let type: UTType
                if url.hasPrefix("data:image/png;base64,") { type = .png }
                else if url.hasPrefix("data:image/jpeg;base64,") { type = .jpeg }
                else { throw MobileImageError.invalid }
                let payload = url.drop { $0 != "," }.dropFirst()
                guard let data = Data(base64Encoded: String(payload)), !data.isEmpty, data.count <= remaining else {
                    throw MobileImageError.invalid
                }
                remaining -= data.count
                return try MobileImage(data: data, type: type)
            }
        }
    }
}

enum MobileImageError: Error {
    case invalid, full
}

struct MobileImage: Sendable {
    private let bytes: Data
    private let suffix: String

    fileprivate init(data: Data, type: UTType) throws {
        let invalid = MobileImageError.invalid
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              CGImageSourceGetType(source) as String? == type.identifier,
              CGImageSourceGetCount(source) == 1, CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, (1...2048).contains(width),
              let height = properties[kCGImagePropertyPixelHeight] as? Int, (1...2048).contains(height),
              let raster = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              raster.width == width, raster.height == height,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { throw invalid }

        // Emit only the decoded pixels. Do not persist arbitrary client bytes,
        // appended data or original camera metadata with the transcript.
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil)
        else { throw invalid }
        CGImageDestinationAddImage(destination, raster, nil)
        guard CGImageDestinationFinalize(destination), output.length > 0,
              output.length <= MobileImageDecoder.byteLimit else { throw invalid }
        bytes = output as Data
        suffix = type == .png ? "png" : "jpg"
    }

    /// Called synchronously on the project engine, after consuming the revision.
    /// Retain successful submissions for queued turns, retries and chat history.
    static func submit(_ images: [MobileImage], in storage: URL, enqueue: ([URL]) throws -> Void) throws {
        guard !images.isEmpty else { return try enqueue([]) }
        let fm = FileManager.default
        let folder = storage.appending(path: "MobileImages", directoryHint: .isDirectory)
        if !fm.fileExists(atPath: folder.path) {
            try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        guard try fm.attributesOfItem(atPath: folder.path)[.type] as? FileAttributeType == .typeDirectory
        else { throw MobileImageError.full }
        let existing = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard existing.count + images.count <= 1024 else { throw MobileImageError.full }
        var budget = 256 * 1024 * 1024 - images.reduce(0) { $0 + $1.bytes.count }
        for url in existing {
            let attrs = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
            guard attrs.isRegularFile == true, attrs.isSymbolicLink == false, let size = attrs.fileSize,
                  size <= budget else { throw MobileImageError.full }
            budget -= size
        }
        var files = [URL]()
        do {
            for image in images {
                let file = folder.appending(path: UUID().uuidString + "." + image.suffix)
                try image.bytes.write(to: file, options: .withoutOverwriting)
                files.append(file)
                // Match the provider's local-image checks before recording a
                // message that could otherwise arrive without its attachment.
                guard ProjectArtifact(selectedFile: file)?.availableURL != nil else { throw MobileImageError.full }
            }
            try enqueue(files)
        } catch {
            for file in files { try? fm.removeItem(at: file) }
            throw error
        }
    }
}

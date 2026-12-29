import Darwin
import Foundation
import os
import Security

/// Process-lifetime image. Rust runtime threads may outlive a connection.
struct NativeCodexLibrary: Sendable {
    let open: @convention(c) () -> UInt64
    let send: @convention(c) (UInt64, UnsafePointer<UInt8>?, Int) -> Int32
    let recv: @convention(c) (UInt64, UnsafeMutablePointer<UInt8>?, Int, UnsafeMutablePointer<Int>, UInt32) -> Int32
    let close: @convention(c) (UInt64) -> Int32

    let waitForExit: @convention(c) (UInt64, UInt32) -> Int32

    private static func signedFile(_ url: URL) -> Bool {
        var code: SecStaticCode?
        let flags = SecCSFlags(rawValue: 0)
        guard url.resolvingSymlinksInPath().path == url.path,
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              SecStaticCodeCreateWithPath(url as CFURL, flags, &code) == errSecSuccess, let code else { return false }
        return SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess
    }

    static let bundled = Result {
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        var path = [CChar](repeating: 0, count: Int(size))
        guard _NSGetExecutablePath(&path, &size) == 0 else { throw unavailable }
        return try Self(executable: URL(fileURLWithPath: String(cString: path)),
                        environment: ProcessInfo.processInfo.environment)
    }

    private static let unavailable = CodexTransportError.disconnected(
        "This app does not contain a compatible embedded Codex library.")

    init(executable: URL, environment: [String: String]) throws {
        // A shared process cannot safely mutate its environment for a single session.
        guard CodexTransport.credentialOverrides.isDisjoint(with: environment.keys),
              !environment.keys.contains(where: { $0.hasPrefix("DYLD_") }) else {
            throw CodexTransportError.disconnected("Embedded Codex requires a clean login and library environment.")
        }
        let mac = executable.resolvingSymlinksInPath().deletingLastPathComponent()
        let contents = mac.deletingLastPathComponent()
        let file = contents.appendingPathComponent("Frameworks/libconductor_codex.dylib")
        let helper = file.deletingLastPathComponent().appendingPathComponent("conductor-codex-helper")
        guard mac.lastPathComponent == "MacOS", contents.lastPathComponent == "Contents",
              contents.deletingLastPathComponent().pathExtension == "app",
              Self.signedFile(file), Self.signedFile(helper),
              FileManager.default.isExecutableFile(atPath: helper.path),
              let image = dlopen(file.path, RTLD_LOCAL | RTLD_NOW | RTLD_FIRST) else { throw Self.unavailable }

        func symbol<T>(_ name: String) throws -> T {
            guard let address = dlsym(image, "conductor_codex_" + name) else { throw Self.unavailable }
            return unsafeBitCast(address, to: T.self)
        }
        let version: @convention(c) () -> UInt32 = try symbol("abi_version")
        guard version() == 1 else { throw Self.unavailable }
        open = try symbol("open")
        send = try symbol("send")
        recv = try symbol("recv")
        close = try symbol("close")
        waitForExit = try symbol("wait_for_exit")
    }
}

/// One independent handle. A blocking receive never occupies the actor or
/// the serial writer, so approval replies and steering can always get through.
final class NativeCodexServer: CodexServer, Sendable {
    private let library: NativeCodexLibrary
    private let writer = DispatchQueue(label: "conductor.codex.native.writer")
    private let work = DispatchGroup()
    private let state = OSAllocatedUnfairLock(initialState: (handle: UInt64(0), closed: false))
    private let sink: AsyncStream<Data>.Continuation
    let chunks: AsyncStream<Data>
    private static let limit = 64 * 1024 * 1024

    init(library: NativeCodexLibrary) {
        self.library = library
        (chunks, sink) = AsyncStream.makeStream()
        writer.async(group: work) { [self] in
            let handle = library.open()
            guard handle != 0 else { sink.finish(); return }
            let cancelled = state.withLock {
                if !$0.closed { $0.handle = handle }
                return $0.closed
            }
            if cancelled {
                retire(handle)
            } else {
                DispatchQueue.global(qos: .userInitiated).async(group: work) { [self] in read(handle) }
            }
        }
    }

    private func read(_ handle: UInt64) {
        defer { sink.finish() }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while !state.withLock({ $0.closed }) {
            var length = 0
            let status = buffer.withUnsafeMutableBufferPointer {
                library.recv(handle, $0.baseAddress, $0.count, &length, 30_000)
            }
            switch status {
            case 0:
                guard length > 0, length <= buffer.count else { return }
                var line = Data(buffer.prefix(length))
                guard !line.contains(0x0A) else { return }
                line.append(0x0A)
                sink.yield(line)
                if buffer.count > 128 * 1024 { buffer = [UInt8](repeating: 0, count: 64 * 1024) }
            case 1: continue // idle timeout
            case 2 where length > buffer.count && length <= Self.limit:
                buffer = [UInt8](repeating: 0, count: length)
            default: return
            }
        }
    }

    func write(_ line: Data, completion: @escaping @Sendable (Int32) -> Void) -> (@Sendable () -> Void)? {
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        writer.async(group: work) { [self] in
            guard line.last == 0x0A, line.count - 1 <= Self.limit else { completion(EMSGSIZE); return }
            while let handle = state.withLock({ $0.closed || $0.handle == 0 ? nil : $0.handle }) {
                if cancelled.withLock({ $0 }) { return }
                let status = line.withUnsafeBytes {
                    library.send(handle, $0.bindMemory(to: UInt8.self).baseAddress, line.count - 1)
                }
                // AGAIN guarantees nothing was accepted. Never replay an ambiguous write.
                if status != 1 { completion(status); return }
                Thread.sleep(forTimeInterval: 0.002)
            }
            completion(EPIPE)
        }
        return { cancelled.withLock { $0 = true } }
    }

    func close() {
        let handle = state.withLock {
            $0.closed = true
            defer { $0.handle = 0 }
            return $0.handle
        }
        if handle != 0 { retire(handle) }
        sink.finish()
    }

    private func retire(_ handle: UInt64) {
        _ = library.close(handle)
        // The reader wakes before upstream has reaped its children. Include
        // that cleanup in the same group even when close raced open.
        writer.async(group: work) { [library] in
            while library.waitForExit(handle, 1_000) == 1 {}
        }
    }

    func waitForExit() async {
        await withCheckedContinuation { continuation in
            work.notify(queue: writer) { continuation.resume() }
        }
    }
}

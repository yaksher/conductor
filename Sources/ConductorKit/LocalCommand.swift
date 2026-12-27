import Foundation
import Darwin

struct LocalCommand: Identifiable, Sendable {
    let id = UUID()
    let source: String
    let directory: URL
    let agentID: String?

    // Never present a visually reordered script or let an embedded NUL
    // truncate the argument that reaches the shell.
    static func reviewable(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !text.unicodeScalars.contains {
            $0.properties.isBidiControl || ($0.properties.generalCategory == .control && $0 != "\n" && $0 != "\t")
        }
    }

    func process() -> Process {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/zsh")
        child.arguments = ["-f", "-c", source]
        child.currentDirectoryURL = directory
        child.standardInput = FileHandle.nullDevice
        let allowed = ["HOME", "USER", "LOGNAME", "PATH", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE"]
        child.environment = ProcessInfo.processInfo.environment.filter { allowed.contains($0.key) }
        return child
    }

    struct Output: Sendable {
        static let limit = 64 * 1024
        private(set) var bytes = Data()
        private(set) var truncated = false

        mutating func append(_ data: Data) {
            let space = Self.limit - bytes.count
            if data.count > space { truncated = true }
            bytes.append(data.prefix(space))
        }
    }

    // Poll on a background task so neither a silent command nor a descendant
    // holding a pipe open can prevent cancellation or keep the sheet alive.
    func execute(progress: @Sendable (Output) async -> Void) async throws -> Int32 {
        let child = process()
        let pipe = Pipe()
        child.standardOutput = pipe
        child.standardError = pipe
        let reader = pipe.fileHandleForReading
        defer { try? reader.close() }
        try Task.checkCancellation()
        try child.run()
        var output = Output()
        var lastUpdate = ContinuousClock.now
        var buffer = [UInt8](repeating: 0, count: 16_384)
        var changed = false
        var eof = false
        var drainBudget = Output.limit + 1
        while true {
            if Task.isCancelled {
                if child.isRunning {
                    let pid = child.processIdentifier
                    // Foundation normally gives the child its own process group.
                    // Do not signal a group shared with the app.
                    if pid > 1 && pid != getpgrp() && getpgid(pid) == pid {
                        kill(-pid, SIGKILL)
                    } else if pid > 1 && child.isRunning {
                        kill(pid, SIGKILL)
                    }
                }
                throw CancellationError()
            }
            let running = child.isRunning
            if eof {
                if !running { break }
                try? await Task.sleep(for: .milliseconds(50))
                continue
            }
            var descriptor = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, 0)
            if ready < 0 && errno == EINTR { continue }
            if ready <= 0 {
                if ready < 0 { eof = true }
                if !running { break }
                try? await Task.sleep(for: .milliseconds(30))
            } else {
                let count = read(descriptor.fd, &buffer, buffer.count)
                if count < 0 && errno == EINTR { continue }
                if count <= 0 { eof = true }
                else if !output.truncated {
                    output.append(Data(buffer.prefix(count)))
                    changed = true
                }
                if !running {
                    drainBudget -= max(count, 0)
                    if drainBudget <= 0 { break }
                }
            }
            if changed, ContinuousClock.now - lastUpdate >= .milliseconds(120) {
                await progress(output)
                changed = false
                lastUpdate = .now
            }
        }
        await progress(output)
        return child.terminationStatus
    }
}

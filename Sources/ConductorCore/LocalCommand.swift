import Foundation
import Darwin

package struct LocalCommand: Identifiable, Sendable {
    package let id = UUID()
    package let source: String
    package let directory: URL
    package let agentID: String?

    package init(source: String, directory: URL, agentID: String?) {
        self.source = source
        self.directory = directory
        self.agentID = agentID
    }

    // Never present a visually reordered script or let an embedded NUL
    // truncate the argument that reaches the shell.
    package static func reviewable(_ text: String) -> Bool {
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

    package struct Output: Sendable {
        package static let limit = 64 * 1024
        package private(set) var bytes = Data()
        package private(set) var truncated = false

        package init() {}

        mutating func append(_ data: Data) {
            let space = Self.limit - bytes.count
            if data.count > space { truncated = true }
            bytes.append(data.prefix(space))
        }
    }

    // Poll on a background task so neither a silent command nor a descendant
    // holding a pipe open can prevent cancellation or keep the sheet alive.
    package func execute(bridge: WidgetBridge? = nil, progress: @Sendable (Output) async -> Void) async throws -> Int32 {
        let child = process()
        let pipe = Pipe()
        child.standardOutput = pipe
        child.standardError = pipe
        try bridge?.configure(child, command: self)
        let reader = pipe.fileHandleForReading
        defer { try? reader.close() }
        try Task.checkCancellation()
        try child.run()
        defer {
            if child.isRunning {
                let pid = child.processIdentifier
                if pid > 1 && pid != getpgrp() && getpgid(pid) == pid { kill(-pid, SIGKILL) }
                else if pid > 1 && child.isRunning { kill(pid, SIGKILL) }
            }
        }
        var output = Output()
        var lastUpdate = ContinuousClock.now
        var buffer = [UInt8](repeating: 0, count: 16_384)
        var changed = false
        var eof = false
        var drainBudget = Output.limit + 1
        while true {
            try Task.checkCancellation()
            if child.isRunning { try await bridge?.service() }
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

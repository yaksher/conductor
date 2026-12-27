import Darwin
import Foundation
import Network

/// One SSH process per joined link. A private Unix socket avoids allocating a
/// TCP port, racing another listener or exposing the forward to the local LAN.
final class MultiplayerSSH: Sendable {
    private let process: Process
    private let directory: String
    private var socket: String { directory + "/s" }

    static func arguments(destination: String, socket: String, port: UInt16) throws -> [String] {
        let parts = destination.split(separator: "@", omittingEmptySubsequences: false)
        guard destination.utf8.count <= 320, (1...2).contains(parts.count),
              parts.allSatisfy({ part in
                  !part.isEmpty && part.first != "-" &&
                  part.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) ||
                                        (97...122).contains($0) || "._-".utf8.contains($0) }
              }) else { throw LinkError.sshDestination }
        return ["-F", "/dev/null", "-N", "-T", "-a", "-x", "-o", "BatchMode=yes",
                "-o", "StrictHostKeyChecking=yes", "-o", "ExitOnForwardFailure=yes",
                "-o", "UpdateHostKeys=no", "-o", "ConnectTimeout=10",
                "-L", "\(socket):127.0.0.1:\(port)", "--", destination]
    }

    init(destination: String, port: UInt16) throws {
        var template = Array("/tmp/conductor-ssh.XXXXXXXX".utf8CString)
        guard mkdtemp(&template) != nil else { throw LinkError.ssh }
        directory = String(cString: template)
        process = Process()
        do {
            let args = try Self.arguments(destination: destination, socket: socket, port: port)
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            process.arguments = args
            process.environment = ProcessInfo.processInfo.environment.filter { ["HOME", "SSH_AUTH_SOCK"].contains($0.key) }
            process.currentDirectoryURL = URL(fileURLWithPath: "/")
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
        } catch {
            rmdir(directory)
            throw error
        }
    }

    func endpoint() async throws -> NWEndpoint {
        for _ in 0..<300 {
            try Task.checkCancellation()
            guard process.isRunning else { throw LinkError.ssh }
            if FileManager.default.fileExists(atPath: socket) { return .unix(path: socket) }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw LinkError.ssh
    }

    deinit {
        if process.isRunning { process.terminate() }
        unlink(socket)
        rmdir(directory)
    }
}

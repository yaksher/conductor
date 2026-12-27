import CryptoKit
import Darwin
import Foundation

/// The shell can inspect a read-only journal. Writes go through the running
/// dispatcher, so a shell client cannot directly enqueue a turn or choose its sender.
struct BoardSubmission: Codable, Sendable {
    let id: UUID
    let agentID: String
    let recipient: String?
    let tags: [String]
    let text: String
}

private struct SignedSubmission: Codable {
    let data: Data
    let mac: Data
}

/// Use the user temp directory allowed by Codex workspace-write. There is
/// no listening network port, socket exception, or extra writable project root.
final class ShellMailbox: Sendable {
    let directory: URL
    private let key = SymmetricKey(size: .bits256)

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("conductor-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    deinit { _ = rmdir(directory.path) }

    private func keyData(for agentID: String) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(agentID.utf8), using: key))
    }

    func environment(location: ProjectLocation, agentID: String) -> [String: String] {
        let cli = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("conductorctl")
        return [
            "CONDUCTOR_CTL": cli?.path ?? "conductorctl",
            "CONDUCTOR_ROOT": location.root.path, "CONDUCTOR_DATA": location.storage.path,
            "CONDUCTOR_AGENT": agentID, "CONDUCTOR_OUTBOX": directory.path,
            "CONDUCTOR_MAIL_KEY": keyData(for: agentID).base64EncodedString()
        ]
    }

    func receive() throws -> [BoardSubmission] {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw ConductorError("Conductor could not open the shell mailbox.") }
        defer { close(fd) }
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        var received: [BoardSubmission] = []
        for name in names.lazy.filter({ $0.hasSuffix(".json") }).sorted().prefix(128) {
            guard let id = UUID(uuidString: String(name.dropLast(5))) else { continue }
            let file = openat(fd, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            guard file >= 0 else { continue }
            defer { close(file); unlinkat(fd, name, 0) }
            var info = stat()
            guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_uid == getuid(), info.st_size > 0, info.st_size <= 256 * 1024 else { continue }
            let handle = FileHandle(fileDescriptor: file, closeOnDealloc: false)
            guard let data = try? handle.read(upToCount: Int(info.st_size)),
                  let record = try? JSONDecoder().decode(SignedSubmission.self, from: data),
                  let entry = try? JSONDecoder().decode(BoardSubmission.self, from: record.data),
                  entry.id == id,
                  HMAC<SHA256>.isValidAuthenticationCode(record.mac, authenticating: record.data,
                                                          using: SymmetricKey(data: keyData(for: entry.agentID))) else { continue }
            received.append(entry)
        }
        return received
    }

    static func send(_ request: BoardSubmission, environment env: [String: String]) throws {
        guard let path = env["CONDUCTOR_OUTBOX"], let encoded = env["CONDUCTOR_MAIL_KEY"],
              let key = Data(base64Encoded: encoded), key.count == 32 else {
            throw ConductorError("Run this command in a Conductor agent shell to post a message.")
        }
        let data = try JSONEncoder().encode(request)
        let signed = SignedSubmission(data: data, mac: Data(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key))))
        let url = URL(fileURLWithPath: path).appendingPathComponent(request.id.uuidString + ".json")
        do { try JSONEncoder().encode(signed).write(to: url, options: .atomic) }
        catch { throw ConductorError("The shell mailbox is unavailable. Use the project_board tool for read-only sessions.") }
    }
}

public enum ShellBoard {
    public static let help = """
    Usage   conductorctl [--project PATH] COMMAND [OPTIONS]

      agents [--local] [--json]            List paths, live states and worktrees
      tasks [--ready] [--json]             Read shared Git tickets
      board [--limit N] [--json]           One line per public or addressed post
      post [--tag NAME]... MESSAGE         Post publicly from this agent
      dm PATH [--tag NAME]... MESSAGE      Post publicly and steer the recipient
      doctor                               Check Codex ChatGPT access without generation

    Pass '-' to read the message body from stdin. In a Conductor shell use
    "$CONDUCTOR_CTL" board | grep '#build'. Posting requires the active shell
    identity. Outside a session --project defaults to the current directory.
    """

    public static func run(_ arguments: [String], environment env: [String: String] = ProcessInfo.processInfo.environment,
                           stdin: () -> String = { String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self) }) throws -> String {
        var args = arguments[...]
        let supplied = args.first == "--project"
        if supplied { args = args.dropFirst() }
        let path = supplied ? args.popFirst() : env["CONDUCTOR_ROOT"] ?? FileManager.default.currentDirectoryPath
        guard let path else { throw ConductorError("Expected a project path.") }
        let storage = supplied ? nil : env["CONDUCTOR_DATA"].map { URL(fileURLWithPath: $0) }
        let location = ProjectLocation(root: URL(fileURLWithPath: path), storage: storage)
        guard let command = args.popFirst(), !["-h", "--help", "help"].contains(command) else { return help }
        var raw = false, local = false, ready = false, limit = 100
        var tags: [String] = []
        let target = command == "dm" ? args.popFirst() : nil
        optionLoop: while let flag = args.first {
            switch flag {
            case "--json": raw = true
            case "--local": local = true
            case "--ready": ready = true
            case "--tag":
                args = args.dropFirst()
                guard let tag = args.first else { throw ConductorError("--tag needs a name.") }
                tags.append(tag)
            case "--limit":
                args = args.dropFirst()
                guard let value = args.first, let n = Int(value), (1...50_000).contains(n) else {
                    throw ConductorError("Choose a limit between 1 and 50000.")
                }
                limit = n
            case "--": args = args.dropFirst(); break optionLoop
            default: break optionLoop
            }
            args = args.dropFirst()
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        func json(_ value: some Encodable) throws -> String { String(decoding: try encoder.encode(value), as: UTF8.self) }
        func line(_ text: String) -> String {
            text.components(separatedBy: .controlCharacters).joined(separator: " ")
        }
        if command == "tasks" {
            let tickets: [Ticket]
            if let journal = try? ProjectJournal(storage: location.storage, readOnly: true),
               let session = try journal.load().participation {
                tickets = try journal.cached([Ticket].self, name: session.key) ?? []
            } else {
                tickets = try TicketStore(root: location.root).load()
            }
            return try (ready ? TicketStore.ready(in: tickets) : tickets).map {
                if raw { return try json($0) }
                return [$0.id, $0.status.rawValue, $0.assignee ?? "-", line($0.title)].joined(separator: "\t")
            }.joined(separator: "\n")
        }
        guard ["agents", "board", "post", "dm"].contains(command) else { throw ConductorError(help) }
        let journal = try ProjectJournal(storage: location.storage, readOnly: true)
        let state = try journal.load()
        if command == "board" {
            let dates = ISO8601DateFormatter()
            return try journal.posts(limit: limit, session: state.participation?.key).map { post in
                if raw { return try json(post) }
                let route = post.sender + (post.recipient.map { " → " + $0 } ?? "")
                let tags = post.tags.map { "#" + $0 }.joined(separator: " ")
                return [String(post.sequence), dates.string(from: post.timestamp), route, tags, line(post.text)].joined(separator: "\t")
            }.joined(separator: "\n")
        }
        let remote = try journal.cached([MultiplayerAgent].self, name: "agents") ?? []
        let agent = env["CONDUCTOR_AGENT"].flatMap { state.agents[$0] }
        if command == "agents" {
            let members = state.orderedAgents.filter(state.isCurrentMember) + (local ? [] : remote.map(\.agent))
            return try members.filter { !local || $0.workspaceID == agent?.workspaceID }.map { peer in
                let status = remote.first(where: { $0.id == peer.id })?.status ?? peer.status
                let info = ["path": peer.path, "status": status, "id": peer.id,
                            "role": peer.role.rawValue, "workspace": peer.workspaceID ?? "root", "name": peer.name]
                if raw { return try json(info) }
                return [peer.path, status, peer.role.rawValue, peer.workspaceID ?? "root", line(peer.name)].joined(separator: "\t")
            }.joined(separator: "\n")
        }
        guard !supplied, let agent else { throw ConductorError("Posting requires a current Conductor agent shell.") }
        if command == "dm", target.flatMap({ state.agent($0) }) == nil,
           !remote.contains(where: { $0.id == target || $0.path == target }) {
            throw ConductorError("Unknown recipient. Run agents to list paths.")
        }
        let body = (args.count == 1 && args.first == "-" ? stdin() : args.joined(separator: " ")).trimmed
        guard !body.isEmpty, body.utf8.count <= 32_768, tags.count <= 16, tags.allSatisfy({ $0.utf8.count <= 40 }) else {
            throw ConductorError("Supply a message up to 32 KiB with up to 16 tags of 40 bytes each.")
        }
        let message = BoardSubmission(id: UUID(), agentID: agent.id, recipient: target, tags: tags, text: body)
        try ShellMailbox.send(message, environment: env)
        return "Queued \(message.id.uuidString.lowercased())"
    }
}

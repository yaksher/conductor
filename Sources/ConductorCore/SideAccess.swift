import Darwin
import Foundation

/// Issued only to a running reply. The model cannot choose a checkout or agent.
final class SideAccess: Equatable, Sendable {
    static func == (lhs: SideAccess, rhs: SideAccess) -> Bool { lhs === rhs }
    let read: @Sendable (String, JSONValue) async throws -> String

    init(read: @escaping @Sendable (String, JSONValue) async throws -> String) {
        self.read = read
    }

    init(engine: ProjectEngine, id: UUID, token: UUID) {
        read = { [weak engine] tool, arguments in
            guard let engine else { throw SideChatFailure.isolation }
            return try await engine.sideRead(id, token: token, tool: tool, arguments: arguments)
        }
    }

    // Pin the directory identity, not just a path that could be reused for a
    // different checkout. Open descendants relative to that verified directory.
    struct Checkout: Equatable, Sendable {
        let path: String
        let device: dev_t
        let inode: ino_t

        init?(_ directory: URL) {
            guard directory.isFileURL else { return nil }
            let raw = directory.path
            path = ["/var/", "/tmp/", "/etc/"].contains(where: raw.hasPrefix) ? "/private" + raw : raw
            let fd = Self.openDirectory(path)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0 else { return nil }
            device = info.st_dev
            inode = info.st_ino
        }

        private static func openDirectory(_ path: String) -> Int32 {
            open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        }

        func openFile(_ relative: String) throws -> Int32 {
            let fd = Self.openDirectory(path)
            guard fd >= 0 else { throw SideChatFailure.isolation }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_dev == device, info.st_ino == inode else {
                throw SideChatFailure.isolation
            }
            return openat(fd, relative, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC | O_NOCTTY)
        }
    }

    static let tools: [JSONValue] = [
        ["type": "function", "name": "read_checkout", "deferLoading": false,
         "description": "List a relative directory (use . for root) or read a text file in the attached checkout. Offset in bytes for files or entries for directories.",
         "inputSchema": ["type": "object", "additionalProperties": false, "required": ["path"],
                         "properties": ["path": ["type": "string"], "offset": ["type": "integer", "minimum": 0]]]],
        ["type": "function", "name": "read_chat", "deferLoading": false,
         "description": "Read the attached conversation. Omit before for recent messages, then pass the earliest sequence to page back. To continue a long message, provide its sequence and character offset.",
         "inputSchema": ["type": "object", "additionalProperties": false,
                         "properties": ["before": ["type": "integer", "minimum": 1],
                                        "sequence": ["type": "integer", "minimum": 1],
                                        "offset": ["type": "integer", "minimum": 0]]]]
    ]

    static func read(root: Checkout, path: String, offset: Int) throws -> String {
        let denied = SideChatFailure.isolation
        // Validate separators as the filesystem sees them, even next to combining marks.
        let slash = UInt8(ascii: "/")
        guard offset >= 0, !path.isEmpty, path.utf8.count <= 4096, !path.utf8.contains(0),
              path.utf8.first != slash,
              path == "." || path.utf8.split(separator: slash).allSatisfy({ $0.first != UInt8(ascii: ".") })
        else { throw denied }
        let fd = try root.openFile(path)
        guard fd >= 0 else { throw denied }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_dev == root.device else { close(fd); throw denied }
        if info.st_mode & S_IFMT == S_IFDIR {
            guard let dir = fdopendir(fd) else { close(fd); throw denied }
            defer { closedir(dir) }
            var names = [JSONValue](), skipped = 0
            while let entry = readdir(dir) {
                let name = withUnsafeBytes(of: entry.pointee.d_name) {
                    String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
                }
                guard name.utf8.first != UInt8(ascii: "."),
                      entry.pointee.d_type == DT_REG || entry.pointee.d_type == DT_DIR else { continue }
                if skipped < offset { skipped += 1; continue }
                if names.count == 100 { break }
                names.append(.string(name + (entry.pointee.d_type == DT_DIR ? "/" : "")))
            }
            return JSONValue.array(names).compact
        }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, offset <= info.st_size else { throw denied }
        try file.seek(toOffset: UInt64(offset))
        let data = try file.read(upToCount: 16384) ?? Data()
        guard !data.contains(0) else { throw denied }
        // Keep the next byte offset at a UTF-8 scalar boundary.
        let hasMore = data.count < info.st_size - Int64(offset)
        var bytes = data[...]
        if hasMore {
            for _ in 0..<3 where !bytes.isEmpty && String(data: bytes, encoding: .utf8) == nil {
                bytes = bytes.dropLast()
            }
        }
        guard !hasMore || !bytes.isEmpty, let text = String(data: bytes, encoding: .utf8) else { throw denied }
        let page: JSONValue = ["text": .string(text), "next": hasMore ? .int(offset + bytes.count) : .null]
        return page.compact
    }
}

extension ProjectEngine {
    func sideRoot(_ chat: SideChat) -> SideAccess.Checkout? {
        guard let directory = sideDirectory(chat), let root = SideAccess.Checkout(directory),
              chat.checkout == nil || chat.checkout == root else { return nil }
        return root
    }

    private func sideDirectory(_ chat: SideChat) -> URL? {
        guard !closing, let agent = state.agents[chat.parentID], !agent.retired, mayRun(agent),
              agent.workspaceID == chat.workspaceID else { return nil }
        if let id = agent.workspaceID {
            guard !blockedWorkspaces.contains(id) else { return nil }
            return state.workspace(for: agent)?.git.path
        }
        return agent.role == .worker ? nil : location.root
    }

    fileprivate func sideRead(_ id: UUID, token: UUID, tool: String, arguments: JSONValue) async throws -> String {
        try Task.checkCancellation()
        guard reservedSubagentSlots.contains(token), sideChatTasks[id]?.isCancelled == false,
              let chat = sideChats.first(where: { $0.id == id && $0.isRunning }),
              let root = sideRoot(chat), let fields = arguments.object,
              fields["offset"] == nil || (fields["offset"]?.int ?? -1) >= 0,
              fields["before"] == nil || (fields["before"]?.int ?? 0) > 0 else {
            throw SideChatFailure.isolation
        }
        switch tool {
        case "read_chat":
            if let sequence = arguments["sequence"].int {
                let offset = arguments["offset"].int ?? 0
                guard fields.keys.allSatisfy({ ["offset", "sequence"].contains($0) }),
                      sequence > 0, sequence < Int.max, offset >= 0,
                      let row = try history(chat.parentID, before: Int64(sequence + 1), limit: 1, forUserOnly: chat.forUserOnly).first,
                      row.sequence == sequence else { throw SideChatFailure.isolation }
                let rest = row.text.dropFirst(offset)
                return String(rest.prefix(8192))
            }
            guard fields.keys.allSatisfy({ $0 == "before" }) else { throw SideChatFailure.isolation }
            let before = Int64(arguments["before"].int ?? Int.max)
            let rows = try history(chat.parentID, before: before, limit: 12, forUserOnly: chat.forUserOnly)
            return JSONValue.array(rows.map { row in
                ["sequence": .int(Int(row.sequence)), "role": .string(row.kind.rawValue),
                 "text": .string(String(row.text.prefix(2048))),
                 "more": .bool(!row.text.dropFirst(2048).isEmpty)]
            }).compact
        case "read_checkout":
            guard fields.keys.allSatisfy({ ["path", "offset"].contains($0) }),
                  let path = arguments["path"].string else { throw SideChatFailure.isolation }
            let offset = arguments["offset"].int ?? 0
            let readID = UUID()
            sideWorkspaceUsers[readID] = chat.workspaceID
            defer { sideWorkspaceUsers.removeValue(forKey: readID) }
            let result = try await Task.detached(priority: .utility) {
                try SideAccess.read(root: root, path: path, offset: offset)
            }.value
            try Task.checkCancellation()
            guard reservedSubagentSlots.contains(token), sideChatTasks[id]?.isCancelled == false,
                  sideRoot(chat) == root, sideChats.contains(where: { $0.id == id && $0.isRunning }) else {
                throw SideChatFailure.isolation
            }
            return result
        default: throw SideChatFailure.isolation
        }
    }
}

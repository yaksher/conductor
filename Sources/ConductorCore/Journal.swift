import Darwin
import Foundation
import SQLite3

/// Serialized by ProjectEngine. A shell reader gets a separate read-only handle.
/// Chats stay on disk. The view requests bounded pages and gets only changed rows.
final class ProjectJournal {
    private let db: OpaquePointer
    private let fileLock: Int32
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    // Partial indexes also cover old databases without rewriting any payloads.
    // Cast JSON BLOBs explicitly for SQLite versions with strict JSON typing.
    private static let forUser = """
        COALESCE(json_extract(CAST(payload AS TEXT), '$.audience') = 'user',
            CASE json_extract(CAST(payload AS TEXT), '$.kind')
            WHEN 'direct' THEN json_extract(CAST(payload AS TEXT), '$.author.id') = 'user'
            WHEN 'assignment' THEN json_extract(CAST(payload AS TEXT), '$.linkedAgent') IS NULL
                               AND json_extract(CAST(payload AS TEXT), '$.author') IS NULL
            ELSE json_extract(CAST(payload AS TEXT), '$.kind') IN ('user','assistant','report','problem') END)
        """
    private static let peerReport = """
        json_extract(CAST(payload AS TEXT), '$.kind') = 'report'
        AND json_extract(CAST(payload AS TEXT), '$.linkedAgent') IS NOT 'main'
        """

    init(storage: URL, readOnly: Bool = false) throws {
        var lock: Int32 = -1
        if !readOnly {
            try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            lock = open(storage.appendingPathComponent("writer.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard lock >= 0 else { throw ConductorError("Cannot open the project lock at \(storage.path).") }
            guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
                close(lock)
                throw ConductorError("This project is already running in another Conductor window.")
            }
        }
        var pointer: OpaquePointer?
        let flags = (readOnly ? SQLITE_OPEN_READONLY : (SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE)) | SQLITE_OPEN_NOMUTEX
        let path = storage.appendingPathComponent("conductor.sqlite").path
        guard sqlite3_open_v2(path, &pointer, flags, nil) == SQLITE_OK, let pointer else {
            sqlite3_close(pointer)
            if lock >= 0 { close(lock) }
            throw ConductorError("Cannot open the project database at \(path).")
        }
        db = pointer
        fileLock = lock
        sqlite3_busy_timeout(db, 2000)
        if !readOnly {
            try execute("""
                PRAGMA journal_mode=WAL;
                PRAGMA synchronous=NORMAL;
                CREATE TABLE IF NOT EXISTS project (id INTEGER PRIMARY KEY CHECK (id = 1), payload BLOB NOT NULL);
                CREATE TABLE IF NOT EXISTS entries (
                    seq INTEGER PRIMARY KEY, agent TEXT NOT NULL, item TEXT NOT NULL, payload BLOB NOT NULL,
                    UNIQUE(agent, item)
                );
                CREATE TABLE IF NOT EXISTS deleted_entry_cursor (id INTEGER PRIMARY KEY, seq INTEGER NOT NULL);
                CREATE INDEX IF NOT EXISTS agent_seq ON entries(agent, seq);
                CREATE INDEX IF NOT EXISTS user_entries ON entries(agent, seq) WHERE \(Self.forUser);
                CREATE INDEX IF NOT EXISTS peer_reports ON entries(agent, seq) WHERE \(Self.peerReport);
                CREATE VIRTUAL TABLE IF NOT EXISTS entry_search USING fts5(body, tokenize='unicode61');
                CREATE TABLE IF NOT EXISTS session_cache (
                    name TEXT PRIMARY KEY, payload BLOB NOT NULL
                );
                CREATE TABLE IF NOT EXISTS session_posts (
                    post TEXT PRIMARY KEY, session TEXT NOT NULL, position INTEGER NOT NULL, UNIQUE(session, position)
                );
                CREATE TABLE IF NOT EXISTS human_channels (
                    id TEXT PRIMARY KEY, name TEXT UNIQUE NOT NULL, shared INTEGER NOT NULL DEFAULT 0
                );
                INSERT OR IGNORE INTO human_channels(id,name) VALUES ('general','general');
                CREATE TABLE IF NOT EXISTS human_messages (
                    seq INTEGER NOT NULL, channel TEXT NOT NULL, sender TEXT NOT NULL, uuid TEXT NOT NULL,
                    payload BLOB NOT NULL, publication TEXT UNIQUE, UNIQUE(sender,uuid), PRIMARY KEY(channel,seq)
                );
                CREATE INDEX IF NOT EXISTS human_unpublished ON human_messages(channel,seq) WHERE publication IS NULL;
                CREATE TABLE IF NOT EXISTS human_contacts (
                    owner TEXT NOT NULL, peer TEXT NOT NULL, name TEXT NOT NULL, PRIMARY KEY(owner,peer)
                );
                CREATE TABLE IF NOT EXISTS posts (
                    seq INTEGER PRIMARY KEY, id TEXT UNIQUE NOT NULL, payload BLOB NOT NULL, body TEXT NOT NULL
                );
                """)
        }
    }

    deinit {
        sqlite3_close(db)
        if fileLock >= 0 { close(fileLock) }
    }

    private var failure: ConductorError {
        ConductorError("Project database error. " + String(cString: sqlite3_errmsg(db)))
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure }
    }

    func transaction<T>(_ operation: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try operation()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private enum Parameter { case text(String), int(Int64), data(Data) }

    private func statement(_ sql: String, _ params: [Parameter] = [],
                           row: (OpaquePointer) throws -> Void = { _ in }) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw failure }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, value) in params.enumerated() {
            let index = Int32(offset + 1)
            let result: Int32
            switch value {
            case .text(let text):
                result = text.withCString { sqlite3_bind_text(stmt, index, $0, Int32(text.utf8.count), transient) }
            case .int(let n): result = sqlite3_bind_int64(stmt, index, n)
            case .data(let data):
                result = data.withUnsafeBytes {
                    sqlite3_bind_blob(stmt, index, $0.baseAddress, Int32($0.count), transient)
                }
            }
            guard result == SQLITE_OK else { throw failure }
        }
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_DONE: return
            case SQLITE_ROW: try row(stmt)
            default: throw failure
            }
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, from stmt: OpaquePointer) throws -> T {
        guard let bytes = sqlite3_column_blob(stmt, 0) else { throw failure }
        return try decoder.decode(T.self, from: Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0))))
    }

    func load(initialPrompts: PromptLibrary = .defaults,
              initialMaxWorkers: Int = ProjectSettings.defaultMaxWorkers,
              initialMaxCoordinators: Int = ProjectSettings.defaultMaxCoordinators,
              initialMaxSubagents: Int = ProjectSettings.defaultMaxSubagents) throws -> ProjectState {
        var state: ProjectState?
        try statement("SELECT payload FROM project WHERE id = 1") { state = try decode(ProjectState.self, from: $0) }
        if let state { return state }
        try initialPrompts.validate()
        var initial = ProjectState()
        initial.settings.prompts = initialPrompts
        if ProjectSettings.workerLimitRange.contains(initialMaxWorkers) {
            initial.settings.maxWorkers = initialMaxWorkers
        }
        if ProjectSettings.workerLimitRange.contains(initialMaxCoordinators) {
            initial.settings.maxCoordinators = initialMaxCoordinators
        }
        if ProjectSettings.workerLimitRange.contains(initialMaxSubagents) {
            initial.settings.maxSubagents = initialMaxSubagents
        }
        return initial
    }

    func save(_ state: ProjectState) throws {
        try statement("INSERT OR REPLACE INTO project(id, payload) VALUES(1, ?)", [.data(try encoder.encode(state.forStorage))])
    }

    /// Stable row IDs let completion events replace in-flight output in place.
    @discardableResult func put(_ item: TranscriptItem) throws -> TranscriptItem {
        var saved = item
        try statement("""
            INSERT INTO entries (seq, agent, item, payload)
            VALUES (max(coalesce((SELECT max(seq) FROM entries), 0),
                        coalesce((SELECT seq FROM deleted_entry_cursor WHERE id=1), 0)) + 1, ?, ?, ?)
            ON CONFLICT(agent, item) DO UPDATE SET payload=excluded.payload RETURNING seq
            """, [.text(item.agentID), .text(item.id), .data(try encoder.encode(item))]) {
            saved.sequence = sqlite3_column_int64($0, 0)
        }
        if !item.streaming {
            let identity = [item.author?.name, item.author?.role, item.author?.id, item.author?.model].compactMap { $0 }
            let searchable = ([item.text, item.detail ?? ""] + identity + (item.tags ?? [])).joined(separator: "\n")
            try statement("INSERT OR REPLACE INTO entry_search(rowid, body) VALUES(?, ?)",
                          [.int(saved.sequence), .text(searchable)])
        }
        return saved
    }

    func entry(_ itemID: String, in agentID: String) throws -> TranscriptItem? {
        try entries("SELECT payload, seq FROM entries WHERE agent = ? AND item = ?",
                    [.text(agentID), .text(itemID)]).first
    }

    func lastUserMessage(in id: String) throws -> TranscriptItem? {
        try entries("""
            SELECT payload, seq FROM entries WHERE agent = ?
            AND json_extract(CAST(payload AS TEXT), '$.kind') = 'user'
            ORDER BY seq DESC LIMIT 1
            """, [.text(id)]).first
    }

    // A deleted tail sequence must never be reused by a later message.
    func deleteMessage(_ row: TranscriptItem) throws {
        try statement("""
            INSERT INTO deleted_entry_cursor(id, seq) VALUES(1, ?)
            ON CONFLICT(id) DO UPDATE SET seq=max(seq, excluded.seq)
            """, [.int(row.sequence)])
        try statement("DELETE FROM entry_search WHERE rowid = ?", [.int(row.sequence)])
        try statement("DELETE FROM entries WHERE seq = ? AND agent = ? AND item = ?",
                      [.int(row.sequence), .text(row.agentID), .text(row.id)])
    }

    func peerReports(after sequence: Int64) throws -> [TranscriptItem] {
        try entries("""
            SELECT payload, seq FROM entries WHERE agent = ? AND seq > ? AND \(Self.peerReport)
            AND \(Self.forUser) ORDER BY seq LIMIT 8
            """, [.text(Agent.mainID), .int(sequence)])
    }

    // A negative SQLite LIMIT means unlimited.
    static func checkPageSize(_ limit: Int) throws {
        guard (1...500).contains(limit) else { throw ConductorError("Choose a page size between 1 and 500.") }
    }

    func history(_ agentID: String, before: Int64 = .max, limit: Int = 60,
                 forUserOnly: Bool = false) throws -> [TranscriptItem] {
        try historyPage(agentID, cursor: before, forward: false, limit: limit, forUserOnly: forUserOnly).reversed()
    }

    func history(_ agentID: String, after: Int64, limit: Int = 60,
                 forUserOnly: Bool = false) throws -> [TranscriptItem] {
        try historyPage(agentID, cursor: after, forward: true, limit: limit, forUserOnly: forUserOnly)
    }

    // Seek from the exclusive cursor in agent_seq or user_entries. Other
    // threads and hidden rows can leave arbitrarily large gaps in seq.
    private func historyPage(_ agentID: String, cursor: Int64, forward: Bool, limit: Int,
                             forUserOnly: Bool) throws -> [TranscriptItem] {
        try Self.checkPageSize(limit)
        let filter = forUserOnly && agentID == Agent.mainID ? "AND " + Self.forUser : ""
        let comparison = forward ? ">" : "<"
        let order = forward ? "ASC" : "DESC"
        return try entries("""
            SELECT payload, seq FROM entries WHERE agent = ? AND seq \(comparison) ? \(filter)
            ORDER BY seq \(order) LIMIT ?
            """, [.text(agentID), .int(cursor), .int(Int64(limit))])
    }

    /// The sequence is global across conversations, so one cursor suffices.
    func projectHistory(before: Int64, limit: Int) throws -> [TranscriptItem] {
        try entries("SELECT payload, seq FROM entries WHERE seq < ? ORDER BY seq DESC LIMIT ?",
                    [.int(before), .int(Int64(limit))])
    }

    func search(_ text: String, agentID: String? = nil, limit: Int = 35, forUserOnly: Bool = false) throws -> [TranscriptItem] {
        let tokens = text.prefix(400).split { !$0.isLetter && !$0.isNumber }.prefix(12)
        guard !tokens.isEmpty else { return [] }
        let query = tokens.map { "\"\($0)\"*" }.joined(separator: " AND ")
        var params: [Parameter] = [.text(query)]
        if let agentID { params.append(.text(agentID)) }
        params.append(.int(Int64(limit)))
        let filter = forUserOnly ? "AND (e.agent <> 'main' OR " + Self.forUser + ")" : ""
        // Drive the query from the full-text index in reverse rowid order.
        // Sorting by the joined entries.seq fetches every matching payload
        // before LIMIT, which is costly for common prefixes in large projects.
        return try entries("""
            SELECT e.payload, f.rowid FROM entry_search f CROSS JOIN entries e ON f.rowid = e.seq
            WHERE entry_search MATCH ? \(agentID == nil ? "" : "AND e.agent = ?") \(filter) ORDER BY f.rowid DESC LIMIT ?
            """, params)
    }

    // Recheck the current source even when loading a persisted quote. Never
    // follow the source's own reply chain, which can be arbitrarily deep.
    func canShow(_ reply: ReplyReference, in agentID: String) throws -> Bool {
        let filter = agentID == Agent.mainID ? " AND " + Self.forUser : ""
        guard reply.canDisplay(in: agentID) else { return false }
        var visible = false
        try statement("SELECT 1 FROM entries WHERE agent = ? AND item = ?\(filter)",
                      [.text(agentID), .text(reply.itemID)]) { _ in visible = true }
        return visible
    }

    private func entries(_ sql: String, _ params: [Parameter]) throws -> [TranscriptItem] {
        var items: [TranscriptItem] = []
        try statement(sql, params) { stmt in
            var item = try decode(TranscriptItem.self, from: stmt)
            item.sequence = sqlite3_column_int64(stmt, 1)
            if let reply = item.reply, try !canShow(reply, in: item.agentID) { item.reply = nil }
            items.append(item)
        }
        return items
    }

    func post(_ post: BoardPost, session: String? = nil) throws -> BoardPost {
        var saved = post
        let identity = [post.author?.id, post.author?.name, post.author?.role].compactMap { $0 }
        let body = ([post.sender, post.recipient ?? "", post.text] + identity + post.tags.map { "#" + $0 }).joined(separator: " ")
        try statement("INSERT INTO posts(id, payload, body) VALUES(?, ?, ?) RETURNING seq",
                      [.text(post.id), .data(try encoder.encode(post)), .text(body)]) {
            saved.sequence = sqlite3_column_int64($0, 0)
        }
        if let session {
            try statement("INSERT INTO session_posts(post,session,position) VALUES(?,?,?)",
                          [.text(post.id), .text(session), .int(post.sequence)])
        }
        return saved
    }

    /// Read-only shell clients share the same sanitized directory and ticket
    /// mirror as the app. Never cache credentials, prompts, or invitations.
    func cache<T: Encodable>(_ value: T, as name: String) throws {
        try statement("INSERT OR REPLACE INTO session_cache(name,payload) VALUES(?,?)",
                      [.text(name), .data(try encoder.encode(value))])
    }

    func cached<T: Decodable>(_ type: T.Type, name: String) throws -> T? {
        var result: T?
        try statement("SELECT payload FROM session_cache WHERE name=?", [.text(name)]) {
            result = try decode(type, from: $0)
        }
        return result
    }

    func hasPost(_ id: String) throws -> Bool {
        var found = false
        try statement("SELECT 1 FROM posts WHERE id = ?", [.text(id)]) { _ in found = true }
        return found
    }

    func hostPage(after cursor: Int64) throws -> [BoardPost] {
        var result: [BoardPost] = []
        try statement("""
            SELECT payload,seq FROM posts LEFT JOIN session_posts ON id = post
            WHERE session IS NULL AND seq > ? ORDER BY seq LIMIT 24
            """, [.int(cursor)]) { stmt in
            var post = try decode(BoardPost.self, from: stmt)
            post.sequence = sqlite3_column_int64(stmt, 1)
            result.append(post)
        }
        return result
    }

    func posts(before: Int64 = .max, limit: Int = 100, query: String = "", session: String? = nil) throws -> [BoardPost] {
        var result: [BoardPost] = []
        var params: [Parameter] = [.int(before)]
        if let session { params.append(.text(session)) }
        if !query.isEmpty { params.append(.text(query)) }
        params.append(.int(Int64(limit)))
        try statement("""
            SELECT payload, seq FROM posts LEFT JOIN session_posts ON id = post WHERE seq < ?
            AND session IS \(session == nil ? "NULL" : "?")
            \(query.isEmpty ? "" : "AND instr(lower(body), lower(?)) > 0") ORDER BY seq DESC LIMIT ?
            """, params) { stmt in
            var post = try decode(BoardPost.self, from: stmt)
            post.sequence = sqlite3_column_int64(stmt, 1)
            result.append(post)
        }
        return result.reversed()
    }
}

// Only the authoritative host stores human messages. The journal belongs to
// one project. Joined projects never write into these tables.
extension ProjectJournal {
    func humanContacts(for owner: String) throws -> [HumanChatPerson] {
        var people = [HumanChatPerson]()
        try statement("SELECT peer,name FROM human_contacts WHERE owner=?", [.text(owner)]) {
            people.append(HumanChatPerson(id: String(cString: sqlite3_column_text($0, 0)),
                                          name: String(cString: sqlite3_column_text($0, 1)), connected: false))
        }
        return people
    }

    func humanChannels(for owner: String, people: [HumanChatPerson]) throws -> [HumanChatChannel] {
        var channels = [HumanChatChannel]()
        try statement("SELECT id,name,shared FROM human_channels ORDER BY rowid") {
            channels.append(HumanChatChannel(id: String(cString: sqlite3_column_text($0, 0)),
                                             name: String(cString: sqlite3_column_text($0, 1)), participantIDs: [],
                                             allowsAgents: sqlite3_column_int($0, 2) != 0))
        }
        for peer in people where peer.id != owner {
            let pair = [owner, peer.id].sorted()
            channels.append(HumanChatChannel(id: "dm:" + pair.joined(separator: ":"), name: peer.name,
                                             participantIDs: pair, allowsAgents: false))
        }
        for i in channels.indices {
            let id = channels[i].id
            try statement("SELECT max(seq) FROM human_messages WHERE channel=?", [.text(id)]) {
                channels[i].lastSequence = sqlite3_column_int64($0, 0)
            }
        }
        return channels
    }

    func createHumanChannel(_ channel: HumanChatChannel) throws {
        try statement("INSERT INTO human_channels(id,name) VALUES(?,?)", [.text(channel.id), .text(channel.name)])
    }

    func humanMessages(_ channel: String, before: Int64, limit: Int) throws -> [HumanChatMessage] {
        var page = [HumanChatMessage]()
        try statement("SELECT payload,seq FROM human_messages WHERE channel=? AND seq<? ORDER BY seq DESC LIMIT ?",
                      [.text(channel), .int(before), .int(Int64(min(50, max(1, limit))))]) {
            var message = try decode(HumanChatMessage.self, from: $0)
            message.sequence = sqlite3_column_int64($0, 1)
            page.append(message)
        }
        return page.reversed()
    }

    func saveHumanMessage(_ draft: HumanChatMessage, contacts: [HumanChatPerson]) throws -> (HumanChatMessage, Bool) {
        let key: [Parameter] = [.text(draft.senderID), .text(draft.id.uuidString)]
        var existing: HumanChatMessage?
        try statement("SELECT payload,seq FROM human_messages WHERE sender=? AND uuid=?", key) {
            existing = try decode(HumanChatMessage.self, from: $0)
            existing?.sequence = sqlite3_column_int64($0, 1)
        }
        if let existing {
            guard existing.channelID == draft.channelID, existing.text == draft.text else {
                throw ConductorError("This message ID was already used.")
            }
            return (existing, false)
        }
        for owner in contacts {
            for peer in contacts where peer.id != owner.id {
                try statement("INSERT OR REPLACE INTO human_contacts(owner,peer,name) VALUES(?,?,?)",
                              [.text(owner.id), .text(peer.id), .text(peer.name)])
            }
        }
        var saved = draft
        // Per-channel cursors avoid revealing private activity through gaps in public history.
        try statement("""
            INSERT INTO human_messages(sender,uuid,channel,payload,seq)
            VALUES(?,?,?,?,(SELECT coalesce(max(seq),0)+1 FROM human_messages WHERE channel=?)) RETURNING seq
            """, key + [.text(draft.channelID), .data(try encoder.encode(draft)), .text(draft.channelID)]) {
            saved.sequence = sqlite3_column_int64($0, 0)
        }
        return (saved, true)
    }

    func shareHumanChannel(_ id: String, enabled: Bool) throws {
        try statement("UPDATE human_channels SET shared=? WHERE id=?", [.int(enabled ? 1 : 0), .text(id)])
    }

    // A unique publication UUID on the source row survives toggles and retries.
    // Only named channels and general can satisfy the join. Run in the same
    // transaction as the insert or sharing change, before notifying observers.
    func publishHumanHistory(_ id: String) throws -> [BoardPost] {
        var posts = [BoardPost]()
        try statement("""
            SELECT m.payload,m.seq,c.name FROM human_messages m JOIN human_channels c ON c.id=m.channel
            WHERE m.channel=? AND c.shared=1 AND m.publication IS NULL ORDER BY m.seq
            """, [.text(id)]) { row in
            let message = try decode(HumanChatMessage.self, from: row)
            let channel = String(cString: sqlite3_column_text(row, 2))
            var publication = BoardPost(sender: "\(message.senderName) (\(message.senderID))",
                                        tags: ["chat", channel], text: message.text)
            publication.timestamp = message.date
            publication.author = MessageAuthor(nil, machine: message.senderID)
            posts.append(try post(publication))
            try statement("UPDATE human_messages SET publication=? WHERE channel=? AND seq=?",
                          [.text(publication.id), .text(id), .int(sqlite3_column_int64(row, 1))])
        }
        return posts
    }
}

import Darwin
import Foundation

public enum TicketStatus: String, Codable, CaseIterable, Sendable {
    case todo, inProgress, blocked, review, done, cancelled
}

public struct Ticket: Identifiable, Codable, Hashable, Sendable {
    public var id: String
    public var title: String
    public var details: String
    public var status: TicketStatus
    public var parentID: String?
    public var dependencies: [String]
    public var assignee: String?
    public var labels: [String]
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: String = "t-" + UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(16),
        title: String,
        details: String = "",
        status: TicketStatus = .todo,
        parentID: String? = nil,
        dependencies: [String] = [],
        assignee: String? = nil,
        labels: [String] = []
    ) {
        self.id = id
        self.title = title
        self.details = details
        self.status = status
        self.parentID = parentID
        self.dependencies = dependencies
        self.assignee = assignee
        self.labels = labels
        createdAt = Date()
        updatedAt = createdAt
    }
}

private struct TicketError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
    static func system(_ context: String) -> Self {
        TicketError("\(context) (\(String(cString: strerror(errno)))).")
    }
}

/// Always pass the project's primary checkout. Workers in linked worktrees share this store.
/// Mutations are synchronous and should run away from the main thread.
public struct TicketStore: Sendable {
    private let root: URL
    private let cache = TicketCache()
    private static let byteLimit = 2 * 1024 * 1024

    public init(root: URL) {
        self.root = root.standardizedFileURL.resolvingSymlinksInPath()
    }

    public func load() throws -> [Ticket] {
        try withDirectory(writing: false) { directory in
            guard let directory else { return [] }
            let entries = try cache.snapshot(directory)
            let tickets = entries.mapValues(\.ticket)
            try Self.validate(tickets)
            return tickets.values.sorted {
                $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt < $1.createdAt
            }
        }
    }

    public static func ready(in tickets: [Ticket]) -> [Ticket] {
        let done = Set(tickets.lazy.filter { $0.status == .done }.map(\.id))
        return tickets.filter { $0.status == .todo && $0.dependencies.allSatisfy(done.contains) }
    }

    @discardableResult
    public func save(_ ticket: Ticket, commit: Bool = true) throws -> Ticket {
        try saveBatch([ticket], commit: commit)[0]
    }

    /// References may point forward within a batch. Keep the returned timestamps when
    /// editing a ticket again. A stale caller must reload and merge its changes first.
    @discardableResult
    public func saveBatch(_ tickets: [Ticket], commit: Bool = true) throws -> [Ticket] {
        guard !tickets.isEmpty else { return [] }
        return try withDirectory(writing: true) { directory in
            guard let directory else { throw TicketError("Could not create .conductor/tasks.") }
            let before = try cache.snapshot(directory)
            var merged = before.mapValues(\.ticket)
            var seen = Set<String>()
            let now = Date()
            let saved: [Ticket] = try tickets.map { input in
                var ticket = input
                guard seen.insert(ticket.id).inserted else { throw TicketError("Duplicate ticket \(ticket.id).") }
                ticket.title = ticket.title.trimmingCharacters(in: .whitespacesAndNewlines)
                ticket.labels = ticket.labels.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                if let old = merged[ticket.id] {
                    guard old.createdAt == ticket.createdAt, old.updatedAt == ticket.updatedAt else {
                        throw TicketError("Ticket \(ticket.id) changed. Reload it before saving.")
                    }
                    if ticket == old { return old }
                } else {
                    guard ticket.createdAt == ticket.updatedAt else {
                        throw TicketError("Ticket \(ticket.id) is missing. Reload before saving.")
                    }
                    ticket.createdAt = Self.milliseconds(ticket.createdAt)
                }
                ticket.updatedAt = Self.milliseconds(max(now, ticket.updatedAt.addingTimeInterval(0.001)))
                merged[ticket.id] = ticket
                return ticket
            }
            try Self.validate(merged)
            for ticket in saved where [.inProgress, .review, .done].contains(ticket.status) {
                let previous = before[ticket.id]?.ticket
                if ticket.status != previous?.status || ticket.dependencies != previous?.dependencies,
                   let pending = ticket.dependencies.first(where: { merged[$0]?.status != .done }) {
                    throw TicketError("Ticket \(ticket.id) is waiting for \(pending).")
                }
            }

            let transaction = commit ? try TicketCommit(root: root) : nil
            let encoder = Self.encoder()
            var files: [TicketFile] = []
            defer {
                // Backups must disappear before Git can stage the directory.
                withExtendedLifetime(transaction) {
                    for file in files { file.discardTemporary(in: directory) }
                }
            }
            for ticket in saved {
                let data = try encoder.encode(ticket) + Data([0x0a])
                guard data.count <= Self.byteLimit else { throw TicketError("Ticket \(ticket.id) is too large.") }
                let file = TicketFile(name: ticket.id + ".json", previous: before[ticket.id]?.stamp)
                try file.stage(data, in: directory)
                files.append(file)
            }

            if let transaction, try !transaction.prepare(files) { return saved }
            var installed = 0
            do {
                for file in files {
                    try file.install(in: directory)
                    installed += 1
                }
                try transaction?.publish()
            } catch {
                var failures: [String] = []
                for file in files.prefix(installed).reversed() where !file.restore(in: directory) {
                    failures.append(file.previous == nil ? file.name : "\(file.name) (backup \(file.temporary))")
                }
                if !failures.isEmpty {
                    throw TicketError("Could not restore \(failures.joined(separator: ", ")). \(error.localizedDescription)")
                }
                throw error
            }
            return saved
        }
    }

    private static func validate(_ tickets: [String: Ticket]) throws {
        var aliases = Set<String>()
        var waiting: [String: Int] = [:]
        var dependants: [String: [String]] = [:]
        var roots: [String] = []
        for ticket in tickets.values {
            let id = ticket.id
            guard validID(id), aliases.insert(id.lowercased()).inserted else {
                throw TicketError("Invalid or duplicate ticket ID \(id). Use letters, digits, hyphens and underscores.")
            }
            func singleLine(_ value: String) -> Bool {
                !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                    value.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
            }
            guard singleLine(ticket.title), ticket.title.utf8.count <= 1024,
                  ticket.labels.allSatisfy(singleLine), ticket.assignee.map(singleLine) ?? true,
                  ticket.details.utf8.count <= byteLimit, !ticket.details.utf8.contains(0),
                  ticket.createdAt.timeIntervalSince1970 >= 0,
                  ticket.createdAt <= ticket.updatedAt, ticket.updatedAt.timeIntervalSince1970 < 253_402_300_799
            else { throw TicketError("Invalid title, labels, assignee, details or timestamps for \(id).") }
            guard Set(ticket.dependencies).count == ticket.dependencies.count,
                  Set(ticket.labels.map { $0.lowercased() }).count == ticket.labels.count else {
                throw TicketError("Duplicate dependency or label on \(id).")
            }

            var edges = ticket.dependencies
            if let parent = ticket.parentID { edges.append(parent) }
            for reference in edges {
                guard tickets[reference] != nil else { throw TicketError("\(id) refers to missing ticket \(reference).") }
                dependants[reference, default: []].append(id)
            }
            waiting[id] = edges.count
            if edges.isEmpty { roots.append(id) }
        }
        // Topological traversal also handles deep imported hierarchies without recursion.
        while let id = roots.popLast() {
            waiting.removeValue(forKey: id)
            for child in dependants[id] ?? [] {
                waiting[child, default: 0] -= 1
                if waiting[child] == 0 { roots.append(child) }
            }
        }
        if let id = waiting.keys.min() { throw TicketError("Parent or dependency cycle affects \(id).") }
    }

    fileprivate static func validID(_ id: String) -> Bool {
        func alphanumeric(_ c: UInt8) -> Bool {
            (48...57).contains(c) || (65...90).contains(c) || (97...122).contains(c)
        }
        guard let first = id.utf8.first, alphanumeric(first), id.utf8.count <= 80 else { return false }
        return id.utf8.allSatisfy { alphanumeric($0) || $0 == 45 || $0 == 95 }
    }

    // Normalize dates before returning a ticket so optimistic locking survives a JSON round trip.
    private static func milliseconds(_ date: Date) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 * 1000).rounded() / 1000)
    }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var value = encoder.singleValueContainer()
            let ticks = Int64((date.timeIntervalSince1970 * 1000).rounded())
            let seconds = Date(timeIntervalSince1970: Double(ticks / 1000)).ISO8601Format()
            try value.encode(seconds.dropLast() + String(format: ".%03dZ", Int(ticks % 1000)))
        }
        return encoder
    }

    fileprivate static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text) {
                return milliseconds(date)
            }
            return try Date.ISO8601FormatStyle().parse(text)
        }
        return decoder
    }

    /// Lock the directory itself so a read never leaves a lockfile in the repository.
    /// Resolve every path below the chosen project with no-follow openat calls.
    private func withDirectory<T>(writing: Bool, _ action: (Int32?) throws -> T) throws -> T {
        guard root.isFileURL else { throw TicketError("Choose a local project folder.") }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var fd = open(root.path, flags)
        guard fd >= 0 else { throw TicketError.system("Cannot open project") }
        defer { close(fd) }
        for name in [".conductor", "tasks"] {
            if writing, mkdirat(fd, name, 0o755) < 0, errno != EEXIST {
                throw TicketError.system("Cannot create \(name)")
            }
            let next = openat(fd, name, flags)
            if next < 0 {
                if !writing, errno == ENOENT { return try action(nil) }
                throw TicketError.system("Cannot safely open \(name)")
            }
            close(fd)
            fd = next
        }
        while flock(fd, writing ? LOCK_EX : LOCK_SH) != 0 {
            if errno != EINTR { throw TicketError.system("Cannot lock tickets") }
        }
        return try action(fd)
    }

    fileprivate static func read(_ name: String, in directory: Int32, stamp: TicketStamp) throws -> Ticket {
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw TicketError.system("Cannot open \(name)") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, TicketStamp(info) == stamp, info.st_size <= byteLimit,
              let data = try file.read(upToCount: byteLimit + 1), data.count == info.st_size else {
            throw TicketError("Unreadable, changed or oversized ticket \(name).")
        }
        do {
            return try decoder().decode(Ticket.self, from: data)
        } catch {
            throw TicketError("Cannot decode .conductor/tasks/\(name). \(error.localizedDescription)")
        }
    }
}

private struct TicketStamp: Equatable {
    let inode: ino_t
    let mode: mode_t
    let length: off_t
    let changed: timespec
    let modified: timespec

    init(_ info: stat) {
        inode = info.st_ino
        mode = info.st_mode
        length = info.st_size
        changed = info.st_ctimespec
        modified = info.st_mtimespec
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.inode == rhs.inode && lhs.mode == rhs.mode && lhs.length == rhs.length &&
            lhs.changed.tv_sec == rhs.changed.tv_sec && lhs.changed.tv_nsec == rhs.changed.tv_nsec &&
            lhs.modified.tv_sec == rhs.modified.tv_sec && lhs.modified.tv_nsec == rhs.modified.tv_nsec
    }

    static func inspect(_ name: String, in directory: Int32) throws -> Self? {
        var info = stat()
        if fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return nil }
            throw TicketError.system("Cannot inspect \(name)")
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            throw TicketError("\(name) must be a regular, unlinked ticket file.")
        }
        return TicketStamp(info)
    }
}

/// Metadata checks keep repeated reads of large projects off the JSON decoding path.
private final class TicketCache: @unchecked Sendable {
    struct Entry {
        let stamp: TicketStamp
        let ticket: Ticket
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    func snapshot(_ directory: Int32) throws -> [String: Entry] {
        lock.lock()
        defer { lock.unlock() }
        let fd = dup(directory)
        guard fd >= 0 else { throw TicketError.system("Cannot read ticket directory") }
        guard let iterator = fdopendir(fd) else {
            close(fd)
            throw TicketError.system("Cannot enumerate tickets")
        }
        defer { closedir(iterator) }
        var current: [String: Entry] = [:]
        current.reserveCapacity(entries.count)
        while true {
            errno = 0
            guard let entry = readdir(iterator) else {
                if errno != 0 { throw TicketError.system("Cannot enumerate tickets") }
                break
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
            }
            guard name.lowercased().hasSuffix(".json") else { continue }
            let id = String(name.dropLast(5))
            guard TicketStore.validID(id), name == "\(id).json",
                  let stamp = try TicketStamp.inspect(name, in: directory) else {
                throw TicketError("Unexpected ticket filename \(name).")
            }
            if let previous = entries[id], previous.stamp == stamp {
                current[id] = previous
            } else {
                let ticket = try TicketStore.read(name, in: directory, stamp: stamp)
                guard ticket.id == id else { throw TicketError("Ticket ID does not match \(name).") }
                current[id] = Entry(stamp: stamp, ticket: ticket)
            }
        }
        entries = current
        return current
    }
}

private final class TicketFile {
    let name: String
    let temporary = ".pending-" + UUID().uuidString
    let previous: TicketStamp?
    private var installed: TicketStamp?
    private var retainBackup = false

    init(name: String, previous: TicketStamp?) {
        self.name = name
        self.previous = previous
    }

    func stage(_ data: Data, in directory: Int32) throws {
        let permissions = previous.map { $0.mode & 0o666 } ?? 0o644
        let fd = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, permissions)
        guard fd >= 0 else { throw TicketError.system("Cannot stage \(name)") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try file.write(contentsOf: data)
            try file.close()
        } catch {
            discardTemporary(in: directory)
            throw error
        }
    }

    func install(in directory: Int32) throws {
        guard try TicketStamp.inspect(name, in: directory) == previous else {
            throw TicketError("\(name) changed during the transaction. Reload and try again.")
        }
        let mode = previous == nil ? RENAME_EXCL : RENAME_SWAP
        guard renameatx_np(directory, temporary, directory, name, UInt32(mode)) == 0 else {
            throw TicketError.system("Cannot install \(name)")
        }
        installed = try? TicketStamp.inspect(name, in: directory)
    }

    func restore(in directory: Int32) -> Bool {
        // An external editor could have raced a failed ref update. Preserve
        // both versions rather than rolling back over newer work.
        guard let installed, (try? TicketStamp.inspect(name, in: directory)) == installed else {
            retainBackup = previous != nil
            return false
        }
        if previous == nil { return unlinkat(directory, name, 0) == 0 }
        retainBackup = renameat(directory, temporary, directory, name) != 0
        return !retainBackup
    }

    func discardTemporary(in directory: Int32) {
        if !retainBackup { unlinkat(directory, temporary, 0) }
    }
}

/// Hold Git's index lock through publication. Build the commit from HEAD in a
/// disposable index, then apply the *same* entries to a copy of the user's index.
/// An unrelated staged edit never enters our tree, even if it shares a directory
/// with an edited ticket. No checkout, hooks, shell, clean filters or signing.
private final class TicketCommit {
    private static let prefix = ".conductor/tasks/"
    private let git: GitCommand
    private let admin: URL
    private let directory: Int32
    private let parent: String
    private let tree: String
    private var replacement: TicketFile?
    private var commit: String?

    init(root: URL) throws {
        let git = try GitCommand(root: root)
        let metadata = try git.run([
            "rev-parse", "--show-toplevel", "--absolute-git-dir", "HEAD^{commit}", "HEAD^{tree}"
        ]).text.components(separatedBy: "\n")
        guard metadata.count == 4, let location = realpath(root.path, nil) else {
            throw TicketError("Open a Git project with an initial commit before saving tickets.")
        }
        defer { free(location) }
        guard metadata[0] == String(cString: location) else {
            throw TicketError("Tickets must be saved in the project's root directory.")
        }
        if metadata[1] != metadata[0] + "/.git" {
            // A .git pointer alone does not establish that the selected
            // directory owns that repository's index and branch.
            let registered = try git.run(["worktree", "list", "--porcelain", "-z"]).data
            guard registered.split(separator: 0).contains(Data("worktree \(metadata[0])".utf8)) else {
                throw TicketError("Git metadata belongs to a different checkout.")
            }
        }
        let directory = open(metadata[1], O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard directory >= 0 else { throw TicketError.system("Cannot open the Git directory") }
        let lock = openat(directory, "index.lock", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else {
            let error = TicketError.system("Cannot lock the Git index. Finish other Git operations and try again")
            close(directory)
            throw error
        }
        close(lock)
        self.git = git
        self.directory = directory
        admin = URL(fileURLWithPath: metadata[1], isDirectory: true)
        parent = metadata[2]
        tree = metadata[3]
    }

    deinit {
        replacement?.discardTemporary(in: directory)
        unlinkat(directory, "index.lock", 0)
        close(directory)
    }

    func prepare(_ files: [TicketFile]) throws -> Bool {
        for state in ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-merge", "rebase-apply", "sequencer", "BISECT_LOG"] {
            if faccessat(directory, state, F_OK, AT_SYMLINK_NOFOLLOW) == 0 {
                throw TicketError("Finish the current Git operation before committing tickets.")
            }
        }
        let paths = files.map { Self.prefix + $0.name }
        let original = try TicketStamp.inspect("index", in: directory)
        try checkForConflicts(paths: paths, files: files)

        // One batched call per operation keeps commit overhead independent of
        // ticket count. All names passed to Git are generated or validated IDs.
        let staged = files.map { Self.prefix + $0.temporary }
        let hashes = try hash(staged, write: true)
        var changes = Data()
        for (path, hash) in zip(paths, hashes) {
            changes.append(contentsOf: "100644 \(hash)\t\(path)\0".utf8)
        }
        let scratch = admin.appendingPathComponent("conductor-index-" + UUID().uuidString)
        defer { unlink(scratch.path) }
        let update = ["update-index", "-z", "--index-info"]
        try git.run(["read-tree", "--no-sparse-checkout", parent], index: scratch)
        try git.run(update, input: changes, index: scratch)
        let nextTree = try git.run(["write-tree"], index: scratch).text
        if nextTree == tree { return false }
        let subject = files.count == 1
            ? "Update Conductor ticket " + files[0].name.dropLast(5)
            : "Update \(files.count) Conductor tickets"
        commit = try git.run(["commit-tree", nextTree, "-p", parent, "--no-gpg-sign", "-m", subject]).text

        let index = TicketFile(name: "index", previous: original)
        replacement = index
        if let original {
            // Keep the private index in the same directory as the original
            // so split indexes continue to resolve their shared filename.
            let from = openat(directory, "index", O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard from >= 0 else { throw TicketError.system("Cannot open Git index") }
            defer { close(from) }
            let to = openat(directory, index.temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
            guard to >= 0 else { throw TicketError.system("Cannot stage Git index") }
            defer { close(to) }
            // Git uses the index mtime to detect racy same-size edits.
            // Resetting that timestamp on the copy can hide an unstaged edit.
            guard fcopyfile(from, to, nil, copyfile_flags_t(COPYFILE_DATA)) == 0,
                  futimens(to, [original.modified, original.modified]) == 0 else {
                throw TicketError.system("Cannot copy Git index")
            }
        }
        try git.run(update, input: changes, index: admin.appendingPathComponent(index.temporary))
        return true
    }

    func publish() throws {
        guard let replacement, let commit else { return }
        try replacement.install(in: directory)
        do {
            // Compare-and-swap avoids losing a commit made while we prepared.
            try git.run(["update-ref", "-m", "Conductor tickets", "HEAD", commit, parent])
        } catch {
            guard replacement.restore(in: directory) else {
                throw TicketError("Git index recovery required. Backup at \(replacement.temporary). \(error.localizedDescription)")
            }
            throw error
        }
    }

    private func hash(_ paths: [String], write: Bool) throws -> [String] {
        guard !paths.isEmpty else { return [] }
        let input = Data((paths.joined(separator: "\n") + "\n").utf8)
        let arguments = ["hash-object", "--no-filters", "--stdin-paths"] + (write ? ["-w"] : [])
        let result = try git.run(arguments, input: input).text.components(separatedBy: "\n")
        guard result.count == paths.count, result.allSatisfy({ $0.count == parent.count && $0.allSatisfy(\.isHexDigit) }) else {
            throw TicketError("Git could not hash the ticket files.")
        }
        return result
    }

    /// Protect staged additions, edits and deletions, unmerged entries and
    /// file/directory changes that update-index would otherwise replace.
    private func checkForConflicts(paths: [String], files: [TicketFile]) throws {
        guard try git.run(["ls-files", "--unmerged", "-z"], limit: 1, truncate: true).data.isEmpty else {
            throw TicketError("Resolve outstanding Git conflicts before committing tickets.")
        }
        let targets = Set(paths.map { $0.lowercased() })
        func overlaps(_ path: String) -> Bool {
            let parts = path.lowercased().split(separator: "/", maxSplits: 3)
            if parts.count <= 2 { return parts.first == ".conductor" && (parts.count == 1 || parts[1] == "tasks") }
            return targets.contains(parts.prefix(3).joined(separator: "/"))
        }
        let changed = try git.run([
            "diff-index", "--cached", "--name-only", "--no-renames", "--no-ext-diff", "-z", parent, "--", ".conductor"
        ]).data
        for name in changed.split(separator: 0) {
            let path = String(decoding: name, as: UTF8.self)
            if overlaps(path) { throw TicketError("Resolve staged changes to \(path) before saving tickets.") }
        }
        let indexed = try git.run(["ls-files", "-v", "--stage", "-z", "--", ".conductor"]).data
        let exact = Set(paths)
        var tracked: [String: String] = [:]
        for entry in indexed.split(separator: 0) {
            guard let tab = entry.firstIndex(of: 9) else { throw TicketError("Invalid Git index entry.") }
            let path = String(decoding: entry[(tab + 1)...], as: UTF8.self)
            if !overlaps(path) { continue }
            let fields = String(decoding: entry[..<tab], as: UTF8.self).split(separator: " ")
            guard exact.contains(path), fields.count == 4, fields[0] == "H", fields[1] == "100644", fields[3] == "0" else {
                throw TicketError("Conflicting Git index entry for \(path).")
            }
            tracked[path] = String(fields[2])
        }
        let existing = paths.filter { tracked[$0] != nil }
        guard files.allSatisfy({ ($0.previous?.mode ?? 0) & 0o111 == 0 }) else {
            throw TicketError("Cannot replace an executable ticket file. Resolve local mode changes before saving.")
        }
        guard zip(paths, files).allSatisfy({ tracked[$0] == nil || $1.previous != nil }) else {
            throw TicketError("A tracked ticket is missing. Resolve the deletion before saving.")
        }
        for (path, hash) in zip(existing, try hash(existing, write: false)) where tracked[path] != hash {
            throw TicketError("Commit or restore local edits to \(path) before saving.")
        }
    }
}

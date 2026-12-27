import Darwin
import Foundation
import os

public struct GitWorkspace: Codable, Hashable, Sendable {
    public let path: URL
    public let branch: String
    /// The commit checked out when the workspace was created.
    public let base: String
    public let clonedFiles: Int

    public init(path: URL, branch: String, base: String, clonedFiles: Int) {
        self.path = path
        self.branch = branch
        self.base = base
        self.clonedFiles = clonedFiles
    }
}

public struct GitInspection: Codable, Sendable {
    public let summary: String
    /// Includes committed work since the original branch point for managed worktrees.
    public let diff: String
    /// True if the index and working directory are clean, even after local commits.
    public let isClean: Bool
}

/// Synchronous filesystem operations. Call off the main actor.
public struct GitWorktrees: Sendable {
    private let root: URL
    private let storage: URL
    private static let marker = "conductor-workspace.json"
    private static let statusOptions = ["--porcelain=v1", "--ignore-submodules=none", "--untracked-files=all"]
    private static let diffOptions = ["--no-ext-diff", "--no-textconv", "--no-color", "--ignore-submodules=none"]
    private static let diffLimit = 512 * 1024

    public init(root: URL, storage: URL) {
        self.root = root.standardizedFileURL.resolvingSymlinksInPath()
        self.storage = storage.standardizedFileURL
    }

    public func validate() throws {
        _ = try baseCommit(using: GitCommand(root: root))
    }

    public func create(id: String, title: String) throws -> GitWorkspace {
        try create(id: id, title: title, requestedBase: nil)
    }

    func create(id: String, title: String, base: String) throws -> GitWorkspace {
        try create(id: id, title: title, requestedBase: base)
    }

    private func create(id: String, title: String, requestedBase: String?) throws -> GitWorkspace {
        guard Self.isSafeID(id), storage.isFileURL else {
            throw GitFailure("Invalid worktree identifier or storage path.")
        }
        let git = try GitCommand(root: root)
        var base = try baseCommit(using: git)
        if let requestedBase {
            guard requestedBase.utf8.count == base.utf8.count,
                  requestedBase.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  try git.run(["cat-file", "-t", requestedBase]).text == "commit" else {
                throw GitFailure("Choose a full Git commit ID for the worktree base.")
            }
            base = requestedBase
        }
        let directory = try storageDirectory(create: true)
        let path = directory.appendingPathComponent(id, isDirectory: true)
        // Reserve this ID atomically. "git worktree move" can nest its source
        // inside an existing destination if another worker wins a race.
        guard mkdir(path.path, 0o700) == 0 else {
            guard errno == EEXIST else { throw GitFailure("Cannot create \(path.path).") }
            let workspace = try ownedWorkspace(at: path, git: git)
            guard requestedBase == nil || workspace.base == base else {
                throw GitFailure("This worktree ID is already assigned to another Git base.")
            }
            return workspace
        }
        let suffix = UUID().uuidString.lowercased()
        let branch = "conductor/\(Self.slug(title))-\(suffix.prefix(12))"
        do {
            try git.run(["worktree", "add", "--no-checkout", "--no-track", "-b", branch, "--", path.path, base])
        } catch {
            _ = rmdir(path.path) // Only succeeds if still empty.
            throw error
        }
        // Verify the linked checkout before writing files or attempting cleanup.
        let admin = try adminDirectory(of: path, git: git)
        do {
            let count = try populate(path, base: base, cloneLocalFiles: requestedBase == nil, git: git)
            let workspace = GitWorkspace(path: path, branch: branch, base: base, clonedFiles: count)
            // An incomplete worktree cannot be selected for reuse.
            let marker = admin.appendingPathComponent(Self.marker)
            try JSONEncoder().encode(workspace).write(to: marker, options: .withoutOverwriting)
            return workspace
        } catch {
            // Preserve anything that could contain edits. A clean failed checkout
            // can be removed safely. Branches are always retained.
            let original = error
            do { try removeIfClean(path, git: git) } catch {
                throw GitFailure("\(original.localizedDescription) Inspect the incomplete checkout at \(path.path).")
            }
            throw original
        }
    }

    /// Untracked files are names-only by default. Opt in solely for local review
    /// of the project root or a Conductor-managed checkout.
    public func inspect(path: URL, includeUntrackedContents: Bool = false) throws -> GitInspection {
        guard path.isFileURL else { throw GitFailure("Expected a local worktree path.") }
        var git = try GitCommand(root: root)
        let requested = path.standardizedFileURL
        let path = requested.resolvingSymlinksInPath()
        let base: String
        let canPreview: Bool
        if path.path == root.path {
            base = "HEAD"
            canPreview = true
        } else {
            let admin = try adminDirectory(of: path, git: git)
            git = try git.disablingFilters(at: path)
            let workspace = try? readMarker(in: admin, path: path)
            base = workspace?.base ?? "HEAD"
            canPreview = workspace != nil && path.deletingLastPathComponent().path == storage.standardizedFileURL.path
        }
        let status = try git.run(["--no-optional-locks", "status", "--branch"] + Self.statusOptions, at: path,
                                 limit: 128 * 1024, truncate: true).text
        var patch = try git.run(["--no-optional-locks", "diff", "--stat", "--patch"] + Self.diffOptions + [base, "--"],
                                at: path, limit: Self.diffLimit, truncate: true).text
        if includeUntrackedContents, canPreview, requested.path == path.path, status.contains("\n?? "),
           patch.utf8.count < Self.diffLimit {
            appendUntracked(to: &patch, at: path, git: git)
        }
        return GitInspection(summary: status, diff: patch, isClean: !status.contains("\n"))
    }

    /// Read at most 64 candidates in Git's own order. A truncated final path
    /// never has a NUL terminator and is discarded along with any diagnostics.
    private func appendUntracked(to patch: inout String, at path: URL, git: GitCommand) {
        let physical = Self.gitPath(path)
        guard URL(fileURLWithPath: physical).standardizedFileURL.path == path.path,
              (try? git.run(["rev-parse", "--show-toplevel"], at: path).text) == physical else { return }
        let directory = open(physical, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard directory >= 0 else { return }
        defer { close(directory) }
        var rootInfo = stat()
        guard fstat(directory, &rootInfo) == 0,
              let list = try? git.run(["--no-optional-locks", "ls-files", "--others", "--exclude-standard", "-z", "--"],
                                      at: path, limit: 128 * 1024, truncate: true) else { return }
        let names = list.data.split(separator: 0, maxSplits: 64, omittingEmptySubsequences: false).dropLast()
        for entry in names {
            guard let name = String(data: entry, encoding: .utf8), name.utf8.elementsEqual(entry),
                  let addition = Self.untrackedPatch(name, directory: directory, device: rootInfo.st_dev) else { continue }
            let needsNewline = !patch.isEmpty && patch.utf8.last != 10
            guard patch.utf8.count + addition.utf8.count + (needsNewline ? 1 : 0) <= Self.diffLimit else { break }
            if needsNewline { patch += "\n" }
            patch += addition
        }
    }

    /// Read through a checked descriptor instead of letting a diff subprocess
    /// reopen a name that a running worker may replace with a link or a FIFO.
    private static func untrackedPatch(_ name: String, directory: Int32, device: dev_t) -> String? {
        let parts = name.utf8.split(separator: 47, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        guard let leaf = parts.last,
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.lowercased() != ".git" }) else { return nil }
        let parent = parts.count == 1 ? directory : openat(directory, parts.dropLast().joined(separator: "/"),
                                                            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard parent >= 0 else { return nil }
        defer { if parent != directory { close(parent) } }
        var initial = stat()
        guard fstatat(parent, leaf, &initial, AT_SYMLINK_NOFOLLOW) == 0,
              initial.st_dev == device, initial.st_mode & S_IFMT == S_IFREG, initial.st_nlink == 1,
              initial.st_size >= 0, initial.st_size <= 64 * 1024 else { return nil }
        let file = openat(parent, leaf, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK | O_NOCTTY)
        guard file >= 0 else { return nil }
        defer { close(file) }
        func unchanged() -> Bool {
            var current = stat()
            return fstat(file, &current) == 0 && current.st_mode & S_IFMT == S_IFREG && current.st_nlink == 1
                && current.st_dev == device && current.st_ino == initial.st_ino && current.st_size == initial.st_size
                && current.st_ctimespec.tv_sec == initial.st_ctimespec.tv_sec
                && current.st_ctimespec.tv_nsec == initial.st_ctimespec.tv_nsec
        }
        guard unchanged() else { return nil }
        let size = Int(initial.st_size)
        var bytes = [UInt8](repeating: 0, count: size + 1)
        guard read(file, &bytes, size + 1) == size, unchanged() else { return nil }
        bytes.removeLast()
        guard !bytes.contains(where: { ($0 < 32 && $0 != 9 && $0 != 10 && $0 != 13) || $0 == 127 }),
              String(bytes: bytes, encoding: .utf8) != nil else { return nil }

        let source = quotedPath("a/" + name)
        let destination = quotedPath("b/" + name)
        let mode = initial.st_mode & S_IXUSR == 0 ? "100644" : "100755"
        var result = "diff --git \(source) \(destination)\nnew file mode \(mode)\n"
        if bytes.isEmpty { return result }
        let split = bytes.split(separator: 10, maxSplits: 4097, omittingEmptySubsequences: false)
        let lines = bytes.last == 10 ? split.dropLast() : split[...]
        guard lines.count <= 4096 else { return nil }
        let range = lines.count == 1 ? "1" : "1,\(lines.count)"
        result += "--- /dev/null\n+++ \(destination)\n@@ -0,0 +\(range) @@\n"
        for line in lines { result += "+" + String(decoding: line, as: UTF8.self) + "\n" }
        if bytes.last != 10 { result += "\\ No newline at end of file\n" }
        return result
    }

    /// Git's quoted path syntax keeps whitespace and control bytes out of
    /// patch headers, including file names containing literal newlines.
    private static func quotedPath(_ path: String) -> String {
        guard path.utf8.contains(where: { $0 <= 32 || $0 == 34 || $0 == 92 || $0 == 127 }) else { return path }
        var text = "\""
        for scalar in path.unicodeScalars {
            switch scalar.value {
            case 34, 92: text += "\\" + String(scalar)
            case 0..<32, 127: text += String(format: "\\%03o", scalar.value)
            default: text.unicodeScalars.append(scalar)
            }
        }
        return text + "\""
    }

    /// Refuses unregistered directories, switched branches, and any uncommitted
    /// work, including ignored files that plain `git worktree remove` discards.
    public func remove(path: URL) throws {
        try remove(path: path, mergedWorkspace: nil)
    }

    func canRemoveMerged(_ workspace: GitWorkspace) -> Bool {
        (try? checkedRemoval(at: workspace.path, expected: workspace)) != nil
    }

    func remove(path: URL, mergedWorkspace: GitWorkspace?) throws {
        let path = path.standardizedFileURL
        let git = try checkedRemoval(at: path, expected: mergedWorkspace)
        try git.run(["worktree", "remove", "--", path.path])
    }

    private func checkedRemoval(at path: URL, expected: GitWorkspace?) throws -> GitCommand {
        let git = try GitCommand(root: root, isolatedConfiguration: expected != nil)
        let workspace = try ownedWorkspace(at: path, git: git)
        if let expected {
            guard workspace == expected,
                  try git.run(["symbolic-ref", "HEAD"]).text == "refs/heads/main" else {
                throw GitFailure("Automatic cleanup requires the original workspace and main checkout.")
            }
            let admin = try adminDirectory(of: workspace.path, git: git)
            let primary = URL(fileURLWithPath: try git.run(["rev-parse", "--absolute-git-dir"]).text)
            for directory in [primary, admin] {
                for marker in ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "BISECT_START",
                               "rebase-apply", "rebase-merge", "sequencer", "index.lock", "locked"] {
                    var info = stat()
                    guard lstat(directory.appendingPathComponent(marker).path, &info) != 0, errno == ENOENT else {
                        throw GitFailure("A Git operation is in progress or the worktree is locked.")
                    }
                }
            }
            try git.run(["merge-base", "--is-ancestor", "refs/heads/" + workspace.branch, "refs/heads/main"])
        }
        return try cleanCommand(workspace.path, git: git)
    }

    private func removeIfClean(_ path: URL, git: GitCommand) throws {
        try cleanCommand(path, git: git).run(["worktree", "remove", "--", path.path])
    }

    private func cleanCommand(_ path: URL, git: GitCommand) throws -> GitCommand {
        let git = try git.disablingFilters(at: path)
        let changes = try git.run(["status", "--ignored=matching"] + Self.statusOptions,
                                  at: path, limit: 1, truncate: true)
        guard changes.data.isEmpty else {
            throw GitFailure("Worktree contains changes, untracked or ignored files. It was kept at \(path.path).")
        }
        // Git status may deliberately omit changes to these index entries.
        let files = try git.run(["ls-files", "-v", "-z"], at: path)
        guard files.data.split(separator: 0).allSatisfy({ $0.first == 72 /* H */ }) else {
            throw GitFailure("Worktree has hidden index entries. Review them before removal.")
        }
        return git
    }

    private func baseCommit(using git: GitCommand) throws -> String {
        let top = try git.run(["rev-parse", "--show-toplevel"]).text
        guard root.isFileURL, top == Self.gitPath(root) else {
            throw GitFailure("Open the root of the Git repository at \(top).")
        }
        let head = try git.run(["rev-parse", "--verify", "--quiet", "HEAD^{commit}"], accepting: [0, 1])
        guard head.status == 0 else {
            throw GitFailure("Create the first Git commit in this project before starting a worktree.")
        }
        return head.text
    }

    private func storageDirectory(create: Bool = false) throws -> URL {
        guard storage.isFileURL, !storage.pathComponents.contains(where: { $0.lowercased() == ".git" }) else {
            throw GitFailure("Choose dedicated local worktree storage outside Git metadata.")
        }
        // Check the existing ancestor first. Foundation cannot resolve symbolic
        // links in paths with a missing final component.
        var path = storage.standardizedFileURL
        var missing: [String] = []
        var metadata = stat()
        while lstat(path.path, &metadata) != 0 {
            guard create, errno == ENOENT, path.path != "/" else {
                throw GitFailure("Cannot access worktree storage at \(storage.path).")
            }
            missing.append(path.lastPathComponent)
            path.deleteLastPathComponent()
        }
        path = path.standardizedFileURL
        guard path.resolvingSymlinksInPath().path == path.path,
              !missing.isEmpty || (path.path != root.path && path.path != "/") else {
            throw GitFailure("Choose a dedicated worktree storage directory without symbolic links.")
        }
        var parent = open(Self.gitPath(path), O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard parent >= 0 else { throw GitFailure("Cannot open worktree storage at \(path.path).") }
        defer { close(parent) }
        for part in missing.reversed() {
            guard mkdirat(parent, part, 0o700) == 0 || errno == EEXIST else {
                throw GitFailure("Cannot create worktree storage at \(storage.path).")
            }
            let next = openat(parent, part, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            guard next >= 0 else { throw GitFailure("Invalid worktree storage at \(storage.path).") }
            close(parent)
            parent = next
            path.appendPathComponent(part, isDirectory: true)
        }
        return path
    }

    private func ownedWorkspace(at path: URL, git: GitCommand) throws -> GitWorkspace {
        let directory = try storageDirectory()
        guard path.isFileURL, path.deletingLastPathComponent().path == directory.path,
              Self.isSafeID(path.lastPathComponent), path.resolvingSymlinksInPath().path == path.path else {
            throw GitFailure("Worktree is outside Conductor storage or is a symbolic link.")
        }
        let admin = try adminDirectory(of: path, git: git)
        let workspace = try readMarker(in: admin, path: path)
        let branch = try git.run(["symbolic-ref", "--quiet", "HEAD"], at: path, accepting: [0, 1]).text
        guard branch == "refs/heads/\(workspace.branch)" else {
            throw GitFailure("The worktree is no longer on its assigned branch.")
        }
        return workspace
    }

    private func adminDirectory(of path: URL, git: GitCommand) throws -> URL {
        // Validate membership from the project before running any Git command there.
        let registered = try git.run(["worktree", "list", "--porcelain", "-z"]).data
        let physical = Self.gitPath(path)
        let key = Data("worktree \(physical)".utf8)
        guard registered.split(separator: 0).contains(key) else {
            throw GitFailure("This directory is not a registered worktree of the current project.")
        }
        let common = try git.run(["rev-parse", "--path-format=absolute", "--git-common-dir"]).text
        let admin = URL(fileURLWithPath: try git.run(["rev-parse", "--absolute-git-dir"], at: path).text)
        let top = try git.run(["rev-parse", "--show-toplevel"], at: path).text
        guard admin.deletingLastPathComponent().path == common + "/worktrees",
              Self.gitPath(admin) == admin.path, top == physical else {
            throw GitFailure("Invalid Git worktree metadata.")
        }
        return admin
    }

    private func readMarker(in admin: URL, path: URL) throws -> GitWorkspace {
        let marker = admin.appendingPathComponent(Self.marker)
        guard let values = try? marker.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, size < 16_384,
              let data = try? Data(contentsOf: marker),
              let result = try? JSONDecoder().decode(GitWorkspace.self, from: data),
              result.path.isFileURL, result.path.path == path.path, result.branch.hasPrefix("conductor/"),
              [40, 64].contains(result.base.count), result.base.allSatisfy(\.isHexDigit) else {
            throw GitFailure("This worktree does not belong to Conductor.")
        }
        return result
    }

    private func populate(_ path: URL, base: String, cloneLocalFiles: Bool, git: GitCommand) throws -> Int {
        let git = try git.disablingFilters(at: path)
        try git.run(["read-tree", "--no-sparse-checkout", base], at: path)
        let source = cloneLocalFiles ? open(Self.gitPath(root), O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY) : -1
        let target = open(Self.gitPath(path), O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        defer {
            if source >= 0 { close(source) }
            if target >= 0 { close(target) }
        }
        var copied = 0
        // Clone discovery is an optimization. If the source cannot be read
        // (or the path list is too large), check out from the commit instead.
        let changedNames = ["diff", "--name-only", "--no-renames", "-z"] + Self.diffOptions + [base, "--"]
        if source >= 0, target >= 0,
           let dirty = try? git.run(["--no-optional-locks"] + changedNames),
           let files = try? git.run(["ls-files", "--stage", "-z"], at: path) {
            let excluded = Set(dirty.data.split(separator: 0))
            let entries = files.data.split(separator: 0)
            // Bound parallel disk operations even when creating many worktrees.
            // Git orders paths by name, so each chunk mostly visits its own directories.
            let chunks = min(4, max(1, entries.count / 256))
            let total = OSAllocatedUnfairLock(initialState: 0)
            DispatchQueue.concurrentPerform(iterations: chunks) { chunk in
                let start = entries.count * chunk / chunks
                let end = entries.count * (chunk + 1) / chunks
                var count = 0
                for entry in entries[start..<end] {
                    guard entry.starts(with: "100".utf8), let tab = entry.firstIndex(of: 9) else { continue }
                    let name = entry[(tab + 1)...]
                    guard !excluded.contains(name), let relative = String(data: name, encoding: .utf8) else { continue }
                    if cloneFile(relative, executable: entry.starts(with: "100755".utf8), from: source, to: target) {
                        count += 1
                    } else if errno == ENOTSUP || errno == EXDEV {
                        break
                    }
                }
                total.withLock { [count] in $0 += count }
            }
            copied = total.withLock { $0 }
        }
        if copied == 0 {
            try git.run(["checkout-index", "--all", "--index"], at: path)
        } else {
            // A fresh index forces Git to compare actual cloned bytes with the
            // commit, catching races and files marked assume-unchanged. Fill
            // missing files, symlinks and mismatches from Git in one pass.
            let missing = try git.run(changedNames, at: path)
            if missing.data.isEmpty { return copied }
            for name in missing.data.split(separator: 0) {
                var info = stat()
                if let relative = String(data: name, encoding: .utf8),
                   fstatat(target, relative, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFREG {
                    copied -= 1
                }
            }
            try git.run(["checkout-index", "--stdin", "-z", "--index", "--force"], at: path, input: missing.data)
        }
        // A case-insensitive volume may be unable to represent all Git paths.
        let verification = try git.run(["diff", "--quiet"] + Self.diffOptions + [base, "--"], at: path, accepting: [0, 1])
        guard verification.status == 0 else {
            throw GitFailure("The worktree differs from its base commit. Check for file names that differ only in case.")
        }
        return max(copied, 0)
    }

    /// Resolve both paths beneath directory descriptors. Never follow a symlink
    /// in a dirty source tree or create a directory through a checkout symlink.
    private func cloneFile(_ relative: String, executable: Bool, from source: Int32, to target: Int32) -> Bool {
        let parts = relative.split(separator: "/", omittingEmptySubsequences: false)
        guard let name = parts.last, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.lowercased() != ".git" }) else {
            return false
        }
        let fd = openat(source, relative, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var metadata = stat()
        // A clone retains source permissions and flags. Let Git materialize a
        // normal, writable file for read-only originals or local mode changes.
        guard fstat(fd, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_mode & S_IWUSR != 0, (metadata.st_mode & S_IXUSR != 0) == executable,
              metadata.st_flags & UInt32(UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND) == 0 else { return false }

        var parent = target
        defer { if parent != target { close(parent) } }
        for part in parts.dropLast() {
            let directory = String(part)
            guard mkdirat(parent, directory, 0o755) == 0 || errno == EEXIST else { return false }
            let child = openat(parent, directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            guard child >= 0 else { return false }
            if parent != target { close(parent) }
            parent = child
        }
        return fclonefileat(fd, parent, String(name), UInt32(CLONE_NOOWNERCOPY)) == 0
    }

    private static func isSafeID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 96 && id.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }

    // Git and O_NOFOLLOW_ANY need the physical path. Foundation deliberately
    // maps /private/var and /private/tmp back to their system symlinks.
    private static func gitPath(_ url: URL) -> String {
        guard let resolved = realpath(url.path, nil) else { return url.path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func slug(_ title: String) -> String {
        let words = title.lowercased().split { !$0.isASCII || (!$0.isLetter && !$0.isNumber) }
        let name = words.joined(separator: "-").prefix(42)
        return name.isEmpty ? "workspace" : String(name)
    }
}

private struct GitFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct GitOutput {
    let status: Int32
    let data: Data
    var text: String {
        let value = String(decoding: data, as: UTF8.self)
        return value.hasSuffix("\n") ? String(value.dropLast()) : value
    }
}

/// Shared Git runner for isolated worktrees and the ticket index.
struct GitCommand {
    private let root: URL
    private let isolatedConfiguration: Bool
    private var options = [
        "--no-pager", "--literal-pathspecs",
        "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false",
        "-c", "submodule.recurse=false", "-c", "core.untrackedCache=false", "-c", "core.ignoreStat=false",
        "-c", "maintenance.auto=false", "-c", "gc.auto=0", "-c", "commit.gpgSign=false"
    ]

    init(root: URL, isolatedConfiguration: Bool = false) throws {
        guard root.isFileURL else { throw GitFailure("Choose a local Git repository.") }
        self.root = root
        self.isolatedConfiguration = isolatedConfiguration
        options = try disablingFilters(at: root).options
    }

    // Worktree and branch-specific Git includes can enable new external
    // filters. Keep both sides free of subprocesses such as Git LFS downloads.
    fileprivate func disablingFilters(at path: URL) throws -> GitCommand {
        var safe = self
        let filters = try run(["config", "--null", "--name-only", "--get-regexp",
                               "^filter\\..*\\.(smudge|clean|process|required)$"], at: path, accepting: [0, 1])
        for key in filters.data.split(separator: 0) {
            let name = String(decoding: key, as: UTF8.self)
            let override = name + (name.hasSuffix(".required") ? "=false" : "=")
            if !safe.options.contains(override) { safe.options += ["-c", override] }
        }
        return safe
    }

    @discardableResult
    func run(_ arguments: [String], at path: URL? = nil, accepting: Set<Int32> = [0],
             limit: Int = 128 * 1024 * 1024, truncate: Bool = false,
             input: Data? = nil, index: URL? = nil, stopOnOverflow: Bool = false) throws -> GitOutput {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = options + ["-C", (path ?? root).path] + arguments
        process.environment = [
            "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C",
            "GIT_NO_LAZY_FETCH": "1", "GIT_ALLOW_PROTOCOL": "", "GIT_NO_REPLACE_OBJECTS": "1",
            "GIT_TERMINAL_PROMPT": "0", "GIT_LFS_SKIP_SMUDGE": "1"
        ]
        if let index { process.environment?["GIT_INDEX_FILE"] = index.path }
        if isolatedConfiguration {
            process.environment?["GIT_CONFIG_NOSYSTEM"] = "1"
            process.environment?["GIT_CONFIG_GLOBAL"] = "/dev/null"
            process.environment?["GIT_GRAFT_FILE"] = "/dev/null"
        }
        let output = Pipe()
        process.standardOutput = output
        // Use anonymous files for stdin/stderr so a large path list or a Git
        // diagnostic cannot deadlock the stdout reader on a full pipe.
        guard let errors = tmpfile() else { throw GitFailure("Cannot open temporary Git diagnostics.") }
        defer { fclose(errors) }
        let errorHandle = FileHandle(fileDescriptor: fileno(errors), closeOnDealloc: false)
        process.standardError = errorHandle
        var temporary: UnsafeMutablePointer<FILE>?
        defer { if let temporary { fclose(temporary) } }
        if let input {
            temporary = tmpfile()
            guard let temporary else { throw GitFailure("Cannot prepare the Git checkout.") }
            let file = FileHandle(fileDescriptor: fileno(temporary), closeOnDealloc: false)
            try file.write(contentsOf: input)
            try file.seek(toOffset: 0)
            process.standardInput = file
        } else {
            process.standardInput = FileHandle.nullDevice
        }
        // Foundation's synchronous wait runs the caller's run loop in 50 ms
        // increments. Avoid that per-command delay and any reentrant callbacks.
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        var data = Data()
        var overflow = false
        while let chunk = try output.fileHandleForReading.read(upToCount: 65536), !chunk.isEmpty {
            let remaining = limit - data.count
            if chunk.count > remaining {
                overflow = true
                if stopOnOverflow {
                    if process.isRunning { process.terminate() }
                    try? output.fileHandleForReading.close()
                    exited.wait()
                    throw GitFailure("The Git output exceeds the supported size.")
                }
            }
            data.append(chunk.prefix(remaining))
        }
        exited.wait()
        guard accepting.contains(process.terminationStatus) else {
            try errorHandle.seek(toOffset: 0)
            let detail = String(decoding: try errorHandle.read(upToCount: 16 * 1024) ?? Data(), as: UTF8.self)
            throw GitFailure(detail.isEmpty ? "Git \(arguments[0]) failed." : detail.trimmingCharacters(in: .newlines))
        }
        if overflow {
            guard truncate else { throw GitFailure("The Git file list exceeds the supported size.") }
            data.append(contentsOf: "\n… Output truncated.\n".utf8)
        }
        return GitOutput(status: process.terminationStatus, data: data)
    }
}

extension GitWorktrees {
    /// Read names only. The caller runs this off the UI thread.
    package static func mentionPaths(in root: URL) throws -> [String] {
        let git = try GitCommand(root: root)
        let data = try git.run(["ls-files", "--cached", "--others", "--exclude-standard", "-z", "--"],
                               limit: 16 * 1024 * 1024, stopOnOverflow: true).data
        return data.split(separator: 0).compactMap {
            guard let path = String(bytes: $0, encoding: .utf8), !path.hasPrefix(".conductor/tasks/"),
                  path.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            return path
        }
    }
}

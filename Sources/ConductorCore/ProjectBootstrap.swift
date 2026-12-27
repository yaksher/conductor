import Darwin
import Foundation

/// A read-only plan. Recheck the folder and branch when the user accepts
/// because the confirmation can stay open while other tools are using Git.
public struct ProjectSetup: Identifiable, Equatable, Sendable {
    public let location: ProjectLocation
    public let branch: String
    public let createsRepository: Bool
    public var id: String { location.id }
    fileprivate let device: dev_t
    fileprivate let inode: ino_t
    fileprivate let gitInode: ino_t?

    /// Ask Git to apply ignore rules against a disposable, empty index. The
    /// selected folder stays untouched even when the user cancels after review.
    public func candidateFiles() throws -> [String] {
        guard createsRepository, try location.requiredSetup() == self else {
            throw ConductorError("The project changed. Open the folder again.")
        }
        return try withNewRepository(in: FileManager.default.temporaryDirectory) { git, options, _ in
            let list = try git.run(options + ["ls-files", "--others", "--exclude-standard", "-z"])
            return list.data.split(separator: 0).compactMap { data in
                guard let path = String(data: data, encoding: .utf8), !path.hasSuffix("/") else { return nil }
                return path
            }
        }
    }

    public func initialize(including files: Set<String> = []) throws {
        guard try location.requiredSetup() == self else {
            throw ConductorError("The project changed. Open the folder again before setting it up.")
        }
        _ = try TicketStore(root: location.root).load()
        if !createsRepository {
            guard files.isEmpty else { throw ConductorError("Existing Git staging must be preserved.") }
            let git = try GitCommand(root: location.root)
            // Never use 'git commit --allow-empty' here. It would also take
            // whatever the user had already put in the index.
            let empty = try git.run(["mktree"], input: Data()).text
            try firstCommit(git, options: [], tree: empty)
            return
        }

        // Prepare on the same volume and install .git only after success.
        // A Git error, including missing author information, leaves no partial
        // repository or staged files in the selected folder.
        try withNewRepository(in: location.root) { git, options, metadata in
            if !files.isEmpty {
                guard files.allSatisfy({ path in
                    !path.utf8.contains(0) && path.split(separator: "/", omittingEmptySubsequences: false)
                        .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && $0.lowercased() != ".git" }
                }) else { throw ConductorError("Choose files inside this project.") }
                let names = Data((files.sorted().joined(separator: "\0") + "\0").utf8)
                try git.run(options + ["add", "--pathspec-from-file=-", "--pathspec-file-nul"], input: names)
                let staged = try git.run(options + ["ls-files", "--cached", "-z"]).data.split(separator: 0)
                guard staged.count == files.count, Set(staged.map { String(decoding: $0, as: UTF8.self) }) == files else {
                    throw ConductorError("The selected files changed. Review the folder again.")
                }
            }
            let tree = try git.run(options + ["write-tree"]).text
            try firstCommit(git, options: options, tree: tree)
            let target = location.root.appendingPathComponent(".git")
            guard renamex_np(metadata.path, target.path, UInt32(RENAME_EXCL)) == 0 else {
                throw ConductorError("Couldn’t install the Git repository. Check for an existing .git folder and try again.")
            }
        }
    }

    private func firstCommit(_ git: GitCommand, options: [String], tree: String) throws {
        let commit = try git.run(options + ["commit-tree", tree, "--no-gpg-sign", "-m", "Initialize project"]).text
        // An empty expected old value allows creation only, never replacement.
        try git.run(options + ["update-ref", "-m", "Initialize project", "refs/heads/" + branch, commit, ""])
    }

    private func withNewRepository<T>(in parent: URL, _ body: (GitCommand, [String], URL) throws -> T) throws -> T {
        let manager = FileManager.default
        let scratch = parent.appendingPathComponent(".conductor-setup-" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: scratch) }
        let git = try GitCommand(root: location.root)
        try git.run(["init", "--quiet", "--template=", "--initial-branch=main"], at: scratch)
        let metadata = scratch.appendingPathComponent(".git", isDirectory: true)
        return try body(git, ["--git-dir=" + metadata.path, "--work-tree=" + location.root.path], metadata)
    }
}

public extension ProjectLocation {
    /// Returns nil for a checkout with a usable first commit. Never mistake
    /// a broken repository, bare repository or subfolder for an ordinary folder.
    func requiredSetup() throws -> ProjectSetup? {
        var folder = stat()
        guard root.isFileURL, lstat(root.path, &folder) == 0, folder.st_mode & S_IFMT == S_IFDIR,
              !root.pathComponents.contains(where: { $0.lowercased() == ".git" }) else {
            throw ConductorError("Choose an existing local project folder outside Git metadata.")
        }
        let git = try GitCommand(root: root)
        let checkout = try git.run(["rev-parse", "--is-inside-work-tree"], accepting: [0, 128])
        if checkout.status != 0 {
            var ancestor = root
            var marker = stat()
            while true {
                guard lstat(ancestor.appendingPathComponent(".git").path, &marker) != 0, errno == ENOENT else {
                    throw ConductorError("Git couldn’t read the existing repository at \(ancestor.path). Check its .git metadata.")
                }
                if ancestor.path == "/" { break }
                ancestor.deleteLastPathComponent()
            }
            return ProjectSetup(location: self, branch: "main", createsRepository: true,
                                device: folder.st_dev, inode: folder.st_ino, gitInode: nil)
        }
        guard checkout.text == "true" else { throw ConductorError("Choose a working folder outside Git metadata.") }
        let top = try git.run(["rev-parse", "--show-toplevel"]).text
        guard URL(fileURLWithPath: top).standardizedFileURL.resolvingSymlinksInPath().path == root.path else {
            throw ConductorError("This folder is inside an existing Git project. Open \(top) instead.")
        }
        if try git.run(["rev-parse", "--verify", "--quiet", "HEAD^{commit}"], accepting: [0, 1]).status == 0 {
            return nil
        }
        // A copied .git pointer could otherwise create a commit in a different
        // repository whose owner never selected it in the open panel.
        var metadata = stat()
        guard lstat(root.appendingPathComponent(".git").path, &metadata) == 0,
              metadata.st_mode & S_IFMT != S_IFLNK,
              try git.run(["worktree", "list", "--porcelain", "-z"]).data.split(separator: 0)
                .contains(Data("worktree \(top)".utf8)) else {
            throw ConductorError("This folder doesn’t own its Git metadata. Open the original checkout instead.")
        }
        let ref = try git.run(["symbolic-ref", "HEAD"]).text
        guard ref.hasPrefix("refs/heads/"),
              try git.run(["show-ref", "--verify", "--quiet", ref], accepting: [0, 1]).status == 1 else {
            throw ConductorError("Git couldn’t read this branch. Check the repository before opening it.")
        }
        return ProjectSetup(location: self, branch: String(ref.dropFirst("refs/heads/".count)), createsRepository: false,
                            device: folder.st_dev, inode: folder.st_ino, gitInode: metadata.st_ino)
    }

    /// Called only for a new folder chosen in the native save panel. An empty
    /// base commit gives Git worktrees a real starting point without staging files.
    static func create(at folder: URL) throws -> ProjectLocation {
        let manager = FileManager.default
        guard folder.isFileURL, !manager.fileExists(atPath: folder.path) else {
            throw ConductorError("Choose a new project folder name.")
        }
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        let git = try GitCommand(root: folder)
        try git.run(["init", "--quiet", "--template=", "--initial-branch=main"])
        try git.run(["commit", "--quiet", "--allow-empty", "--no-gpg-sign", "-m", "Initialize project"])
        return ProjectLocation(root: folder)
    }

    func branch() throws -> String {
        try GitCommand(root: root).run(["rev-parse", "--abbrev-ref", "HEAD"]).text
    }
}

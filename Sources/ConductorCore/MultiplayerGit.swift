import Darwin
import Foundation

/// A regular Git pack with one advertised commit. Incremental packs omit
/// objects reachable from the base and can only use delta bases in the pack.
struct MultiplayerBundle: Codable, Sendable {
    let commit: String
    let data: Data
}

/// Synchronous Git operations. Call off the main actor.
struct MultiplayerGit: Sendable {
    private let root: URL

    init(root: URL) {
        self.root = root.standardizedFileURL.resolvingSymlinksInPath()
    }

    func head(at path: URL) throws -> String {
        let git = try GitCommand(root: root, isolatedConfiguration: true)
        return try checkoutHead(git, at: path)
    }

    func export(at path: URL, since: String?) throws -> MultiplayerBundle {
        let git = try GitCommand(root: root, isolatedConfiguration: true)
        let tip = try checkoutHead(git, at: path)
        let format = try objectFormat(git)
        var revisions = tip + "\n"
        if let since {
            guard Self.isObjectID(since, length: format.hexLength),
                  try git.run(["cat-file", "-t", since], accepting: [0, 128]).text == "commit",
                  try isAncestor(since, of: tip, git: git) else {
                throw MultiplayerGitError("The requested Git base is outside this checkout’s committed history.")
            }
            if since == tip { return MultiplayerBundle(commit: tip, data: Data()) }
            revisions += "^" + since + "\n"
        }
        let pack = try git.run(["-c", "pack.useBitmaps=false", "-c", "pack.depth=50", "-c", "pack.threads=2",
                                "pack-objects", "--stdout", "--revs", "--delta-base-offset",
                                "--no-reuse-delta", "--no-reuse-object"],
                               limit: MultiplayerPack.wireLimit, input: Data(revisions.utf8), stopOnOverflow: true).data
        try MultiplayerPack.validate(pack, hashBytes: format.hashBytes)
        return MultiplayerBundle(commit: tip, data: pack)
    }

    func importBundle(_ bundle: MultiplayerBundle, peer: String, workspace: String) throws -> String {
        guard Self.isRefComponent(peer), Self.isRefComponent(workspace) else {
            throw MultiplayerGitError("Invalid multiplayer Git ref identifier.")
        }
        let git = try GitCommand(root: root, isolatedConfiguration: true)
        let localHead = try checkoutHead(git, at: root)
        let format = try objectFormat(git)
        guard Self.isObjectID(bundle.commit, length: format.hexLength) else {
            throw MultiplayerGitError("Invalid multiplayer Git commit ID.")
        }
        try MultiplayerPack.validate(bundle.data, hashBytes: format.hashBytes)

        let ref = "refs/conductor/multiplayer/\(peer)/\(workspace)"
        guard try git.run(["symbolic-ref", "--quiet", ref], accepting: [0, 1]).status == 1 else {
            throw MultiplayerGitError("The multiplayer Git ref is symbolic.")
        }
        let current = try git.run(["rev-parse", "--verify", "--quiet", ref], accepting: [0, 1])
        let oldTip = current.status == 0 ? current.text : nil

        let quarantine = try makeQuarantine(git, format: format)
        defer { try? FileManager.default.removeItem(at: quarantine) }
        let isolated = try GitCommand(root: quarantine, isolatedConfiguration: true)
        let indexed: GitOutput
        do {
            indexed = try isolated.run(Self.indexPackArguments + ["--strict"], input: bundle.data)
        } catch {
            throw MultiplayerGitError("Git rejected the incoming pack or its required base is missing.")
        }
        let packID = try Self.indexedPackID(indexed, format: format)
        try verifyContents(bundle.commit, packID: packID, format: format, quarantine: quarantine, git: isolated)

        guard try isolated.run(["merge-base", localHead, bundle.commit], accepting: [0, 1]).status == 0 else {
            throw MultiplayerGitError("The incoming Git commit has no common history with this project.")
        }
        if let oldTip {
            guard try isAncestor(oldTip, of: bundle.commit, git: isolated) else {
                throw MultiplayerGitError("The incoming Git commit diverged from the previously received history.")
            }
            if oldTip == bundle.commit { return ref }
        }

        // Index only validated bytes in the real repository. A temporary keep
        // protects the pack from concurrent Git maintenance until the ref exists.
        let objectDirectory = try git.run(["rev-parse", "--path-format=absolute", "--git-path", "objects"]).text
        let keep = URL(fileURLWithPath: objectDirectory).appendingPathComponent("pack/pack-\(packID).keep")
        let stored = try git.run(Self.indexPackArguments + ["--keep=Conductor multiplayer import"], input: bundle.data)
        defer {
            if stored.text == "keep\t" + packID { try? FileManager.default.removeItem(at: keep) }
        }
        let expected = oldTip ?? String(repeating: "0", count: format.hexLength)
        // No dereferencing and an expected value keep a concurrent update
        // from redirecting this write or replacing an unseen peer commit.
        try git.run(["update-ref", "--no-deref", ref, bundle.commit, expected])
        return ref
    }

    private static let indexPackArguments = [
        "-c", "pack.writeReverseIndex=false", "-c", "pack.threads=2",
        "index-pack", "--stdin", "--max-input-size=\(MultiplayerPack.wireLimit)"
    ]

    private func checkoutHead(_ git: GitCommand, at path: URL) throws -> String {
        guard path.isFileURL, root.isFileURL else {
            throw MultiplayerGitError("Choose a local Git checkout.")
        }
        let path = path.standardizedFileURL.resolvingSymlinksInPath()
        guard let physical = Self.physicalPath(path),
              let rootPath = Self.physicalPath(root),
              try git.run(["rev-parse", "--show-toplevel"]).text == rootPath else {
            throw MultiplayerGitError("Open the root of the project’s Git checkout.")
        }
        if physical != rootPath {
            let registered = try git.run(["worktree", "list", "--porcelain", "-z"]).data
            let key = Data("worktree \(physical)".utf8)
            guard registered.split(separator: 0).contains(key),
                  try git.run(["rev-parse", "--show-toplevel"], at: path).text == physical,
                  try git.run(["rev-parse", "--path-format=absolute", "--git-common-dir"], at: path).text
                    == git.run(["rev-parse", "--path-format=absolute", "--git-common-dir"]).text else {
                throw MultiplayerGitError("The checkout does not belong to this Git project.")
            }
        }
        guard try git.run(["rev-parse", "--is-shallow-repository"]).text == "false" else {
            throw MultiplayerGitError("Multiplayer Git exchange requires a complete repository history.")
        }
        return try git.run(["rev-parse", "--verify", "HEAD^{commit}"], at: path).text
    }

    private struct ObjectFormat {
        let name: String
        let hashBytes: Int
        var hexLength: Int { hashBytes * 2 }
    }

    private func objectFormat(_ git: GitCommand) throws -> ObjectFormat {
        let algorithm = try git.run(["rev-parse", "--show-object-format"]).text
        switch algorithm {
        case "sha1": return ObjectFormat(name: algorithm, hashBytes: 20)
        case "sha256": return ObjectFormat(name: algorithm, hashBytes: 32)
        default: throw MultiplayerGitError("Unsupported Git object format.")
        }
    }

    private func makeQuarantine(_ git: GitCommand, format: ObjectFormat) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("conductor-git-" + UUID().uuidString,
                                                                                      isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        do {
            let objects = try git.run(["rev-parse", "--path-format=absolute", "--git-path", "objects"]).text
            guard objects.hasPrefix("/"), !objects.contains(where: \.isNewline) else {
                throw MultiplayerGitError("Unsupported Git object directory path.")
            }
            let isolated = try GitCommand(root: directory, isolatedConfiguration: true)
            try isolated.run(["init", "--quiet", "--bare", "--template=", "--object-format=" + format.name])
            try Data((objects + "\n").utf8).write(to: directory.appendingPathComponent("objects/info/alternates"))
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        return directory
    }

    private func verifyContents(_ commit: String, packID: String, format: ObjectFormat, quarantine: URL,
                                git: GitCommand) throws {
        let index = try Data(contentsOf: quarantine.appendingPathComponent("objects/pack/pack-\(packID).idx"))
        let listed = try git.run(["show-index", "--object-format=" + format.name], input: index).data
        var packed = Set<Data.SubSequence>()
        for line in listed.split(separator: 10) {
            let fields = line.split(separator: 32)
            guard fields.count == 3, fields[1].count == format.hexLength, packed.insert(fields[1]).inserted else {
                throw MultiplayerGitError("The incoming Git pack has an invalid object index.")
            }
        }
        guard packed.contains(Data(commit.utf8)), try git.run(["cat-file", "-t", commit]).text == "commit" else {
            throw MultiplayerGitError("The incoming Git pack does not contain its advertised commit.")
        }
        let reachable = try git.run(["rev-list", "--objects", "--no-object-names", commit],
                                    limit: 128 * 1024 * 1024, stopOnOverflow: true).data
        var start = reachable.startIndex
        for end in reachable.indices where reachable[end] == 10 {
            packed.remove(reachable[start..<end])
            if packed.isEmpty { return }
            start = end + 1
        }
        throw MultiplayerGitError("The incoming Git pack contains objects outside the advertised history.")
    }

    private func isAncestor(_ base: String, of tip: String, git: GitCommand) throws -> Bool {
        try git.run(["merge-base", "--is-ancestor", base, tip], accepting: [0, 1]).status == 0
    }

    private static func indexedPackID(_ output: GitOutput, format: ObjectFormat) throws -> String {
        let fields = output.text.split(separator: "\t")
        guard fields.count == 2, fields[0] == "pack", isObjectID(String(fields[1]), length: format.hexLength) else {
            throw MultiplayerGitError("Git returned an invalid incoming pack ID.")
        }
        return String(fields[1])
    }

    private static func isObjectID(_ value: String, length: Int) -> Bool {
        value.utf8.count == length && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func isRefComponent(_ value: String) -> Bool {
        (1...32).contains(value.utf8.count) && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...122).contains($0) || $0 == 45
        }
    }

    private static func physicalPath(_ path: URL) -> String? {
        guard let result = realpath(path.path, nil) else { return nil }
        defer { free(result) }
        return String(cString: result)
    }
}

struct MultiplayerGitError: LocalizedError {
    let errorDescription: String?

    init(_ message: String) {
        errorDescription = message
    }
}

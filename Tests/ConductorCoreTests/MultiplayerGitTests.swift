import Foundation
import XCTest
@testable import ConductorCore

final class MultiplayerGitTests: XCTestCase {
    private var fixture: URL!
    private var sender: URL!
    private var receiver: URL!
    private var base: String!
    private let peer = "alice"
    private let workspace = "feature"
    private var senderGit: MultiplayerGit { MultiplayerGit(root: sender) }
    private var receiverGit: MultiplayerGit { MultiplayerGit(root: receiver) }

    override func setUpWithError() throws {
        fixture = FileManager.default.temporaryDirectory.appendingPathComponent("Multiplayer Git \(UUID())")
        sender = fixture.appendingPathComponent("source repo")
        receiver = fixture.appendingPathComponent("destination repo")
        try FileManager.default.createDirectory(at: sender, withIntermediateDirectories: true)
        try git(sender, "init", "-q", "--template=", "-b", "main", "--object-format=sha1")
        try write("common", to: "shared", at: sender)
        base = try commit("Common history", at: sender)
        try FileManager.default.copyItem(at: sender, to: receiver)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: fixture)
    }

    func testInitialAndIncrementalTransfersLeaveDivergentDirtyCheckoutsAlone() throws {
        let worktrees = GitWorktrees(root: sender, storage: fixture.appendingPathComponent("worktrees"))
        let work = try worktrees.create(id: "feature", title: "Feature")
        try write("first committed version", to: "shared", at: work.path)
        let first = try commit("First worker commit", at: work.path)
        try write("first receiver version", to: "shared", at: receiver)
        let receiverHead = try commit("Receiver changed the same path", at: receiver)
        try write("local staged", to: "shared", at: receiver)
        try git(receiver, "add", "shared")
        try write("local unstaged", to: "shared", at: receiver)
        try write("private untracked", to: "scratch", at: receiver)
        let receiverIndex = try Data(contentsOf: receiver.appendingPathComponent(".git/index"))
        let localStatus = try git(receiver, "--no-optional-locks", "status", "--porcelain")
        try write("worker uncommitted", to: "shared", at: work.path)
        try write("worker private", to: "notes", at: work.path)

        XCTAssertEqual(try senderGit.head(at: work.path), first)
        let initial = try senderGit.export(at: work.path, since: nil)
        let ref = try receiverGit.importBundle(initial, peer: peer, workspace: workspace)
        XCTAssertEqual(ref, "refs/conductor/multiplayer/alice/feature")
        XCTAssertEqual(try git(receiver, "show", ref + ":shared"), "first committed version")
        XCTAssertEqual(try git(receiver, "ls-tree", "--name-only", ref), "shared")

        try write("second committed version", to: "shared", at: work.path)
        let second = try commit("Second worker commit", at: work.path, paths: ["shared"])
        let incremental = try senderGit.export(at: work.path, since: first)
        XCTAssertEqual(incremental.commit, second)
        XCTAssertLessThan(incremental.data.count, try senderGit.export(at: work.path, since: nil).data.count)
        XCTAssertEqual(try receiverGit.importBundle(incremental, peer: peer, workspace: workspace), ref)
        XCTAssertEqual(try receiverGit.importBundle(incremental, peer: peer, workspace: workspace), ref)
        XCTAssertEqual(try git(receiver, "show", ref + ":shared"), "second committed version")
        XCTAssertEqual(try git(receiver, "rev-parse", "HEAD"), receiverHead)
        XCTAssertEqual(try git(receiver, "--no-optional-locks", "status", "--porcelain"), localStatus)
        XCTAssertEqual(try Data(contentsOf: receiver.appendingPathComponent(".git/index")), receiverIndex)
        XCTAssertEqual(try String(contentsOf: receiver.appendingPathComponent("shared"), encoding: .utf8), "local unstaged")
        XCTAssertEqual(try String(contentsOf: receiver.appendingPathComponent("scratch"), encoding: .utf8), "private untracked")
        XCTAssertTrue(try senderGit.export(at: work.path, since: second).data.isEmpty)
        XCTAssertThrowsError(try senderGit.export(at: receiver, since: nil))
    }

    func testRejectsRefRewindAndUnrelatedHistoryWithoutStoringObjects() throws {
        try write("first", to: "shared", at: sender)
        let first = try commit("First commit", at: sender)
        let initial = try senderGit.export(at: sender, since: base)
        let ref = try receiverGit.importBundle(initial, peer: peer, workspace: workspace)
        try git(sender, "switch", "-qc", "diverged", base)
        try write("divergent", to: "shared", at: sender)
        let divergent = try commit("Divergent commit", at: sender)
        let conflict = try senderGit.export(at: sender, since: base)
        XCTAssertThrowsError(try senderGit.export(at: sender, since: first))
        XCTAssertThrowsError(try receiverGit.importBundle(conflict, peer: peer, workspace: workspace)) {
            XCTAssertTrue($0.localizedDescription.contains("diverged"))
        }
        XCTAssertThrowsError(try git(receiver, "cat-file", "-t", divergent))
        let otherRef = try receiverGit.importBundle(conflict, peer: peer, workspace: "other-work")
        XCTAssertEqual(try git(receiver, "rev-parse", otherRef), divergent)
        XCTAssertEqual(try git(receiver, "rev-parse", ref), first)
        XCTAssertEqual(try git(receiver, "rev-parse", "HEAD"), base)

        let unrelated = fixture.appendingPathComponent("unrelated")
        try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: false)
        try git(unrelated, "init", "-q", "--template=", "--object-format=sha1")
        try write("unrelated", to: "different", at: unrelated)
        let unrelatedHead = try commit("No common ancestor", at: unrelated)
        let pack = try MultiplayerGit(root: unrelated).export(at: unrelated, since: nil)
        XCTAssertThrowsError(try receiverGit.importBundle(pack, peer: peer, workspace: "unrelated")) {
            XCTAssertTrue($0.localizedDescription.contains("no common history"))
        }
        XCTAssertThrowsError(try git(receiver, "cat-file", "-t", unrelatedHead))
    }

    func testRejectsMalformedPacksMissingBasesAndRefInjection() throws {
        try write("first", to: "shared", at: sender)
        let first = try commit("First commit", at: sender)
        try write("second", to: "shared", at: sender)
        let second = try commit("Second commit", at: sender)
        let full = try senderGit.export(at: sender, since: nil)
        let incremental = try senderGit.export(at: sender, since: first)
        var corrupt = full.data
        corrupt[corrupt.count - 1] ^= 1
        let malformed = [
            MultiplayerBundle(commit: second, data: corrupt),
            MultiplayerBundle(commit: second, data: full.data.dropLast()),
            MultiplayerBundle(commit: second, data: Data("not a pack".utf8)),
            MultiplayerBundle(commit: first + "^{commit}", data: full.data),
            MultiplayerBundle(commit: String(repeating: "a", count: 40), data: full.data),
            incremental
        ]
        for bundle in malformed {
            XCTAssertThrowsError(try receiverGit.importBundle(bundle, peer: peer, workspace: workspace))
        }
        XCTAssertThrowsError(try receiverGit.importBundle(full, peer: "../heads", workspace: "main"))
        XCTAssertThrowsError(try receiverGit.importBundle(full, peer: peer, workspace: "feature.lock"))
        XCTAssertEqual(try git(receiver, "for-each-ref", "refs/conductor/"), "")
        XCTAssertThrowsError(try git(receiver, "cat-file", "-t", second))
        let symbolic = "refs/conductor/multiplayer/alice/feature"
        try git(receiver, "symbolic-ref", symbolic, "refs/heads/main")
        XCTAssertThrowsError(try receiverGit.importBundle(full, peer: peer, workspace: workspace))
        XCTAssertEqual(try git(receiver, "rev-parse", "HEAD"), base)
    }

    func testRejectsAnUnadvertisedObjectInAValidPack() throws {
        try git(sender, "switch", "-qc", "unrelated", base)
        try write("side history", to: "side", at: sender)
        let extra = try commit("Extra commit", at: sender)
        try git(sender, "switch", "-q", "main")
        try write("advertised", to: "shared", at: sender)
        let tip = try commit("Advertised commit", at: sender)
        let command = try GitCommand(root: sender)
        let packed = try command.run(["pack-objects", "--stdout", "--revs", "--delta-base-offset"],
                                     input: Data("\(tip)\n\(extra)\n^\(base!)\n".utf8)).data
        XCTAssertThrowsError(try receiverGit.importBundle(MultiplayerBundle(commit: tip, data: packed),
                                                          peer: peer, workspace: workspace)) {
            XCTAssertTrue($0.localizedDescription.contains("outside the advertised history"))
        }
        XCTAssertThrowsError(try git(receiver, "cat-file", "-t", extra))
        XCTAssertThrowsError(try git(receiver, "cat-file", "-t", tip))
    }

    func testImportedBaseCheckoutDisablesFiltersAndHooks() throws {
        try write("shared filter=peer\n", to: ".gitattributes", at: sender)
        try write("imported content", to: "shared", at: sender)
        let tip = try commit("Imported base", at: sender)
        try write("private local edits", to: "shared", at: receiver)
        try git(receiver, "config", "core.hooksPath", ".git/hooks")
        let script = fixture.appendingPathComponent("side-effect")
        let command = "touch '\(script.path)'"
        try git(receiver, "config", "filter.peer.smudge", command)
        try git(receiver, "config", "filter.peer.clean", command)
        try git(receiver, "config", "filter.peer.required", "true")
        let hooks = receiver.appendingPathComponent(".git/hooks")
        try FileManager.default.createDirectory(at: hooks, withIntermediateDirectories: true)
        for hook in ["post-checkout", "reference-transaction"] {
            let path = hooks.appendingPathComponent(hook)
            try Data("#!/bin/sh\n\(command)\n".utf8).write(to: path)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
        }
        let incoming = try senderGit.export(at: sender, since: base)
        _ = try receiverGit.importBundle(incoming, peer: peer, workspace: workspace)
        let worktrees = GitWorktrees(root: receiver, storage: fixture.appendingPathComponent("received work"))
        let work = try worktrees.create(id: "dispatch", title: "Remote task", base: tip)
        XCTAssertEqual(work.base, tip)
        XCTAssertEqual(work.clonedFiles, 0)
        XCTAssertEqual(try String(contentsOf: work.path.appendingPathComponent("shared"), encoding: .utf8), "imported content")
        XCTAssertEqual(try String(contentsOf: receiver.appendingPathComponent("shared"), encoding: .utf8), "private local edits")
        XCTAssertEqual(try worktrees.create(id: "dispatch", title: "Remote task", base: tip), work)
        XCTAssertThrowsError(try worktrees.create(id: "dispatch", title: "Another remote task", base: base))
        XCTAssertThrowsError(try worktrees.create(id: "invalid", title: "Remote task", base: "HEAD"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: script.path))
    }

    func testPackBoundsRejectOversizedObjectClaims() throws {
        // A single blob header claiming 256 MiB plus one byte. Reject the
        // claim before reading its compressed body or handing it to Git.
        var pack = Data([80, 65, 67, 75, 0, 0, 0, 2, 0, 0, 0, 1, 0xb1, 0x80, 0x80, 0x80, 0x08])
        pack.append(Data(repeating: 0, count: 20))
        XCTAssertThrowsError(try MultiplayerPack.validate(pack, hashBytes: 20)) {
            XCTAssertTrue($0.localizedDescription.contains("256 MiB"))
        }
    }

    func testSHA256TransferAcceptsOffsetDeltas() throws {
        let source = fixture.appendingPathComponent("sha256 sender")
        let destination = fixture.appendingPathComponent("sha256 receiver")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        try git(source, "init", "-q", "--template=", "-b", "main", "--object-format=sha256")
        try write("common", to: "shared", at: source)
        let base = try commit("Shared SHA-256 base", at: source)
        try FileManager.default.copyItem(at: source, to: destination)

        // Different versions of the same large file give Git an offset delta
        // to encode even though the pack does not contain the common base.
        var state: UInt32 = 1
        var bytes = Data()
        for _ in 0..<64 * 1024 {
            state = state &* 1_664_525 &+ 1_013_904_223
            bytes.append(UInt8(truncatingIfNeeded: state >> 24))
        }
        let name = "binary"
        try bytes.write(to: source.appendingPathComponent(name))
        try commit("Add binary", at: source)
        bytes[500] ^= 1
        try bytes.write(to: source.appendingPathComponent(name))
        let tip = try commit("Edit binary", at: source)
        let packed = try MultiplayerGit(root: source).export(at: source, since: base)
        let ref = try MultiplayerGit(root: destination).importBundle(packed, peer: peer, workspace: workspace)
        XCTAssertEqual(try git(destination, "rev-parse", ref), tip)
        let packs = try FileManager.default.contentsOfDirectory(at: destination.appendingPathComponent(".git/objects/pack"),
                                                                includingPropertiesForKeys: nil)
        let index = try XCTUnwrap(packs.first { $0.pathExtension == "idx" })
        XCTAssertTrue(try git(destination, "verify-pack", "-v", index.path).contains("chain length = 1"))
        XCTAssertFalse(packs.contains { $0.pathExtension == "keep" })
    }

    @discardableResult
    private func git(_ root: URL, _ arguments: String...) throws -> String {
        try GitCommand(root: root, isolatedConfiguration: true).run(arguments).text
    }

    private func write(_ value: String, to name: String, at path: URL) throws {
        try Data(value.utf8).write(to: path.appendingPathComponent(name))
    }

    @discardableResult
    private func commit(_ message: String, at path: URL, paths: [String] = ["."]) throws -> String {
        let command = try GitCommand(root: path, isolatedConfiguration: true)
        try command.run(["add", "--"] + paths)
        try command.run(["-c", "user.name=Multiplayer Git", "-c", "user.email=test@example.invalid", "commit", "-qm", message])
        return try command.run(["rev-parse", "HEAD"]).text
    }
}

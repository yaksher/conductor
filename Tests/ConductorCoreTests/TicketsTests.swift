import Dispatch
import Foundation
import XCTest
@testable import ConductorCore

final class TicketsTests: XCTestCase {
    private var root: URL!
    private var store: TicketStore!
    private var files: URL { root.appendingPathComponent(".conductor/tasks") }
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("Conductor tickets \(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        store = TicketStore(root: root)
    }

    override func tearDownWithError() throws { try fm.removeItem(at: root) }

    @discardableResult
    private func git(_ arguments: String...) throws -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        proc.arguments = ["-C", root.path] + arguments
        proc.environment = [
            "PATH": "/usr/bin:/bin", "HOME": root.path, "LC_ALL": "C",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_TERMINAL_PROMPT": "0"
        ]
        proc.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        let completion = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in completion.signal() }
        try proc.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        completion.wait()
        let text = String(decoding: data, as: UTF8.self)
        guard proc.terminationStatus == 0 else {
            throw NSError(domain: "Ticket fixture", code: Int(proc.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: "git \(arguments) failed. \(text)"])
        }
        return text
    }

    private func startGit() throws {
        try git("init", "-b", "main")
        try git("config", "user.email", "tests@example.invalid")
        try git("config", "user.name", "Ticket Tests")
        try write("v1", "README")
        try git("add", "--", "README")
        try git("commit", "-m", "Initial commit")
    }

    private func write(_ text: String, _ path: String) throws {
        try Data(text.utf8).write(to: root.appendingPathComponent(path))
    }

    private func names() throws -> [String] { try fm.contentsOfDirectory(atPath: files.path).sorted() }

    func testBatchForwardReferencesAndDatesRoundTrip() throws {
        XCTAssertEqual(try store.load(), [])
        XCTAssertEqual(try store.saveBatch([]), [])
        XCTAssertFalse(fm.fileExists(atPath: files.path))
        let parent = Ticket(id: "Phase-1", title: "  Deliver v1  ", details: "Write docs\nSend update 🗺️")
        let first = Ticket(id: "build", title: "Build", parentID: parent.id, assignee: "worker-1", labels: [" cli "])
        let last = Ticket(id: "ship", title: "Ship", parentID: parent.id, dependencies: [first.id])
        let batch = try store.saveBatch([last, first, parent], commit: false)
        XCTAssertEqual(batch.map(\.id), ["ship", "build", "Phase-1"])
        XCTAssertEqual(batch[1].labels, ["cli"])
        XCTAssertEqual(batch[2].title, "Deliver v1")
        XCTAssertEqual(Set(try TicketStore(root: root).load()), Set(batch))
        XCTAssertEqual(try names(), ["Phase-1.json", "build.json", "ship.json"])
        XCTAssertEqual(Set(TicketStore.ready(in: batch).map(\.id)), ["build", "Phase-1"])
        let raw = try String(contentsOf: files.appendingPathComponent("Phase-1.json"), encoding: .utf8)
        XCTAssertTrue(raw.contains("\n  \"createdAt\" : \""))
        XCTAssertTrue(raw.contains("Z\""))
        var ship = batch[0]
        ship.status = .inProgress
        XCTAssertThrowsError(try store.save(ship, commit: false))
        var build = batch[1]
        build.status = .done
        let final = try store.saveBatch([ship, build], commit: false)
        XCTAssertEqual(final.map(\.status), [.inProgress, .done])
        build = final[1]
        build.status = .todo
        XCTAssertEqual(try store.save(build, commit: false).status, .todo)
        XCTAssertEqual(Set(TicketStore.ready(in: try store.load()).map(\.id)), ["build", "Phase-1"])
    }

    func testMissingReferencesCyclesAndDuplicateIDsAreAtomic() throws {
        let good = Ticket(id: "ok", title: "Unrelated")
        let cases: [[Ticket]] = [
            [Ticket(id: "id", title: "Orphan", parentID: "unknown")],
            [Ticket(id: "x", title: "Self", dependencies: ["x"])],
            [Ticket(id: "x", title: "One", dependencies: ["y"]), Ticket(id: "y", title: "Two", dependencies: ["x"])],
            [Ticket(id: "x", title: "One", parentID: "y"), Ticket(id: "y", title: "Two", parentID: "x")],
            [Ticket(id: "a", title: "One"), Ticket(id: "a", title: "Two")],
            [Ticket(id: "a", title: "One"), Ticket(id: "A", title: "Two")],
            [Ticket(id: "b", title: "Missing", dependencies: ["unknown"])],
            [Ticket(id: "b", title: "Duplicate dependencies", dependencies: ["ok", "ok"])]
        ]
        for invalid in cases {
            XCTAssertThrowsError(try store.saveBatch([good] + invalid, commit: false))
            XCTAssertEqual(try names(), [])
        }
    }

    func testRejectsInvalidOrOversizedInputWithoutChangingExistingTickets() throws {
        let initial = try store.save(Ticket(id: "valid", title: "Keep"), commit: false)
        var updated = initial
        updated.title = "Changed"
        let invalid = [
            Ticket(id: "../escape", title: "Escape"),
            Ticket(id: ".", title: "Invalid"),
            Ticket(id: "a/b", title: "Invalid"),
            Ticket(id: "a\0", title: "Invalid"),
            Ticket(title: "\n  "),
            Ticket(title: "Bad\nline"),
            Ticket(title: "Hidden", details: "a\0b"),
            Ticket(title: "Labels", labels: ["one", "ONE"]),
            Ticket(title: "Blank assignee", assignee: ""),
            Ticket(title: "Oversized", details: String(repeating: "a", count: 2 * 1024 * 1024))
        ]
        for ticket in invalid {
            XCTAssertThrowsError(try store.saveBatch([updated, ticket], commit: false))
            XCTAssertEqual(try names(), ["valid.json"])
            XCTAssertEqual(try store.load(), [initial])
        }
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent(".conductor/escape.json").path))
    }

    func testConcurrentWritersAndStaleUpdates() throws {
        let existing = try store.save(Ticket(id: "common", title: "Start"), commit: false)
        let project = try XCTUnwrap(root)
        DispatchQueue.concurrentPerform(iterations: 16) { i in
            let another = TicketStore(root: project)
            var candidate = existing
            candidate.title = "Writer \(i)"
            _ = try? another.save(candidate, commit: false)
            do {
                try another.save(Ticket(id: "item\(i)", title: "Item", parentID: existing.id), commit: false)
            } catch {
                XCTFail("Concurrent save failed. \(error)")
            }
        }
        let current = try store.load()
        XCTAssertEqual(current.count, 17)
        let saved = try XCTUnwrap(current.first { $0.id == existing.id })
        XCTAssertTrue(saved.title.hasPrefix("Writer "))
        XCTAssertGreaterThan(saved.updatedAt, existing.updatedAt)
        XCTAssertThrowsError(try store.save(existing, commit: false))
        XCTAssertThrowsError(try store.save(Ticket(id: existing.id, title: "Duplicate"), commit: false))
        XCTAssertEqual(try store.save(saved, commit: false), saved)
    }

    func testMalformedTicketOrFilenameStopsWrites() throws {
        try store.save(Ticket(id: "source", title: "Valid"), commit: false)
        let other = files.appendingPathComponent("other.json")
        try fm.copyItem(at: files.appendingPathComponent("source.json"), to: other)
        XCTAssertThrowsError(try store.load())
        XCTAssertThrowsError(try store.save(Ticket(title: "Blocked"), commit: false))
        try Data("broken".utf8).write(to: other)
        XCTAssertThrowsError(try store.load())
        try fm.removeItem(at: other)
        XCTAssertEqual(try store.load().count, 1)
    }

    func testRejectsSymlinkDirectoriesAndHardlinkedOrSymlinkTickets() throws {
        let alias = root.appendingPathComponent(".conductor")
        let outside = root.appendingPathComponent("elsewhere")
        try fm.createDirectory(at: outside, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: alias, withDestinationURL: outside)
        XCTAssertThrowsError(try store.load())
        XCTAssertThrowsError(try store.save(Ticket(title: "No"), commit: false))
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: outside.path).isEmpty)
        try fm.removeItem(at: alias)
        try fm.createDirectory(at: alias, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: files, withDestinationURL: outside)
        XCTAssertThrowsError(try store.save(Ticket(title: "No"), commit: false))
        try fm.removeItem(at: files)
        let base = try store.save(Ticket(id: "base", title: "Keep"), commit: false)
        let url = files.appendingPathComponent("base.json")
        let backup = outside.appendingPathComponent("copy")
        try fm.moveItem(at: url, to: backup)
        try fm.createSymbolicLink(at: url, withDestinationURL: backup)
        XCTAssertThrowsError(try store.load())
        XCTAssertThrowsError(try store.save(base, commit: false))
        try fm.removeItem(at: url)
        try fm.linkItem(at: backup, to: url)
        XCTAssertThrowsError(try store.load())
        XCTAssertThrowsError(try store.save(base, commit: false))
    }

    func testGitCommitDoesNotIncludeOrModifyOtherChanges() throws {
        try startGit()
        try write("v2", "README")
        try git("add", "--", "README")
        try write("v3", "README")
        try write("private", "untracked")
        let userIndex = try git("diff", "--cached")
        let userWorktree = try git("diff")
        let batch = try store.saveBatch([
            Ticket(id: "feature", title: "Feature"),
            Ticket(id: "part", title: "Part", parentID: "feature")
        ])
        XCTAssertEqual(try git("rev-list", "--count", "HEAD"), "2\n")
        XCTAssertEqual(try git("diff", "--name-only", "HEAD^", "HEAD"),
                       ".conductor/tasks/feature.json\n.conductor/tasks/part.json\n")
        XCTAssertEqual(try git("diff", "--cached"), userIndex)
        XCTAssertEqual(try git("diff"), userWorktree)
        XCTAssertEqual(try git("status", "--porcelain"), "MM README\n?? untracked\n")
        let original = files.appendingPathComponent("part.json")
        let before = try fm.attributesOfItem(atPath: original.path)[.systemFileNumber] as? NSNumber
        XCTAssertEqual(try store.saveBatch(batch), batch)
        XCTAssertEqual(try fm.attributesOfItem(atPath: original.path)[.systemFileNumber] as? NSNumber, before)
        XCTAssertEqual(try git("rev-list", "--count", "HEAD"), "2\n")
        try write(" \n" + (try git("show", "HEAD:.conductor/tasks/part.json")), ".conductor/tasks/part.json")
        try git("add", "--", ".conductor/tasks/part.json")
        let updatedIndex = try git("diff", "--cached")
        var updated = batch[0]
        updated.title = "Updated"
        let result = try store.save(updated)
        XCTAssertEqual(try git("diff", "--name-only", "HEAD^", "HEAD"), ".conductor/tasks/feature.json\n")
        XCTAssertEqual(try git("diff", "--cached"), updatedIndex)
        XCTAssertTrue(try store.load().contains(result))
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("untracked"), encoding: .utf8), "private")
    }

    func testRefusesStagedAndUnstagedTicketCollisions() throws {
        try startGit()
        let original = try store.save(Ticket(id: "one", title: "Keep"))
        var change = original
        change.title = "Attempted edit"
        let path = ".conductor/tasks/one.json"
        let head = try git("rev-parse", "HEAD")
        try write(" " + (try git("show", "HEAD:\(path)")), path)
        let local = try git("diff")
        XCTAssertThrowsError(try store.save(change))
        XCTAssertEqual(try git("diff"), local)
        try git("add", "--", path)
        let staged = try git("diff", "--cached")
        XCTAssertThrowsError(try store.saveBatch([Ticket(id: "new", title: "New"), change]))
        XCTAssertEqual(try git("diff", "--cached"), staged)
        XCTAssertEqual(try names(), ["one.json"])
        try git("rm", "-f", "--cached", "--", path)
        XCTAssertThrowsError(try store.save(change))
        XCTAssertEqual(try git("rev-parse", "HEAD"), head)
        XCTAssertEqual(try names(), ["one.json"])
    }

    func testGitRefFailureRestoresTicketAndIndex() throws {
        try startGit()
        let original = try store.save(Ticket(id: "atomic", title: "Keep"))
        var change = original
        change.title = "Reject"
        try write("staged", "README")
        try git("add", "--", "README")
        let originalIndex = try Data(contentsOf: root.appendingPathComponent(".git/index"))
        try write("busy", ".git/refs/heads/main.lock")
        XCTAssertThrowsError(try store.saveBatch([change, Ticket(id: "new", title: "Also reject")]))
        XCTAssertEqual(try names(), ["atomic.json"])
        XCTAssertEqual(try store.load(), [original])
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(".git/index")), originalIndex)
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent(".git/index.lock").path))
        XCTAssertEqual(try git("rev-list", "--count", "HEAD"), "2\n")
    }

    func testGitLockAndInProgressMergeDoNotGetOverwritten() throws {
        try startGit()
        try write("busy", ".git/index.lock")
        XCTAssertThrowsError(try store.save(Ticket(title: "No")))
        XCTAssertEqual(try names(), [])
        let lock = root.appendingPathComponent(".git/index.lock")
        XCTAssertEqual(try String(contentsOf: lock, encoding: .utf8), "busy")
        try fm.removeItem(at: lock)
        try write(try git("rev-parse", "HEAD"), ".git/MERGE_HEAD")
        XCTAssertThrowsError(try store.save(Ticket(title: "No")))
        XCTAssertEqual(try names(), [])
        XCTAssertEqual(try git("rev-list", "--count", "HEAD"), "1\n")
    }

    func testGitDoesNotRunHooksFiltersOrSigning() throws {
        try startGit()
        for name in ["pre-commit", "post-commit", "reference-transaction"] {
            let path = ".git/hooks/" + name
            try write("#!/bin/sh\n/usr/bin/touch did-run-hook\nexit 1\n", path)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.appendingPathComponent(path).path)
        }
        try write("*.json filter=bad\n", ".gitattributes")
        try git("config", "filter.bad.clean", "/usr/bin/touch did-run-filter; exit 1")
        try git("config", "filter.bad.required", "true")
        try git("config", "commit.gpgSign", "true")
        try git("config", "gpg.program", "/does/not/exist")
        let initial = try store.save(Ticket(id: "safe", title: "Initial"))
        var update = initial
        update.title = "Updated"
        let revised = try store.save(update)
        XCTAssertEqual(try store.load(), [revised])
        for marker in ["did-run-hook", "did-run-filter"] {
            XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent(marker).path))
        }
    }

    func testRequiresRepositoryRootForDefaultSave() throws {
        XCTAssertThrowsError(try store.save(Ticket(title: "No Git")))
        XCTAssertEqual(try names(), [])
        try startGit()
        let nested = root.appendingPathComponent("other")
        try fm.createDirectory(at: nested, withIntermediateDirectories: false)
        XCTAssertThrowsError(try TicketStore(root: nested).save(Ticket(title: "Not a root")))
        XCTAssertEqual(try git("rev-list", "--count", "HEAD"), "1\n")
    }

    func testRejectsRedirectedGitMetadataButAllowsRegisteredLinkedWorktree() throws {
        try startGit()
        let other = root.appendingPathComponent("unregistered")
        try fm.createDirectory(at: other, withIntermediateDirectories: false)
        try write("gitdir: \(root.path)/.git\n", "unregistered/.git")
        XCTAssertThrowsError(try TicketStore(root: other).save(Ticket(title: "Do not redirect")))
        let linked = root.appendingPathComponent("linked")
        try git("worktree", "add", "--detach", "--", linked.path, "HEAD")
        let local = TicketStore(root: linked)
        let ticket = try local.save(Ticket(title: "Independent checkout"))
        XCTAssertEqual(try local.load(), [ticket])
        XCTAssertEqual(try git("rev-list", "--count", "HEAD"), "1\n")
        XCTAssertEqual(try git("-C", linked.path, "rev-list", "--count", "HEAD"), "2\n")
    }

    func testSplitIndexAndHiddenEntries() throws {
        try startGit()
        let ticket = try store.save(Ticket(id: "item", title: "First"))
        try git("update-index", "--split-index")
        try write("stage me", "README")
        try git("add", "--", "README")
        let staged = try git("diff", "--cached")
        var next = ticket
        next.title = "Second"
        next = try store.save(next)
        XCTAssertEqual(try git("diff", "--cached"), staged)
        XCTAssertEqual(try store.load(), [next])
        try git("update-index", "--assume-unchanged", "--", ".conductor/tasks/item.json")
        next.status = .done
        XCTAssertThrowsError(try store.save(next))
        XCTAssertEqual(try git("diff", "--cached"), staged)
        XCTAssertEqual(try store.load().first?.status, .todo)
    }

    func testRejectsChangedFileModeAndSymlinkedGitIndex() throws {
        try startGit()
        var ticket = try store.save(Ticket(id: "item", title: "One"))
        let path = files.appendingPathComponent("item.json")
        ticket.title = "Two"
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path.path)
        XCTAssertThrowsError(try store.save(ticket))
        XCTAssertTrue(fm.isExecutableFile(atPath: path.path))
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path.path)
        let index = root.appendingPathComponent(".git/index")
        let backup = root.appendingPathComponent("original")
        let bytes = try Data(contentsOf: index)
        try fm.moveItem(at: index, to: backup)
        try fm.createSymbolicLink(at: index, withDestinationURL: backup)
        XCTAssertThrowsError(try store.save(ticket))
        XCTAssertEqual(try Data(contentsOf: backup), bytes)
        XCTAssertEqual(try store.load().first?.title, "One")
    }

    func testIndependentStoresSerializeGitTransactions() throws {
        try startGit()
        let project = try XCTUnwrap(root)
        DispatchQueue.concurrentPerform(iterations: 4) { i in
            do {
                try TicketStore(root: project).save(Ticket(id: "unit-\(i)", title: "Concurrent"))
            } catch {
                XCTFail("Concurrent commit failed. \(error)")
            }
        }
        XCTAssertEqual(try store.load().count, 4)
        XCTAssertEqual(try git("rev-list", "--count", "HEAD"), "5\n")
        XCTAssertTrue(try git("status", "--porcelain").isEmpty)
    }

    func testRejectsUnresolvedStashConflicts() throws {
        try startGit()
        try write("stash", "README")
        try git("stash", "push", "--", "README")
        try write("unrelated edit", "README")
        try git("commit", "-m", "Different edit", "--", "README")
        XCTAssertThrowsError(try git("stash", "apply"))
        let unmerged = try git("ls-files", "--unmerged")
        XCTAssertFalse(unmerged.isEmpty)
        XCTAssertThrowsError(try store.save(Ticket(title: "No")))
        XCTAssertEqual(try git("ls-files", "--unmerged"), unmerged)
        XCTAssertEqual(try git("rev-list", "--count", "HEAD"), "2\n")
        XCTAssertEqual(try names(), [])
    }

    func testBulkCommitAndDeepTreeLookup() throws {
        try startGit()
        let inputs = (0..<512).map { n in
            Ticket(id: "t\(n)", title: "Component \(n)", parentID: n > 0 ? "t\(n-1)" : nil)
        }
        let saved = try store.saveBatch(inputs)
        XCTAssertEqual(Set(try store.load()), Set(saved))
        XCTAssertEqual(Set(try store.load()), Set(saved))
        XCTAssertTrue(try git("status", "--porcelain").isEmpty)
        XCTAssertEqual(try git("rev-list", "--count", "HEAD"), "2\n")
        var first = saved[0]
        first.parentID = saved.last?.id
        XCTAssertThrowsError(try store.save(first))
        XCTAssertEqual(Set(try store.load()), Set(saved))
    }
}

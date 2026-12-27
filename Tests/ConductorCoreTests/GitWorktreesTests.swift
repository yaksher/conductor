import Darwin
import Foundation
import XCTest
@testable import ConductorCore

final class GitWorktreesTests: XCTestCase {
    private let fs = FileManager.default
    private var temporary: URL!
    private var root: URL!
    private var storage: URL!
    private var worktrees: GitWorktrees { GitWorktrees(root: root, storage: storage) }

    override func setUpWithError() throws {
        temporary = fs.temporaryDirectory.appendingPathComponent("Conductor spaces \(UUID())", isDirectory: true)
        root = temporary.appendingPathComponent("source with spaces", isDirectory: true)
        storage = temporary.appendingPathComponent("working copies", isDirectory: true)
        try fs.createDirectory(at: root, withIntermediateDirectories: true)
        try git("init", "-q", "-b", "main")
        try git("config", "user.name", "Worktree Test")
        try git("config", "user.email", "test@example.invalid")
        try git("config", "commit.gpgSign", "false")
    }

    override func tearDownWithError() throws {
        try fs.removeItem(at: temporary)
    }

    func testAutomaticRemovalRequiresMergedTipAndCleanFiles() throws {
        try prepare()
        let ws = try worktrees.create(id: "automatic", title: "Cleanup")
        try git("commit", "--allow-empty", "-qm", "Feature", at: ws.path)
        XCTAssertThrowsError(try worktrees.remove(path: ws.path, mergedWorkspace: ws))
        try git("merge", "--ff-only", ws.branch)
        try write("keep", to: "ignore.txt", at: ws.path)
        XCTAssertThrowsError(try worktrees.remove(path: ws.path, mergedWorkspace: ws))
        try fs.removeItem(at: ws.path.appendingPathComponent("ignore.txt"))
        try worktrees.remove(path: ws.path, mergedWorkspace: ws)
        XCTAssertFalse(fs.fileExists(atPath: ws.path.path))
        try git("rev-parse", "--verify", ws.branch)
    }

    func testAutomaticRemovalRejectsWrongMainLocksSwitchedBranchesAndHiddenChanges() throws {
        try prepare()
        let ws = try worktrees.create(id: "guard", title: "Local")
        func kept(line: UInt = #line) {
            XCTAssertThrowsError(try worktrees.remove(path: ws.path, mergedWorkspace: ws), line: line)
            XCTAssertTrue(fs.fileExists(atPath: ws.path.path), line: line)
        }
        try git("switch", "-qc", "not-main")
        kept()
        try git("switch", "-q", "main")
        try git("worktree", "lock", "--", ws.path.path)
        kept()
        try git("worktree", "unlock", "--", ws.path.path)
        let admin = try git("rev-parse", "--absolute-git-dir", at: ws.path)
        let marker = URL(fileURLWithPath: admin).appendingPathComponent("CHERRY_PICK_HEAD")
        try Data(ws.base.utf8).write(to: marker)
        kept()
        try fs.removeItem(at: marker)
        try git("switch", "-qc", "switched", at: ws.path)
        kept()
        try git("switch", "-q", ws.branch, at: ws.path)
        XCTAssertTrue(worktrees.canRemoveMerged(ws))
        try write("local", to: "hidden", at: ws.path)
        kept()
        try git("update-index", "--assume-unchanged", "hidden", at: ws.path)
        kept()
        XCTAssertEqual(try read("hidden", at: ws.path), "local")
    }

    private func prepare() throws {
        try write("ignore.txt\n", to: ".gitignore")
        try write("clean", to: "nested/file name")
        try write("newline", to: "strange\nfile")
        try write("original", to: "staged")
        try write("original", to: "hidden")
        try write("#!/bin/sh\nexit 0\n", to: "script", executable: true)
        try fs.createSymbolicLink(atPath: root.appendingPathComponent("link").path, withDestinationPath: "nested/file name")
        try git("add", "--all")
        try git("commit", "-qm", "Initial")
    }

    private func read(_ name: String, at path: URL? = nil) throws -> String {
        try String(contentsOf: (path ?? root).appendingPathComponent(name), encoding: .utf8)
    }

    private func write(_ content: String, to name: String, at path: URL? = nil, executable: Bool = false) throws {
        let destination = (path ?? root).appendingPathComponent(name)
        try fs.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: destination)
        if executable { try fs.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destination.path) }
    }

    @discardableResult
    private func git(_ args: String..., at path: URL? = nil) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", "-C", (path ?? root).path] + args
        process.environment = ["HOME": temporary.path, "PATH": "/usr/bin:/bin", "LC_ALL": "C", "GIT_CONFIG_NOSYSTEM": "1"]
        let pipe = Pipe()
        process.standardOutput = pipe
        let errors = try XCTUnwrap(tmpfile())
        defer { fclose(errors) }
        let handle = FileHandle(fileDescriptor: fileno(errors), closeOnDealloc: false)
        process.standardError = handle
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        exited.wait()
        guard process.terminationStatus == 0 else {
            try handle.seek(toOffset: 0)
            let detail = String(decoding: try handle.readToEnd() ?? Data(), as: UTF8.self)
            throw NSError(domain: "GitFixture", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: detail])
        }
        return output.trimmingCharacters(in: .newlines)
    }

    func testEmptyRepositoryAndSubdirectory() throws {
        XCTAssertThrowsError(try worktrees.validate())
        XCTAssertThrowsError(try worktrees.create(id: "initial", title: "First"))
        XCTAssertFalse(fs.fileExists(atPath: storage.path))
        try prepare()
        try worktrees.validate()
        XCTAssertThrowsError(try GitWorktrees(root: root.appendingPathComponent("nested"), storage: storage).validate())
        XCTAssertThrowsError(try GitWorktrees(root: temporary, storage: storage).validate())
    }

    func testFreshCheckoutAndReuse() throws {
        try prepare()
        let base = try git("rev-parse", "HEAD")
        let ws = try worktrees.create(id: "workspace_1", title: "Single /  feature: !! 📐; echo '$HOME'")
        XCTAssertEqual(ws.base, base)
        XCTAssertTrue(ws.branch.hasPrefix("conductor/single-feature-echo-home-"))
        XCTAssertEqual(ws.path.lastPathComponent, "workspace_1")
        XCTAssertEqual(try git("branch", "--show-current", at: ws.path), ws.branch)
        XCTAssertEqual(try git("rev-parse", "HEAD", at: ws.path), base)
        XCTAssertEqual(try git("branch", "--show-current"), "main")
        XCTAssertTrue(try worktrees.inspect(path: root).isClean)
        XCTAssertTrue(try worktrees.inspect(path: ws.path).isClean)
        XCTAssertEqual(try read("nested/file name", at: ws.path), "clean")
        XCTAssertEqual(try read("strange\nfile", at: ws.path), "newline")
        XCTAssertTrue(fs.isExecutableFile(atPath: ws.path.appendingPathComponent("script").path))
        XCTAssertEqual(try fs.destinationOfSymbolicLink(atPath: ws.path.appendingPathComponent("link").path), "nested/file name")
        // CoW availability depends on the filesystem of the test runner.
        let probe = temporary.appendingPathComponent("clone-probe")
        if clonefile(root.appendingPathComponent("script").path, probe.path, 0) == 0 {
            XCTAssertGreaterThan(ws.clonedFiles, 0)
        }
        let file = try FileHandle(forWritingTo: ws.path.appendingPathComponent("nested/file name"))
        try file.write(contentsOf: Data("other".utf8))
        try file.close()
        XCTAssertEqual(try read("nested/file name"), "clean")
        XCTAssertEqual(try worktrees.create(id: "workspace_1", title: "Renamed"), ws)
        XCTAssertEqual(try read("nested/file name", at: ws.path), "other")
        let second = try worktrees.create(id: "another", title: "📐")
        XCTAssertTrue(second.branch.hasPrefix("conductor/workspace-"))
        XCTAssertNotEqual(second.path, ws.path)
        XCTAssertEqual(try read("nested/file name", at: second.path), "clean")
    }

    func testDirtyRootCannotLeakIntoWorktree() throws {
        try prepare()
        try write("unstaged", to: "nested/file name")
        try write("staged", to: "staged")
        try git("add", "--", "staged")
        try git("update-index", "--assume-unchanged", "hidden")
        try write("private change", to: "hidden")
        try fs.removeItem(at: root.appendingPathComponent("script"))
        try write("untracked", to: "scratch")
        try write("ignored", to: "ignore.txt")
        let before = try git("status", "--porcelain")
        let ws = try worktrees.create(id: "w", title: "A task")
        XCTAssertEqual(try read("nested/file name", at: ws.path), "clean")
        XCTAssertEqual(try read("staged", at: ws.path), "original")
        XCTAssertEqual(try read("hidden", at: ws.path), "original")
        XCTAssertTrue(fs.isExecutableFile(atPath: ws.path.appendingPathComponent("script").path))
        XCTAssertFalse(fs.fileExists(atPath: ws.path.appendingPathComponent("ignore.txt").path))
        XCTAssertFalse(fs.fileExists(atPath: ws.path.appendingPathComponent("scratch").path))
        XCTAssertTrue(try worktrees.inspect(path: ws.path).isClean)
        XCTAssertFalse(try worktrees.inspect(path: root).isClean)
        XCTAssertEqual(try git("status", "--porcelain"), before)
        XCTAssertEqual(try read("hidden"), "private change")
    }

    func testConcurrentClonesAndGitFallbackInSameDirectory() throws {
        let count = 520
        for index in 0..<count { try write("base \(index)", to: "many/\(index)") }
        try git("add", "--all")
        try git("commit", "-qm", "Many files")
        try write("dirty", to: "many/0")
        try git("update-index", "--assume-unchanged", "many/1")
        try write("hidden", to: "many/1")
        let ws = try worktrees.create(id: "large", title: "Parallel copies")
        XCTAssertTrue(try worktrees.inspect(path: ws.path).isClean)
        for index in [0, 1, 256, 519] {
            XCTAssertEqual(try read("many/\(index)", at: ws.path), "base \(index)")
        }
        if ws.clonedFiles > 0 { XCTAssertEqual(ws.clonedFiles, count - 2) }
        try worktrees.remove(path: ws.path)
    }

    func testDiffSurvivesCommitAndCleanRemovalPreservesBranch() throws {
        try prepare()
        let ws = try worktrees.create(id: "review", title: "Review")
        try write("after", to: "staged", at: ws.path)
        try git("add", "--", "staged", at: ws.path)
        XCTAssertThrowsError(try worktrees.remove(path: ws.path))
        let dirty = try worktrees.inspect(path: ws.path)
        XCTAssertFalse(dirty.isClean)
        XCTAssertTrue(dirty.summary.contains("staged"))
        XCTAssertTrue(dirty.diff.contains("+after"))
        try git("commit", "-qm", "Change", at: ws.path)
        let committed = try worktrees.inspect(path: ws.path)
        XCTAssertTrue(committed.isClean)
        XCTAssertTrue(committed.diff.contains("+after"))
        try worktrees.remove(path: ws.path)
        XCTAssertFalse(fs.fileExists(atPath: ws.path.path))
        XCTAssertEqual(try git("show", "\(ws.branch):staged"), "after")
        XCTAssertEqual(try read("staged"), "original")
    }

    func testRemovalChecksIgnoredUntrackedHiddenAndSwitchedBranch() throws {
        try prepare()
        let ws = try worktrees.create(id: "guarded", title: "Keep contents")
        for name in ["ignore.txt", "untracked", "empty-dir/file"] {
            try write("keep", to: name, at: ws.path)
            XCTAssertThrowsError(try worktrees.remove(path: ws.path))
            XCTAssertEqual(try read(name, at: ws.path), "keep")
            try fs.removeItem(at: ws.path.appendingPathComponent(name))
        }
        try git("update-index", "--assume-unchanged", "hidden", at: ws.path)
        try write("changed", to: "hidden", at: ws.path)
        XCTAssertThrowsError(try worktrees.remove(path: ws.path))
        XCTAssertEqual(try read("hidden", at: ws.path), "changed")
        try write("original", to: "hidden", at: ws.path)
        try git("update-index", "--no-assume-unchanged", "hidden", at: ws.path)
        try git("switch", "-qc", "other", at: ws.path)
        XCTAssertThrowsError(try worktrees.remove(path: ws.path))
        XCTAssertThrowsError(try worktrees.create(id: "guarded", title: "Reuse"))
        XCTAssertEqual(try git("branch", "--show-current", at: ws.path), "other")
    }

    func testRejectsTraversalSymlinkAndForeignDirectories() throws {
        try prepare()
        for id in ["", ".", "..", "../../escape", "../source with spaces", "folder/file", ".git", "a b", String(repeating: "a", count: 500)] {
            XCTAssertThrowsError(try worktrees.create(id: id, title: "Invalid id \(id)"))
        }
        XCTAssertThrowsError(try GitWorktrees(root: root, storage: root).create(id: "misplaced", title: "Bad storage"))
        try fs.createDirectory(at: storage, withIntermediateDirectories: true)
        let dir = storage.appendingPathComponent("foreign")
        try fs.createDirectory(at: dir, withIntermediateDirectories: true)
        try write("keep", to: "asset", at: dir)
        XCTAssertThrowsError(try worktrees.remove(path: dir))
        XCTAssertThrowsError(try worktrees.create(id: "foreign", title: "Reuse foreign"))
        XCTAssertEqual(try read("asset", at: dir), "keep")
        let alias = storage.appendingPathComponent("symlink")
        try fs.createSymbolicLink(at: alias, withDestinationURL: dir)
        XCTAssertThrowsError(try worktrees.create(id: "symlink", title: "Alias"))
        XCTAssertThrowsError(try worktrees.remove(path: alias))
        XCTAssertThrowsError(try GitWorktrees(root: root, storage: alias).create(id: "aliased", title: "Aliased"))
        XCTAssertFalse(fs.fileExists(atPath: dir.appendingPathComponent("aliased").path))
        XCTAssertThrowsError(try worktrees.remove(path: root))
        XCTAssertThrowsError(try worktrees.inspect(path: temporary))
        let foreign = storage.appendingPathComponent("external")
        try git("worktree", "add", "--quiet", "--detach", foreign.path, "HEAD")
        XCTAssertThrowsError(try worktrees.remove(path: foreign))
        XCTAssertThrowsError(try worktrees.create(id: "external", title: "External"))
        XCTAssertTrue(try worktrees.inspect(path: foreign).isClean)
    }

    func testHooksFiltersAndExternalDiffAreNotExecuted() throws {
        try prepare()
        try write("staged filter=unsafe diff=unsafe\n", to: ".gitattributes")
        try git("add", ".gitattributes")
        try git("commit", "-qm", "Attributes")
        let sentinel = temporary.appendingPathComponent("command-was-run")
        let hook = "#!/bin/sh\ntouch '\(sentinel.path)'\n"
        for name in ["post-checkout", "reference-transaction", "post-index-change"] {
            try write(hook, to: ".git/hooks/\(name)", executable: true)
        }
        for key in ["filter.unsafe.clean", "filter.unsafe.smudge", "filter.unsafe.process",
                    "diff.unsafe.command", "diff.unsafe.textconv", "diff.external", "core.fsmonitor"] {
            try git("config", key, "touch '\(sentinel.path)'")
        }
        try git("config", "filter.unsafe.required", "true")
        try write("changed", to: "staged")
        let ws = try worktrees.create(id: "safe", title: "Permissions")
        XCTAssertEqual(try read("staged", at: ws.path), "original")
        XCTAssertTrue(try worktrees.inspect(path: ws.path).isClean)
        XCTAssertTrue(try worktrees.inspect(path: root).diff.contains("+changed"))
        try worktrees.remove(path: ws.path)
        XCTAssertFalse(fs.fileExists(atPath: sentinel.path))
    }

    func testOutputBoundedForLargeDiff() throws {
        try prepare()
        try write(String(repeating: "long line\n", count: 120_000), to: "staged")
        let diff = try worktrees.inspect(path: root).diff
        XCTAssertTrue(diff.contains("Output truncated"))
        XCTAssertLessThan(diff.utf8.count, 520 * 1024)
    }

    func testUntrackedReviewIsOptInAndProducesApplicablePatches() throws {
        try prepare()
        try write("staged edit\n", to: "staged")
        try git("add", "staged")
        let before = try git("write-tree")
        let files = ["file with spaces.swift": "let value = 5\n\n// end",
                     "nested/日本語.txt": "first\r\nsecond\r\n",
                     "nested/a\"b\\c\nd.txt": "a\nb\n",
                     "empty": "",
                     "executable": "#!/bin/sh\nexit 0\n"]
        for (name, contents) in files { try write(contents, to: name, executable: name == "executable") }
        let normal = try worktrees.inspect(path: root)
        XCTAssertTrue(normal.summary.contains("file with spaces.swift"))
        XCTAssertTrue(normal.diff.contains("+staged edit"))
        XCTAssertFalse(normal.diff.contains("let value = 5"))
        let review = try worktrees.inspect(path: root, includeUntrackedContents: true)
        XCTAssertEqual(review.summary, normal.summary)
        XCTAssertTrue(review.diff.hasPrefix(normal.diff))
        XCTAssertTrue(review.diff.contains("+let value = 5\n+\n+// end\n\\ No newline at end of file"))
        XCTAssertEqual(try git("write-tree"), before)
        XCTAssertEqual(try worktrees.inspect(path: root).diff, normal.diff)
        // Check path quoting, newlines, empty files and mode bits against Git.
        let target = try worktrees.create(id: "apply", title: "Apply patch")
        try write(review.diff, to: "review.patch", at: temporary)
        try git("apply", temporary.appendingPathComponent("review.patch").path, at: target.path)
        for (name, contents) in files { XCTAssertEqual(try read(name, at: target.path), contents) }
        XCTAssertEqual(try read("staged", at: target.path), "staged edit\n")
        XCTAssertTrue(fs.isExecutableFile(atPath: target.path.appendingPathComponent("executable").path))
    }

    func testUntrackedReviewSkipsLinksSpecialFilesIgnoredAndNonText() throws {
        try prepare()
        let ws = try worktrees.create(id: "review", title: "Review")
        let outside = temporary.appendingPathComponent("elsewhere")
        try write("private content", to: "secret", at: outside)
        let secret = outside.appendingPathComponent("secret")
        try fs.createSymbolicLink(at: ws.path.appendingPathComponent("through-link"), withDestinationURL: secret)
        try fs.createSymbolicLink(at: ws.path.appendingPathComponent("through-dir"), withDestinationURL: outside)
        try fs.linkItem(at: secret, to: ws.path.appendingPathComponent("hardlink"))
        XCTAssertEqual(mkfifo(ws.path.appendingPathComponent("pipe").path, 0o600), 0)
        try write("ignored content", to: "ignore.txt", at: ws.path)
        try write("binary\u{0000}content", to: "binary", at: ws.path)
        try Data([0xff, 0xfe, 0xaa]).write(to: ws.path.appendingPathComponent("invalid"))
        try write(String(repeating: "x", count: 65_537), to: "oversize", at: ws.path)
        try write(String(repeating: "x\n", count: 4097), to: "too-many-lines", at: ws.path)
        try write("Review this\n", to: "docs/README.md", at: ws.path)
        XCTAssertEqual(try worktrees.inspect(path: ws.path).diff, "")
        let view = try worktrees.inspect(path: ws.path, includeUntrackedContents: true)
        XCTAssertFalse(view.isClean)
        XCTAssertTrue(view.summary.contains("through-link"))
        XCTAssertTrue(view.summary.contains("hardlink"))
        XCTAssertEqual(view.diff, """
        diff --git a/docs/README.md b/docs/README.md
        new file mode 100644
        --- /dev/null
        +++ b/docs/README.md
        @@ -0,0 +1 @@
        +Review this

        """)
    }

    func testUntrackedReviewLimitsAndForeignWorktrees() throws {
        try prepare()
        let foreign = temporary.appendingPathComponent("external")
        try git("worktree", "add", "--quiet", "--detach", foreign.path, "HEAD")
        try write("other workspace", to: "notes", at: foreign)
        let namesOnly = try worktrees.inspect(path: foreign, includeUntrackedContents: true)
        XCTAssertTrue(namesOnly.summary.contains("notes"))
        XCTAssertTrue(namesOnly.diff.isEmpty)
        XCTAssertThrowsError(try worktrees.inspect(path: temporary, includeUntrackedContents: true))
        for index in 0..<12 { try write(String(repeating: "X", count: 60_000), to: "f-\(index)") }
        let limited = try worktrees.inspect(path: root, includeUntrackedContents: true)
        XCTAssertTrue(limited.diff.contains("diff --git a/f-0"))
        XCTAssertLessThanOrEqual(limited.diff.utf8.count, 512 * 1024)
        XCTAssertFalse(limited.diff.contains("diff --git a/f-9"))
        XCTAssertTrue(limited.summary.contains("f-9"))
        let alias = temporary.appendingPathComponent("alias")
        try fs.createSymbolicLink(at: alias, withDestinationURL: root)
        XCTAssertTrue(try worktrees.inspect(path: alias, includeUntrackedContents: true).diff.isEmpty)
    }

    func testBranchConditionalFilterIsAlsoBlocked() throws {
        try prepare()
        try write("staged filter=branchonly\n", to: ".gitattributes")
        try git("add", ".gitattributes")
        try git("commit", "-qm", "Local filter")
        let sentinel = temporary.appendingPathComponent("filter-was-run")
        let file = root.appendingPathComponent(".git/branch.inc")
        try write("""
        [filter "branchonly"]
            clean = "touch '\(sentinel.path)' && cat"
            smudge = "touch '\(sentinel.path)' && cat"
            required = true
        """, to: ".git/branch.inc")
        try git("config", "includeIf.onbranch:conductor/**.path", file.path)
        try write("changed", to: "staged")
        let ws = try worktrees.create(id: "conditional", title: "Filter")
        XCTAssertEqual(try git("config", "--get", "filter.branchonly.required", at: ws.path), "true")
        XCTAssertEqual(try read("staged", at: ws.path), "original")
        try write("review", to: "staged", at: ws.path)
        XCTAssertTrue(try worktrees.inspect(path: ws.path).diff.contains("+review"))
        try write("original", to: "staged", at: ws.path)
        try worktrees.remove(path: ws.path)
        XCTAssertFalse(fs.fileExists(atPath: sentinel.path))
    }

    func testReadOnlyOriginalAndSymlinksUseGitFallback() throws {
        let name = "Résumé document"
        try write("local", to: name)
        try fs.createSymbolicLink(atPath: root.appendingPathComponent("link").path, withDestinationPath: name)
        try git("add", "--all")
        try git("commit", "-qm", "Read-only source")
        let original = root.appendingPathComponent(name).path
        try fs.setAttributes([.posixPermissions: 0o444], ofItemAtPath: original)
        let ws = try worktrees.create(id: "readonly", title: "Editable copy")
        XCTAssertEqual(ws.clonedFiles, 0)
        XCTAssertEqual(try read("link", at: ws.path), "local")
        XCTAssertEqual(try fs.destinationOfSymbolicLink(atPath: ws.path.appendingPathComponent("link").path), name)
        XCTAssertTrue(fs.isWritableFile(atPath: ws.path.appendingPathComponent(name).path))
        XCTAssertEqual(try fs.attributesOfItem(atPath: original)[.posixPermissions] as? Int, 0o444)
        try worktrees.remove(path: ws.path)
    }

    func testConcurrentRequestsUseOneWorktree() async throws {
        try prepare()
        let trees = worktrees
        let created = await withTaskGroup(of: GitWorkspace?.self) { group in
            for i in 0..<4 {
                group.addTask { try? trees.create(id: "same", title: "Caller \(i)") }
            }
            var results: [GitWorkspace] = []
            for await workspace in group {
                if let workspace { results.append(workspace) }
            }
            return results
        }
        let existing = try XCTUnwrap(created.first)
        XCTAssertEqual(Set(created), [existing])
        XCTAssertEqual(try worktrees.create(id: "same", title: "Retry"), existing)
        XCTAssertEqual(try git("worktree", "list", "--porcelain").split(separator: "\n").filter { $0.hasPrefix("worktree ") }.count, 2)
        XCTAssertTrue(try worktrees.inspect(path: existing.path).isClean)
    }

    func testMissingSubdirectoryBelowSymlinkIsNotCreated() throws {
        try prepare()
        let alias = temporary.appendingPathComponent("alias")
        try fs.createSymbolicLink(at: alias, withDestinationURL: root)
        let redirected = GitWorktrees(root: root, storage: alias.appendingPathComponent("unknown/nested"))
        XCTAssertThrowsError(try redirected.create(id: "a", title: "Escape"))
        XCTAssertFalse(fs.fileExists(atPath: root.appendingPathComponent("unknown").path))
        let metadata = GitWorktrees(root: root, storage: root.appendingPathComponent(".git/branches/w"))
        XCTAssertThrowsError(try metadata.create(id: "b", title: "Managed"))
        XCTAssertFalse(fs.fileExists(atPath: root.appendingPathComponent(".git/branches/w").path))
    }

    func testNestedStorageAndParentDirectoryReplacedByLink() throws {
        try prepare()
        let external = temporary.appendingPathComponent("external")
        try write("not from Git", to: "file name", at: external)
        let sourcePath = root.appendingPathComponent("nested")
        try fs.removeItem(at: sourcePath)
        try fs.createSymbolicLink(at: sourcePath, withDestinationURL: external)
        let trees = GitWorktrees(root: root, storage: storage.appendingPathComponent("nested/worktrees"))
        let ws = try trees.create(id: "parent", title: "Directory changed")
        XCTAssertEqual(try read("nested/file name", at: ws.path), "clean")
        XCTAssertEqual(try read("file name", at: external), "not from Git")
        XCTAssertTrue(try trees.inspect(path: ws.path).isClean)
        try trees.remove(path: ws.path)
    }
}

import Foundation
import XCTest
@testable import ConductorCore

final class ProjectSetupTests: XCTestCase {
    private let fm = FileManager.default
    private var temporary: URL!
    private var project: ProjectLocation!

    override func setUpWithError() throws {
        temporary = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let folder = temporary.appendingPathComponent("Regular folder", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        project = ProjectLocation(root: folder, storage: temporary.appendingPathComponent("state"))
    }

    override func tearDownWithError() throws { try fm.removeItem(at: temporary) }

    @discardableResult
    private func git(_ arguments: String...) throws -> String {
        try GitCommand(root: project.root).run(arguments).text
    }

    private func write(_ contents: String, _ name: String) throws {
        try Data(contents.utf8).write(to: project.root.appendingPathComponent(name))
    }

    func testReviewLeavesFolderAloneAndInitialCommitIncludesOnlyChosenFiles() async throws {
        try write("*.secret\n", ".gitignore")
        try write("do not import", "local.secret")
        try write("private", "notes.md")
        try write("code", "-code file.swift")
        let initial = try fm.contentsOfDirectory(atPath: project.root.path).sorted()
        let plan = try XCTUnwrap(project.requiredSetup())
        XCTAssertTrue(plan.createsRepository)
        let candidates = try plan.candidateFiles()
        XCTAssertTrue(candidates.contains("-code file.swift"))
        XCTAssertFalse(candidates.contains("local.secret"))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: project.root.path).sorted(), initial)
        XCTAssertFalse(fm.fileExists(atPath: project.storage.path))

        try plan.initialize(including: ["-code file.swift"])
        XCTAssertNil(try project.requiredSetup())
        XCTAssertEqual(try project.branch(), "main")
        XCTAssertEqual(try git("ls-tree", "-r", "--name-only", "HEAD"), "-code file.swift")
        XCTAssertEqual(try git("diff", "--name-only", "--cached"), "")
        XCTAssertEqual(try String(contentsOf: project.root.appendingPathComponent("notes.md"), encoding: .utf8), "private")
        let engine = try await ProjectEngine.open(project)
        try await engine.saveTickets([Ticket(id: "test", title: "Verify the project")])
        await engine.shutdown()
        let trees = GitWorktrees(root: project.root, storage: project.worktrees)
        let worker = try trees.create(id: "test", title: "Worker")
        XCTAssertTrue(fm.fileExists(atPath: worker.path.appendingPathComponent("-code file.swift").path))
        XCTAssertFalse(fm.fileExists(atPath: worker.path.appendingPathComponent("notes.md").path))
    }

    func testDefaultSetupCreatesAnEmptyFirstCommitAndDoesNotRepeat() throws {
        try write("keep me", "untracked")
        let setup = try XCTUnwrap(project.requiredSetup())
        try setup.initialize()
        XCTAssertEqual(try git("ls-tree", "-r", "HEAD"), "")
        XCTAssertEqual(try git("status", "--porcelain"), "?? untracked")
        XCTAssertThrowsError(try setup.initialize())
        XCTAssertEqual(try git("rev-list", "--count", "HEAD"), "1")
    }

    func testUnbornBranchKeepsIndexAndWorkingCopySeparate() throws {
        try git("init", "--quiet", "--initial-branch=development")
        try git("config", "user.name", "Fixture")
        try git("config", "user.email", "fixture@example.invalid")
        try write("staged", "file")
        try git("add", "file")
        try write("edited after staging", "file")
        let setup = try XCTUnwrap(project.requiredSetup())
        XCTAssertFalse(setup.createsRepository)
        XCTAssertEqual(setup.branch, "development")
        XCTAssertThrowsError(try setup.initialize(including: ["file"]))
        try setup.initialize()
        XCTAssertEqual(try project.branch(), "development")
        XCTAssertEqual(try git("ls-tree", "-r", "HEAD"), "")
        XCTAssertEqual(try git("show", ":file"), "staged")
        XCTAssertEqual(try String(contentsOf: project.root.appendingPathComponent("file"), encoding: .utf8), "edited after staging")
        XCTAssertNil(try project.requiredSetup())
    }

    func testRefusesNestedAndInvalidRepositoriesAndStaleApproval() throws {
        let setup = try XCTUnwrap(project.requiredSetup())
        try git("init", "--quiet", "--initial-branch=main")
        XCTAssertThrowsError(try setup.initialize())
        let inner = project.root.appendingPathComponent("inner", isDirectory: true)
        try fm.createDirectory(at: inner, withIntermediateDirectories: false)
        XCTAssertThrowsError(try ProjectLocation(root: inner).requiredSetup())
        XCTAssertFalse(fm.fileExists(atPath: inner.appendingPathComponent(".git").path))
        let broken = temporary.appendingPathComponent("broken", isDirectory: true)
        try fm.createDirectory(at: broken.appendingPathComponent(".git"), withIntermediateDirectories: true)
        XCTAssertThrowsError(try ProjectLocation(root: broken).requiredSetup())
        let bare = temporary.appendingPathComponent("bare", isDirectory: true)
        try git("init", "--bare", "--quiet", bare.path)
        XCTAssertThrowsError(try ProjectLocation(root: bare).requiredSetup())
    }

    func testFailedImportDoesNotLeaveGitOrSetupFiles() throws {
        try write("private", "secret")
        try write("secret\n", ".gitignore")
        let setup = try XCTUnwrap(project.requiredSetup())
        XCTAssertThrowsError(try setup.initialize(including: ["secret"]))
        XCTAssertThrowsError(try setup.initialize(including: ["../outside"]))
        XCTAssertThrowsError(try setup.initialize(including: ["missing-file.txt"]))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: project.root.path).sorted(), [".gitignore", "secret"])
    }

    func testFirstCommitCannotBeRedirectedToAnUnrelatedFolder() throws {
        let other = temporary.appendingPathComponent("other")
        try git("init", "--quiet", other.path)
        try write("gitdir: \(other.appendingPathComponent(".git").path)\n", ".git")
        XCTAssertThrowsError(try project.requiredSetup())
        let original = ProjectLocation(root: other)
        XCTAssertFalse(try XCTUnwrap(original.requiredSetup()).createsRepository)
    }
}

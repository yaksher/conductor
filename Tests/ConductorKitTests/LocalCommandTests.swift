import XCTest
@testable import ConductorCore
@testable import ConductorKit

@MainActor
final class LocalCommandTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
    private let source = "  first 'quoted'\nsecond $value\n"

    private func project(_ snapshot: ProjectSnapshot) -> ProjectWindow {
        let client = ProjectClient(location: ProjectLocation(root: root), initialSnapshot: snapshot,
                                   events: AsyncStream { $0.finish() }, dispatch: { _ in .ok })
        return ProjectWindow(client: client)
    }

    func testLocalReviewCapturesExactSourceAndWorktreeWithoutLaunching() throws {
        var snapshot = ProjectSnapshot(connection: .ready)
        let tree = root.deletingLastPathComponent()
        snapshot.state.agents[Agent.mainID]?.workspaceID = "checkout"
        XCTAssertNil(project(snapshot).onRunShell)
        snapshot.state.workspaces = [Workspace(id: "checkout", name: "Review",
            git: GitWorkspace(path: tree, branch: "test", base: "", clonedFiles: 0))]
        let window = project(snapshot)
        try XCTUnwrap(window.onRunShell)(source)
        guard case .localCommand(let command) = window.sheet else { return XCTFail("Missing review") }
        XCTAssertEqual(command.source, source)
        XCTAssertEqual(command.directory.path, tree.path)
        let process = command.process()
        XCTAssertFalse(process.isRunning)
        XCTAssertEqual(process.arguments, ["-f", "-c", source])
        XCTAssertEqual(process.currentDirectoryURL?.path, tree.path)
        window.sheet = nil
        try XCTUnwrap(window.onRunProjectShell)(source)
        guard case .localCommand(let human) = window.sheet else { return XCTFail("Missing project review") }
        XCTAssertEqual(human.directory.path, root.path)
    }

    func testUnavailableContextsAndHiddenControlCharacters() throws {
        XCTAssertNil(project(.init()).onRunShell)
        var remote = ProjectSnapshot(connection: .ready)
        remote.multiplayer.mode = .joined
        XCTAssertNil(project(remote).onRunProjectShell)
        remote.multiplayer.mode = .joining
        XCTAssertNil(project(remote).onRunShell)
        let local = project(.init(connection: .ready))
        for input in ["", " \t\n", "before\0after", "before\u{202E}after", "before\rafter"] {
            try XCTUnwrap(local.onRunShell)(input)
            XCTAssertNil(local.sheet)
        }
    }

    func testChangedDirectoryAndCancelledReviewCannotLaunch() async {
        let command = LocalCommand(source: source, directory: root, agentID: nil)
        let unexpected: LocalCommandReview.Launch = { _, _ in XCTFail("Unexpected launch"); return 0 }
        let review = LocalCommandReview(command)
        review.confirm(currentDirectory: root.deletingLastPathComponent(), launch: unexpected)
        guard case .finished = review.phase else { return XCTFail("Stale directory allowed") }
        let cancelled = LocalCommandReview(command)
        cancelled.cancel()
        cancelled.confirm(currentDirectory: root, launch: unexpected)
        await Task.yield()
        XCTAssertEqual(cancelled.phase, .finished("Cancelled"))
    }

    func testConfirmationIsSingleUseAndStopCancelsTheRunningTask() async throws {
        let command = LocalCommand(source: source, directory: root, agentID: nil)
        let review = LocalCommandReview(command)
        XCTAssertEqual(review.phase, .reviewing)
        review.confirm(currentDirectory: root) { request, progress in
            XCTAssertEqual(request.source, command.source)
            var output = LocalCommand.Output()
            output.append(Data("ok".utf8))
            output.append(Data(repeating: 65, count: LocalCommand.Output.limit))
            await progress(output)
            try await Task.sleep(for: .seconds(15))
            return 0
        }
        review.confirm(currentDirectory: root) { _, _ in XCTFail("Duplicate launch"); return 0 }
        for _ in 0..<100 where review.output.bytes.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(review.output.bytes.count, LocalCommand.Output.limit)
        XCTAssertTrue(review.output.truncated)
        XCTAssertEqual(review.output.bytes.prefix(2), Data("ok".utf8))
        review.cancel()
        for _ in 0..<100 where review.phase == .stopping { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(review.phase, .finished("Cancelled"))
    }
}

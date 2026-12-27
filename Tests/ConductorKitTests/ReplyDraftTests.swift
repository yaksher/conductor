@testable import ConductorCore
import XCTest
@testable import ConductorKit

@MainActor
final class ReplyDraftTests: XCTestCase {
    private func makeProject() async throws -> (ProjectWindow, ProjectEngine) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let location = ProjectLocation(root: folder, storage: folder.appendingPathComponent("state"))
        try location.requiredSetup()?.initialize()
        let engine = try await ProjectEngine.open(location)
        addTeardownBlock {
            await engine.shutdown()
            try FileManager.default.removeItem(at: folder)
        }
        return (ProjectWindow(engine: engine, initial: await engine.snapshot()), engine)
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition() {
            guard ContinuousClock.now < deadline else { throw ConductorError("Timed out waiting for UI state") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testInternalMainMessageCannotStartReplyOrJumpAcrossAudienceSwitch() async throws {
        let (project, engine) = try await makeProject()
        var hidden = TranscriptItem(agentID: "main", kind: .assistant, text: "Private coordination")
        hidden.audience = .coordination
        await engine.record(hidden)
        let quote = ReplyReference(hidden, in: .main)
        for mode in [StreamMode.fullStream, .forYou] {
            project.setStreamMode(mode)
            XCTAssertFalse(project.canReply(to: hidden))
            project.reply(to: hidden)
            XCTAssertNil(project.draft.reply)
            project.showOriginal(quote)
            XCTAssertNil(project.conversation.historyTarget)
        }
        var visible = hidden
        visible.audience = .user
        var response = TranscriptItem(agentID: "main", kind: .user, text: "Question")
        response.reply = ReplyReference(visible, in: .main)
        let viewport = Conversation(forUserOnly: true)
        viewport.receive([visible, response], for: "main")
        XCTAssertNotNil(viewport.rows.last?.reply)
        viewport.receive([hidden], for: "main")
        XCTAssertNil(viewport.rows.last?.reply)
        XCTAssertEqual(viewport.rows.map(\.id), [response.id])
        project.showOriginal(ReplyReference(visible, in: .main))
        try await waitFor { project.error != nil }
        XCTAssertNil(project.conversation.historyTarget)
    }

    func testCancelAndFailedSubmitPreserveDraftInOriginalThread() async throws {
        let (project, engine) = try await makeProject()
        let other = try await engine.delegate(.init(name: "Lead", prompt: "", role: .coordinator))
        let stale = TranscriptItem(agentID: "main", kind: .assistant, text: "Unavailable")
        let draft = project.draft
        let focus = draft.focusRequest
        project.reply(to: stale)
        XCTAssertGreaterThan(draft.focusRequest, focus)
        XCTAssertFalse(draft.canSend)
        XCTAssertEqual(project.unsentDraftCount, 1)
        draft.text = "My response"
        draft.files = [URL(fileURLWithPath: "/sample.txt")]
        draft.setReply(nil)
        XCTAssertNil(draft.reply)
        XCTAssertEqual(draft.text, "My response")
        project.reply(to: stale)
        project.show(other.id)
        XCTAssertNil(project.draft.reply)
        project.reply(to: stale)
        XCTAssertNil(project.draft.reply)
        project.show("main")
        XCTAssertTrue(project.draft === draft)
        XCTAssertEqual(draft.reply?.itemID, stale.id)
        project.submit()
        XCTAssertTrue(project.hasPendingSends)
        project.show(other.id)
        try await waitFor { project.error != nil }
        XCTAssertFalse(project.hasPendingSends)
        XCTAssertNil(project.draft.reply)
        XCTAssertEqual(draft.reply?.itemID, stale.id)
        XCTAssertEqual(draft.text, "My response")
        XCTAssertEqual(draft.files.map(\.path), ["/sample.txt"])
    }

    func testJumpToPagedOutSourceAndSubmitFromHistory() async throws {
        let (project, engine) = try await makeProject()
        try await engine.submit("Older message")
        let firstPage = try await engine.history("main")
        let original = try XCTUnwrap(firstPage.first)
        for index in 0..<65 { try await engine.submit("Later \(index)") }
        try await engine.submit("Follow up", replyingTo: original.id)
        project.show("main")
        try await waitFor { project.conversation.rows.last?.text == "Follow up" }
        XCTAssertFalse(project.conversation.rows.contains { $0.id == original.id })
        let reply = try XCTUnwrap(project.conversation.rows.last?.reply)
        project.showOriginal(reply)
        try await waitFor { project.conversation.rows.first?.id == original.id }
        XCTAssertTrue(project.conversation.hasLater)
        XCTAssertEqual(project.conversation.rows.last?.text, "Later 59")
        XCTAssertEqual(project.conversation.historyTarget, original.id)
        project.reply(to: original)
        project.draft.text = "From history"
        project.submit(steer: false)
        XCTAssertNil(project.draft.reply)
        XCTAssertFalse(project.draft.canSend)
        XCTAssertNil(project.conversation.historyTarget)
        try await waitFor { !project.conversation.rows.isEmpty }
        let queued = await engine.snapshot().state.conductor.queue.last
        XCTAssertEqual(queued?.text, "From history")
        XCTAssertEqual(queued?.reply, reply)
    }
}

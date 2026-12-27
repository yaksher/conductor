import Foundation
import XCTest
@testable import ConductorCore

private extension MobileControlSession {
    func request(_ action: String, _ fields: [String: String] = [:]) async throws -> MobileResponse {
        var body = fields
        body["action"] = action
        body["id"] = UUID().uuidString
        let response = await handle(try JSONEncoder().encode(body))
        return try JSONDecoder().decode(MobileResponse.self, from: response)
    }

    func replyFields(_ target: String, in id: String = "main") async throws -> [String: String] {
        let snapshot = try await request("snapshot").snapshot
        let thread = try XCTUnwrap(snapshot?.threads.first { $0.id == id })
        return ["agentID": id, "revision": thread.revision, "text": "Follow up", "replyingTo": target]
    }
}

final class MobileReplyTests: XCTestCase {
    private func setupProject() async throws -> (ProjectEngine, TestProvider, MobileControlSession) {
        let fixture = try ProjectFixture()
        let provider = TestProvider()
        let engine = try ProjectEngine(location: fixture.location, provider: { provider })
        addTeardownBlock {
            await engine.shutdown()
            withExtendedLifetime(fixture) {}
        }
        await engine.connect()
        return (engine, provider, MobileControlSession(engine: engine))
    }

    func testSendSteerAndQueuedReplyUseOnlyLocalTargetAndJumpAcrossPages() async throws {
        let (engine, provider, session) = try await setupProject()
        var original = TranscriptItem(id: "local-source", agentID: "main", kind: .assistant, text: "Original")
        original.files = [URL(fileURLWithPath: "/private/secret.png")]
        await engine.record(original)
        let history = try await session.request("history", ["agentID": "main"])
        let row = try XCTUnwrap(history.history?.first)
        XCTAssertEqual(row.itemID, original.id)
        XCTAssertNotEqual(row.id, row.itemID)
        for n in 0..<30 {
            await engine.record(TranscriptItem(agentID: "main", kind: .assistant, text: String(n)))
        }
        let send = try await session.request("send", session.replyFields(original.id))
        XCTAssertTrue(send.ok)
        try await eventually { await engine.snapshot().state.conductor.run?.turnID != nil }
        let first = await provider.turns.first?.message
        XCTAssertEqual(first?.text, "Follow up")
        XCTAssertEqual(first?.reply?.itemID, original.id)
        XCTAssertTrue(first?.files.isEmpty == true)
        let latest = try await session.request("history", ["agentID": "main"])
        let reference = try XCTUnwrap(latest.history?.last?.reply)
        XCTAssertEqual(reference.itemID, original.id)
        XCTAssertEqual(reference.excerpt, original.text)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(latest), as: UTF8.self).contains("secret.png"))
        let jump = try await session.request("history", ["agentID": "main", "before": reference.before])
        XCTAssertEqual(jump.history?.last?.itemID, original.id)
        let steer = try await session.request("steer", session.replyFields(original.id))
        XCTAssertTrue(steer.ok)
        try await eventually { await provider.steers.first?.message.reply?.itemID == original.id }
        let queued = try await session.request("send", session.replyFields(original.id))
        XCTAssertTrue(queued.ok)
        let next = await engine.snapshot().state.conductor.queue.first
        XCTAssertEqual(next?.reply?.itemID, original.id)
        XCTAssertEqual(next?.shouldSteer, false)
    }

    func testHiddenRepliesAreNeitherExposedNorGrantedAfterSwitchingAudience() async throws {
        let (engine, _, session) = try await setupProject()
        let hidden = TranscriptItem(agentID: "main", kind: .result, text: "Internal result")
        await engine.record(hidden)
        var user = TranscriptItem(agentID: "main", kind: .user, text: "Visible question")
        user.reply = ReplyReference(hidden, in: .main)
        await engine.record(user)
        let full = try await session.request("history", ["agentID": "main", "audience": "fullStream"])
        XCTAssertEqual(full.history?.first?.text, hidden.text)
        XCTAssertNil(full.history?.first?.itemID)
        XCTAssertNil(full.history?.last?.reply)
        let deniedFull = try await session.request("send", session.replyFields(hidden.id))
        XCTAssertFalse(deniedFull.ok)
        let visible = try await session.request("history", ["agentID": "main"])
        XCTAssertEqual(visible.history?.map(\.text), [user.text])
        XCTAssertNil(visible.history?.first?.reply)
        let denied = try await session.request("send", session.replyFields(hidden.id))
        XCTAssertFalse(denied.ok)
    }

    func testExplicitUserAudienceOverridesLegacyKindAndWorkerTargetsStayLocal() async throws {
        let (engine, provider, session) = try await setupProject()
        var direct = TranscriptItem(agentID: "main", kind: .direct, text: "For you")
        direct.audience = .user
        await engine.record(direct)
        var internalAnswer = TranscriptItem(agentID: "main", kind: .assistant, text: "Internal answer")
        internalAnswer.audience = .coordination
        await engine.record(internalAnswer)
        let main = try await session.request("history", ["agentID": "main"])
        XCTAssertEqual(main.history?.compactMap(\.itemID), [direct.id])
        let worker = try await engine.delegate(.init(name: "Inspect", prompt: ""))
        var local = TranscriptItem(id: internalAnswer.id, agentID: worker.id, kind: .assignment, text: "Worker task")
        local.audience = .coordination
        await engine.record(local)
        let page = try await session.request("history", ["agentID": worker.id])
        XCTAssertEqual(page.history?.last?.itemID, local.id)
        let crossThread = try await session.request("send", session.replyFields(local.id))
        XCTAssertFalse(crossThread.ok)
        let sent = try await session.request("send", session.replyFields(local.id, in: worker.id))
        XCTAssertTrue(sent.ok)
        try await eventually { await provider.turns.first?.agent == worker.id }
        let turn = await provider.turns.first
        XCTAssertEqual(turn?.message.reply?.excerpt, local.text)
        let latest = try await session.request("history", ["agentID": worker.id])
        let quote = try XCTUnwrap(latest.history?.last?.reply)
        XCTAssertEqual(quote.excerpt, local.text)
        let jump = try await session.request("history", ["agentID": worker.id, "before": quote.before])
        XCTAssertEqual(jump.history?.last?.text, local.text)
    }

    func testRejectForeignMissingUnseenStaleAndForgedSources() async throws {
        let (engine, provider, session) = try await setupProject()
        let visible = TranscriptItem(agentID: "main", kind: .assistant, text: "Original")
        await engine.record(visible)
        let foreign = TranscriptItem(agentID: "elsewhere", kind: .assistant, text: "Other thread")
        await engine.record(foreign)
        let stream = TranscriptItem(agentID: "main", kind: .assistant, text: "Partial", streaming: true)
        await engine.record(stream)
        let tool = TranscriptItem(agentID: "main", kind: .tool, text: "Secret")
        await engine.record(tool)
        let fields = try await session.replyFields(visible.id)
        let unseen = try await session.request("send", fields)
        XCTAssertFalse(unseen.ok)
        let page = try await session.request("history", ["agentID": "main", "audience": "fullStream"])
        XCTAssertEqual(page.history?.compactMap(\.itemID), [visible.id])
        var forged = fields
        forged["excerpt"] = "Fabricated"
        let invalid = try await session.request("send", forged)
        XCTAssertFalse(invalid.ok)
        var replacement = visible
        replacement.text = "Replaced"
        await engine.record(replacement)
        for target in [visible.id, foreign.id, "missing", stream.id, tool.id, "", "a\0b", String(repeating: "x", count: 257)] {
            let response = try await session.request("send", session.replyFields(target))
            XCTAssertFalse(response.ok)
        }
        let count = await provider.turns.count
        XCTAssertEqual(count, 0)
    }
}

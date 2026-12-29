import XCTest
@testable import ConductorCore

extension DispatcherTests {
    func testDeleteQueuedMessageRemovesSearchAndQuoteAndPreservesSequence() async throws {
        let (engine, _) = try await setup()
        await engine.setProjectPaused(true)
        try await engine.submit("firstneedle")
        let original = try await engine.lastUserMessage(in: Agent.mainID)
        let first = try XCTUnwrap(original)
        try await engine.submit("secondneedle", replyingTo: first.id)
        let latest = try await engine.lastUserMessage(in: Agent.mainID)
        let second = try XCTUnwrap(latest)
        XCTAssertEqual(second.reply?.itemID, first.id)
        try await engine.deleteMessage(first.id, in: Agent.mainID, sequence: first.sequence, queued: true)
        let result = try await engine.search("firstneedle")
        XCTAssertTrue(result.isEmpty)
        let rows = try await engine.history(Agent.mainID)
        XCTAssertEqual(rows.map(\.id), [second.id])
        XCTAssertNil(rows.first?.reply)
        let queue = await engine.snapshot().state.conductor.queue
        XCTAssertEqual(queue.map(\.id), [second.id])
        XCTAssertNil(queue.first?.reply)
        try await engine.deleteMessage(second.id, in: Agent.mainID, sequence: second.sequence, queued: true)
        try await engine.submit("next")
        let next = try await engine.lastUserMessage(in: Agent.mainID)
        XCTAssertGreaterThan(try XCTUnwrap(next).sequence, second.sequence)
        let saved = try ProjectJournal(storage: engine.location.storage, readOnly: true)
        XCTAssertEqual(try saved.history(Agent.mainID).map(\.text), ["next"])
    }

    func testSentDeletionRejectsStaleQueueConfirmationAndLeavesAnswer() async throws {
        let (engine, provider) = try await setup()
        try await engine.submit("question")
        try await eventually { await engine.snapshot().state.conductor.run?.turnID != nil }
        try await provider.complete(Agent.mainID, "answer")
        try await eventually { await engine.snapshot().state.conductor.run == nil }
        let latest = try await engine.lastUserMessage(in: Agent.mainID)
        let row = try XCTUnwrap(latest)
        do {
            try await engine.deleteMessage(row.id, in: Agent.mainID, sequence: row.sequence, queued: true)
            XCTFail("Accepted a stale cancellation")
        } catch {}
        try await engine.deleteMessage(row.id, in: Agent.mainID, sequence: row.sequence, queued: false)
        let history = try await engine.history(Agent.mainID)
        XCTAssertEqual(history.map(\.text), ["answer"])
        let answer = try XCTUnwrap(history.first)
        try await engine.deleteMessage(answer.id, in: Agent.mainID, sequence: answer.sequence, queued: false)
        let empty = try await engine.history(Agent.mainID)
        XCTAssertTrue(empty.isEmpty)
    }
}

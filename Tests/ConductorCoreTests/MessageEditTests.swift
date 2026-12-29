import XCTest
@testable import ConductorCore

extension DispatcherTests {
    func testResumeReleasesOnlyButtonPauses() async throws {
        let (engine, _) = try await setup()
        await engine.setProjectPaused(true)
        let lead = try await engine.delegate(.init(name: "Review", prompt: "", role: .coordinator))
        let worker = try await engine.delegate(.init(name: "Worker", prompt: "Wait"))
        try await engine.control(Agent.mainID, .pause)
        try await engine.control(lead.id, .pause)
        try await engine.control(worker.id, .pause, fromButton: false)
        await engine.setProjectPaused(false)
        let state = await engine.snapshot().state
        XCTAssertFalse(state.conductor.paused)
        XCTAssertEqual(state.agents[lead.id]?.paused, false)
        XCTAssertEqual(state.agents[worker.id]?.paused, true)
    }

    func testQueuedEditUpdatesTranscriptAndDeliveryAndRejectsStaleChanges() async throws {
        let (engine, provider) = try await setup()
        await engine.setProjectPaused(true)
        try await engine.submit("First")
        try await engine.submit("Next")
        let queue = await engine.snapshot().state.conductor.queue
        let message = try XCTUnwrap(queue.first)
        try await engine.editQueued(message.id, in: Agent.mainID, original: "First", text: " Revised ")
        do {
            try await engine.editQueued(message.id, in: Agent.mainID, original: "First", text: "Stale")
            XCTFail("Accepted stale edit")
        } catch {}
        let row = try await engine.replySource(message.id, in: Agent.mainID)
        XCTAssertEqual(row.text, "Revised")
        let updated = await engine.snapshot().state.conductor.queue
        XCTAssertEqual(updated.map { $0.text }, ["Revised", "Next"])
        await engine.setProjectPaused(false)
        try await eventually { await provider.turns.first?.message.text == "Revised" }
    }
}

import XCTest
@testable import ConductorCore

extension DispatcherTests {
    func testStopRecipientPermissionAndRouting() async throws {
        let (engine, provider) = try await setup()
        try await engine.submit("Configure routing")
        let lead = try await engine.delegate(.init(name: "Lead", prompt: "Monitor", role: .coordinator))
        let worker = try await engine.delegate(.init(name: "Worker", prompt: "Work"))
        try await eventually { await provider.turns.count == 3 }
        let updated = try await tool(engine, Agent.mainID, "project_settings", ["workerStopRecipient": .string(lead.path)])
        XCTAssertEqual(updated["workerStopRecipient"].string, lead.id)
        do {
            _ = try await tool(engine, lead.id, "project_settings", ["workerStopRecipient": "main"])
            XCTFail("Only Conductor can change the destination through a tool")
        } catch {}
        try await engine.control(worker.id, .stop)
        try await eventually { await provider.steers.contains { $0.message.from == worker.id } }
        let steers = await provider.steers.filter { $0.message.from == worker.id }
        let leadTurn = await provider.turns.first { $0.agent == lead.id }
        XCTAssertEqual(steers.map(\.turn), [try XCTUnwrap(leadTurn).turn])
        XCTAssertTrue(steers[0].message.text.contains("Stopped by request"))
        XCTAssertFalse(steers[0].message.isForUser)
        let stored = try await engine.journal.load()
        XCTAssertEqual(stored.settings.workerStopRecipient, lead.id)
        _ = try await tool(engine, Agent.mainID, "project_settings", ["workerStopRecipient": "main"])
        let current = await engine.snapshot()
        XCTAssertNil(current.state.settings.workerStopRecipient)
    }

    func testPausedStopRecipientFallsBackAndDoesNotDuplicateResult() async throws {
        let (engine, provider) = try await setup()
        let lead = try await engine.delegate(.init(name: "Lead", prompt: "Monitor", role: .coordinator))
        try await eventually { await provider.turns.count == 1 }
        var settings = ProjectSettings()
        settings.workerStopRecipient = lead.id
        try await engine.configure(settings)
        try await engine.control(lead.id, .pause)
        try await eventually { await engine.snapshot().state.agents[lead.id]?.run == nil }
        let worker = try await engine.delegate(.init(name: "Test", prompt: "Work"))
        try await eventually { await provider.turns.count == 2 }
        try await provider.complete(worker.id, "Verified")
        try await eventually { await provider.turns.count == 3 }
        let results = await provider.turns.filter { $0.agent == Agent.mainID }
        XCTAssertEqual(results.count, 1)
        XCTAssertTrue(results[0].message.text.contains("Verified"))
        let state = await engine.snapshot().state
        XCTAssertTrue(state.conductor.queue.isEmpty)
        XCTAssertFalse(state.agents[lead.id]?.queue.contains { $0.from == worker.id } == true)
        let steers = await provider.steers
        XCTAssertTrue(steers.isEmpty)
    }

    func testStopWithoutAssignmentWakesConductor() async throws {
        let (engine, provider) = try await setup()
        let worker = try await engine.delegate(.init(name: "Test", prompt: "Work"))
        try await eventually { await provider.turns.count == 1 }
        try await engine.control(worker.id, .stop)
        try await eventually { await provider.turns.count == 2 }
        try await provider.complete(Agent.mainID)
        try await eventually { await engine.snapshot().state.conductor.run == nil }
        try await engine.submit("Follow up", to: worker.id)
        try await eventually { await provider.turns.count == 3 }
        try await engine.control(worker.id, .pause)
        try await eventually { await provider.turns.count == 4 }
        let last = await provider.turns.last
        XCTAssertEqual(last?.agent, Agent.mainID)
        XCTAssertTrue(last?.message.text.contains("Interrupted") == true)
    }
}

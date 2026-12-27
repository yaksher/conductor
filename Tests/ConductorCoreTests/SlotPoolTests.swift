import Foundation
import XCTest
@testable import ConductorCore

extension DispatcherTests {
    func testFullWorkerPoolLetsHelpersThroughAndBothQueuesAdvanceInOrder() async throws {
        let (engine, provider) = try await setup()
        var settings = ProjectSettings()
        settings.maxWorkers = 1
        settings.maxSubagents = 1
        try await engine.configure(settings)
        let lead = try await engine.delegate(.init(name: "Lead", prompt: "Plan", role: .coordinator))
        let worker = try await engine.delegate(.init(name: "Worker", prompt: "Implement"))
        let a = try await engine.delegate(.init(name: "A", prompt: "Inspect", role: .subagent))
        let b = try await engine.delegate(.init(name: "B", prompt: "Review", role: .subagent))
        let c = try await engine.delegate(.init(name: "C", prompt: "Test", role: .subagent))
        let next = try await engine.delegate(.init(name: "Next", prompt: "Evaluate", role: .coordinator))
        try await engine.submit("Supervise")
        try await eventually { await provider.turns.count == 3 }
        let full = await engine.snapshot()
        XCTAssertEqual(full.state.liveWorkers, 1)
        XCTAssertEqual(full.liveSubagents, 1)
        XCTAssertEqual(full.activeCount, 3)
        XCTAssertNotNil(full.state.conductor.run)
        XCTAssertNotNil(full.state.agents[lead.id]?.run)
        XCTAssertNotNil(full.state.agents[a.id]?.run)
        XCTAssertEqual(full.state.queueCount, 4)

        // The worker was queued before B. A full worker pool cannot block B.
        try await provider.complete(a.id)
        try await eventually { await provider.turns.last?.agent == b.id }
        let afterHelper = await engine.snapshot().state
        XCTAssertNil(afterHelper.agents[worker.id]?.run)
        XCTAssertNil(afterHelper.agents[c.id]?.run)
        try await provider.complete(lead.id)
        try await eventually { await provider.turns.last?.agent == worker.id }
        let afterLead = await engine.snapshot().state
        XCTAssertNil(afterLead.agents[next.id]?.run)
        XCTAssertNil(afterLead.agents[c.id]?.run)
        // C is now oldest, but is still waiting on B.
        try await provider.complete(worker.id)
        try await eventually { await provider.turns.last?.agent == next.id }
        try await provider.complete(b.id)
        try await eventually { await provider.turns.last?.agent == c.id }
    }

    func testLoweringLimitsKeepsRunningTurnsAndRaisingStartsOnlyThatPool() async throws {
        let (engine, provider) = try await setup()
        var settings = ProjectSettings()
        settings.maxWorkers = 2
        settings.maxSubagents = 2
        try await engine.configure(settings)
        try await engine.control(Agent.mainID, .pause)
        var leads = [Agent](), helpers = [Agent]()
        for i in 1...3 {
            leads.append(try await engine.delegate(.init(name: "Lead \(i)", prompt: "Plan", role: .coordinator)))
            helpers.append(try await engine.delegate(.init(name: "Helper \(i)", prompt: "Check", role: .subagent)))
        }
        try await eventually { await provider.turns.count == 4 }
        settings.maxWorkers = 1
        settings.maxSubagents = 1
        try await engine.configure(settings)
        let reduced = await engine.snapshot()
        XCTAssertEqual(reduced.state.liveWorkers, 2)
        XCTAssertEqual(reduced.liveSubagents, 2)
        try await provider.complete(leads[0].id)
        try await provider.complete(helpers[0].id)
        try await eventually { await engine.snapshot().activeCount == 2 }
        let atLimit = await engine.snapshot().state
        XCTAssertNil(atLimit.agents[leads[2].id]?.run)
        XCTAssertNil(atLimit.agents[helpers[2].id]?.run)
        settings.maxSubagents = 2
        try await engine.configure(settings)
        try await eventually { await provider.turns.last?.agent == helpers[2].id }
        let raised = await engine.snapshot()
        XCTAssertEqual(raised.state.liveWorkers, 1)
        XCTAssertEqual(raised.liveSubagents, 2)
        try await provider.complete(leads[1].id)
        try await eventually { await provider.turns.last?.agent == leads[2].id }
        let interrupted = await provider.interrupted
        XCTAssertTrue(interrupted.isEmpty)
    }

    func testEphemeralReservationUsesOnlySubagentCapacityAndReleasePumpsQueue() async throws {
        let (engine, provider) = try await setup()
        var settings = ProjectSettings()
        settings.maxWorkers = 1
        settings.maxSubagents = 1
        try await engine.configure(settings)
        let token = UUID()
        let reserved = await engine.reserveSubagentSlot(token)
        XCTAssertTrue(reserved)
        let helper = try await engine.delegate(.init(name: "Review", prompt: "Check", role: .subagent))
        let lead = try await engine.delegate(.init(name: "Lead", prompt: "Plan", role: .coordinator))
        try await eventually { await provider.turns.first?.agent == lead.id }
        await engine.releaseSubagentSlot(UUID())
        let snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.liveSubagents, 1)
        XCTAssertEqual(snapshot.activeCount, 2)
        XCTAssertNil(snapshot.state.agents[helper.id]?.run)
        let stored = try ProjectJournal(storage: engine.location.storage, readOnly: true).load()
        XCTAssertEqual(stored.liveSubagents, 0)
        let busy = await engine.reserveSubagentSlot(UUID())
        XCTAssertFalse(busy)
        await engine.releaseSubagentSlot(token)
        await engine.releaseSubagentSlot(token)
        try await eventually { await provider.turns.last?.agent == helper.id }
        let stillBusy = await engine.reserveSubagentSlot(UUID())
        XCTAssertFalse(stillBusy)
        let running = await engine.snapshot()
        XCTAssertEqual(running.liveSubagents, 1)
        XCTAssertEqual(running.state.liveSubagents, 1)
    }

    func testCapacityPromptAndIndependentValidation() async throws {
        let (engine, provider) = try await setup()
        var settings = ProjectSettings()
        settings.maxWorkers = 64
        settings.maxSubagents = 3
        try await engine.configure(settings)
        for invalid in [0, 65] {
            for key in [\ProjectSettings.maxWorkers, \.maxSubagents] {
                var proposal = settings
                proposal[keyPath: key] = invalid
                do {
                    try await engine.configure(proposal)
                    XCTFail("Accepted invalid concurrency limit")
                } catch is ConductorError {}
            }
        }
        try await engine.submit("Plan")
        try await eventually { await provider.turns.count == 1 }
        let prompts = await provider.receivedPrompts
        let prompt = try XCTUnwrap(prompts.values.first)
        XCTAssertTrue(prompt.contains("64 for workers and coordinators combined"))
        XCTAssertTrue(prompt.contains("3 for one-shot subagents"))
        XCTAssertTrue(prompt.contains("conductor has its own slot"))
    }
}

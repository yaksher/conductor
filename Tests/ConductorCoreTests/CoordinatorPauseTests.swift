import Foundation
import XCTest
@testable import ConductorCore

extension DispatcherTests {
    func testIdleCoordinatorWakesForMessagesButRespectsManualAndProjectPauses() async throws {
        let (engine, provider) = try await setup()
        let lead = try await engine.delegate(.init(name: "Review", prompt: "", role: .coordinator))
        XCTAssertEqual(lead.automaticPause, .idle)
        try await engine.submit("Review the plan", to: lead.id)
        try await eventually { await provider.turns.count == 1 }
        try await provider.complete(lead.id, "Reviewed")
        try await eventually { await provider.suspended.count == 1 }
        let resting = await engine.snapshot().state
        let session = try XCTUnwrap(resting.agents[lead.id]?.threadID)
        XCTAssertEqual(resting.agents[lead.id]?.automaticPause, .idle)
        XCTAssertNil(resting.conductor.automaticPause)
        XCTAssertEqual(resting.liveWorkers, 0)
        let saved = try ProjectJournal(storage: engine.location.storage, readOnly: true).load()
        XCTAssertEqual(saved.agents[lead.id]?.automaticPause, .idle)
        try await engine.post("General announcement")
        await engine.tick()
        let afterPost = await provider.turns.count
        XCTAssertEqual(afterPost, 1)

        try await engine.control(lead.id, .pause)
        try await engine.post("Check again", recipient: lead.path)
        let held = await engine.snapshot().state.agents[lead.id]
        XCTAssertNil(held?.automaticPause)
        XCTAssertTrue(held?.paused == true)
        XCTAssertEqual(held?.queue.count, 1)
        await engine.setProjectPaused(true)
        try await engine.control(lead.id, .resume)
        let stillHeld = await engine.snapshot().state.agents[lead.id]
        XCTAssertNil(stillHeld?.run)
        await engine.setProjectPaused(false)
        try await eventually { await provider.turns.count == 2 }
        let turns = await provider.turns
        XCTAssertEqual(turns.last?.thread, session)
        XCTAssertEqual(turns.last?.message.text, "Check again")
        try await provider.complete(lead.id)
        try await eventually { await provider.suspended.count == 2 }
        try await engine.post("One more review", recipient: lead.id)
        try await eventually { await provider.turns.count == 3 }
        let awake = await engine.snapshot().state.agents[lead.id]
        XCTAssertNil(awake?.automaticPause)
        XCTAssertEqual(awake?.threadID, session)
    }

    func testCoordinatorWaitsForChildAndHandlesResultDuringUnsubscribe() async throws {
        let (engine, provider) = try await setup()
        var settings = ProjectSettings()
        settings.maxWorkers = 1
        try await engine.configure(settings)
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        await provider.delaySuspension(until: gate.stream)
        let lead = try await engine.delegate(.init(name: "Lead", prompt: "Oversee", role: .coordinator))
        try await eventually { await provider.turns.count == 1 }
        let worker = try await engine.delegate(.init(name: "Worker", prompt: "Check", parentID: lead.id))
        try await provider.complete(lead.id, "Waiting")
        try await eventually { await provider.suspended.count == 1 }
        try await eventually { await provider.turns.count == 2 }
        let state = await engine.snapshot().state
        XCTAssertEqual(state.agents[lead.id]?.automaticPause, .waiting)
        XCTAssertTrue(state.agents[lead.id]?.waitingForResults == true)
        XCTAssertNil(state.agents[worker.id]?.automaticPause)
        XCTAssertEqual(state.liveWorkers, 1)
        try await provider.complete(worker.id, "Found the cause")
        try await eventually { await engine.snapshot().state.agents[lead.id]?.queue.count == 1 }
        let pending = await engine.snapshot().state
        XCTAssertEqual(pending.liveWorkers, 0)
        try await eventually { await provider.turns.contains { $0.agent == Agent.mainID } }
        let notice = await provider.turns.first { $0.agent == Agent.mainID }
        XCTAssertEqual(notice?.message.from, worker.id)
        XCTAssertTrue(notice?.message.text.contains("Found the cause") == true)
        gate.continuation.finish()
        try await eventually { await provider.turns.count == 4 }
        let turns = await provider.turns.filter { $0.agent != Agent.mainID }
        XCTAssertEqual(turns.map(\.agent), [lead.id, worker.id, lead.id])
        XCTAssertEqual(turns.first?.thread, turns.last?.thread)
        XCTAssertTrue(turns.last?.message.text.contains("Found the cause") == true)
        let resumed = await engine.snapshot().state
        XCTAssertNil(resumed.agents[lead.id]?.automaticPause)
        XCTAssertTrue(resumed.agents[lead.id]?.queue.isEmpty == true)
        let interrupts = await provider.interrupted
        XCTAssertTrue(interrupts.isEmpty)
    }

    func testBlockedCoordinatorWakesWhenReadyAndScheduledWorkResumesTheSameThread() async throws {
        let (engine, provider) = try await setup()
        try await engine.control("main", .pause)
        let saved = try await engine.saveTickets([
            Ticket(id: "build", title: "Build"),
            Ticket(id: "review", title: "Review", dependencies: ["build"])
        ])
        let lead = try await engine.delegate(.init(name: "Lead", prompt: "Review", role: .coordinator, ticketID: "review"))
        XCTAssertEqual(lead.automaticPause, .blocked)
        XCTAssertNil(lead.run)
        var build = try XCTUnwrap(saved.first { $0.id == "build" })
        build.status = .done
        try await engine.saveTickets([build])
        try await eventually { await provider.turns.count == 1 }
        try await provider.complete(lead.id)
        try await eventually { await provider.suspended.count == 1 }
        let date = Date().addingTimeInterval(3600)
        try await engine.schedule(.init(title: "Follow up", prompt: "Check", agentID: lead.id, nextRun: date))
        await engine.tick(now: date)
        try await eventually { await provider.turns.count == 2 }
        let calls = await provider.turns
        XCTAssertEqual(calls.last?.message.origin, .schedule)
        XCTAssertEqual(calls.first?.thread, calls.last?.thread)
        let status = await engine.snapshot().state
        XCTAssertTrue(status.conductor.paused)
    }
}

import Foundation
import XCTest
@testable import ConductorCore

private extension ProjectEngine {
    func shortenCapacityDelay() { capacity.delay = .milliseconds(100) }

    func setCapacityMode(_ mode: MultiplayerMode, remoteActive: Int = 0) {
        multiplayer.status.mode = mode
        multiplayer.status.peers = [.init(id: "peer", name: "Peer", connected: true, capacity: 4, active: remoteActive)]
        publish()
    }
}

final class CapacityAlertTests: XCTestCase {
    private func project() async throws -> (ProjectEngine, TestProvider) {
        let fixture = try ProjectFixture()
        let provider = TestProvider()
        let engine = try ProjectEngine(location: fixture.location, provider: { provider })
        addTeardownBlock {
            await engine.shutdown()
            withExtendedLifetime(fixture) {}
        }
        await engine.shortenCapacityDelay()
        await engine.connect()
        return (engine, provider)
    }

    private func settle() async throws { try await Task.sleep(for: .milliseconds(250)) }

    func testIdleInternalWakeDescribesBacklogWithoutDispatchOrRepetition() async throws {
        let (engine, provider) = try await project()
        var saved = try await engine.saveTickets([
            Ticket(id: "ready", title: "Do not forward title", details: "Private body"),
            Ticket(id: "ongoing", title: "Ongoing", status: .inProgress),
            Ticket(id: "later", title: "Wait", dependencies: ["ongoing"]),
            Ticket(id: "held", title: "Hold", status: .blocked),
            Ticket(id: "review", title: "Review", status: .review),
            Ticket(id: "done", title: "Done", status: .done),
            Ticket(id: "cancelled", title: "Cancelled", status: .cancelled)
        ])
        try await eventually { await provider.turns.count == 1 }
        let turns = await provider.turns
        let first = try XCTUnwrap(turns.first)
        XCTAssertEqual(first.agent, Agent.mainID)
        XCTAssertEqual(first.message.origin, .capacity)
        XCTAssertFalse(first.message.shouldSteer)
        let prompts = await provider.receivedPrompts
        let prompt = try XCTUnwrap(prompts[first.message.id])
        for phrase in ["Internal capacity notice", "Running workers: 0", "slots: 4 of 4", "3 (2 todo, 1 in progress)",
                       "Ready unassigned todo (1): ready", "later needs ongoing", "In progress: ongoing"] {
            XCTAssertTrue(prompt.contains(phrase), prompt)
        }
        XCTAssertFalse(prompt.contains("User request") || prompt.contains("Private body") || prompt.contains("Do not forward"))
        let board = try await engine.posts(), history = try await engine.history(Agent.mainID)
        let snapshot = await engine.snapshot()
        XCTAssertTrue(board.isEmpty && history.isEmpty)
        XCTAssertEqual(snapshot.state.agents.count, 1)
        await provider.emit(.ended(thread: first.thread, turn: first.turn, outcome: .success))
        try await eventually { await engine.snapshot().state.conductor.run == nil }
        saved[0].title = "Edited title"
        try await engine.saveTickets([saved[0]])
        for _ in 0..<5 { await engine.publish(); await engine.pump() }
        try await settle()
        let count = await provider.turns.count
        XCTAssertEqual(count, 1)
        saved[1].status = .done
        try await engine.saveTickets([saved[1]])
        try await eventually { await provider.turns.count == 2 }
        let next = await provider.turns.last?.message.text
        let ready = try XCTUnwrap(next?.components(separatedBy: "\n").first { $0.hasPrefix("Ready unassigned todo (2): ") })
        XCTAssertEqual(Set(ready.components(separatedBy: ": ")[1].components(separatedBy: ", ")), ["ready", "later"])
    }

    func testAcceptedUserSteerSurvivesInterruptionOfCapacityTurn() async throws {
        let (engine, provider) = try await project()
        try await engine.saveTickets([Ticket(id: "todo", title: "Task")])
        try await eventually { await engine.snapshot().state.conductor.run?.turnID != nil }
        try await engine.submit("Review only")
        try await eventually { await engine.snapshot().state.conductor.run?.message.origin == .user }
        try await engine.control("main", .pause)
        try await eventually { await engine.snapshot().state.conductor.run == nil }
        let paused = await engine.snapshot().state.conductor
        XCTAssertEqual(paused.queue.count, 1)
        XCTAssertTrue(paused.queue.first?.text.contains("Review only") == true)
        XCTAssertFalse(paused.queue.first?.text.contains("Running workers") == true)
        let steers = await provider.steers
        XCTAssertEqual(steers.map(\.message.origin), [.user])
    }

    func testUserTurnTakesPriorityAndTransientDemandDoesNotWake() async throws {
        let (engine, provider) = try await project()
        var ticket = try await engine.saveTickets([Ticket(id: "task", title: "Task")])[0]
        try await engine.submit("Keep working")
        try await eventually { await engine.snapshot().state.conductor.run?.turnID != nil }
        try await settle()
        let steers = await provider.steers
        let main = await engine.snapshot().state.conductor
        XCTAssertTrue(steers.isEmpty && main.queue.isEmpty)
        XCTAssertEqual(main.run?.message.origin, .user)
        try await provider.complete("main")
        try await eventually { await provider.turns.count == 2 }
        try await provider.complete("main")
        try await eventually { await engine.snapshot().state.conductor.run == nil }
        ticket.status = .done
        ticket = try await engine.saveTickets([ticket])[0]
        ticket.status = .todo
        ticket = try await engine.saveTickets([ticket])[0]
        try await eventually { await provider.turns.count == 3 }
        try await provider.complete("main")
        try await eventually { await engine.snapshot().state.conductor.run == nil }
        ticket.status = .done
        try await engine.saveTickets([ticket])
        try await engine.saveTickets([Ticket(id: "short", title: "Short-lived")])
        await engine.setProjectPaused(true)
        try await settle()
        let count = await provider.turns.count
        XCTAssertEqual(count, 3)
    }

    func testRealWorkerCoversTicketButCoordinatorAndHelperDoNot() async throws {
        let (engine, provider) = try await project()
        var settings = ProjectSettings()
        settings.maxWorkers = 2
        try await engine.configure(settings)
        _ = try await engine.delegate(.init(name: "Worker", prompt: "Work"))
        try await eventually { await provider.turns.count == 1 }
        try await settle()
        let covered = await provider.turns.count
        XCTAssertEqual(covered, 1)
        _ = try await engine.delegate(.init(name: "Coordinator", prompt: "Coordinate", role: .coordinator))
        _ = try await engine.delegate(.init(name: "Helper", prompt: "Help", role: .subagent))
        try await engine.saveTickets([Ticket(id: "extra", title: "Extra")])
        try await eventually { await provider.turns.count == 3 }
        try await settle()
        let full = await provider.turns.count
        XCTAssertEqual(full, 3)
        settings.maxWorkers = 3
        try await engine.configure(settings)
        try await eventually { await provider.turns.count == 4 }
        let notice = await provider.turns.last?.message
        XCTAssertEqual(notice?.origin, .capacity)
        XCTAssertTrue(notice?.text.contains("Running workers: 1") == true)
        XCTAssertTrue(notice?.text.contains("slots: 1 of 3") == true)
    }

    func testLateOpenYieldsToUserAndDropsObsoleteNotice() async throws {
        let (engine, provider) = try await project()
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        await provider.delayOpen(until: gate.stream)
        var ticket = try await engine.saveTickets([Ticket(id: "gate", title: "Gate")])[0]
        try await eventually { await provider.openedModels.count == 1 }
        try await engine.submit("Review this")
        ticket.status = .done
        try await engine.saveTickets([ticket])
        gate.continuation.finish()
        try await eventually { await provider.turns.count == 1 }
        let turns = await provider.turns, steers = await provider.steers
        XCTAssertEqual(turns.first?.message.origin, .user)
        XCTAssertTrue(steers.isEmpty)
    }

    func testPauseDisconnectMembershipAndShutdownSuppressPendingWakes() async throws {
        let (engine, provider) = try await project()
        try await engine.control("main", .pause)
        try await engine.saveTickets([Ticket(id: "wait", title: "Wait")])
        try await settle()
        await engine.setProjectPaused(true)
        try await engine.control("main", .resume)
        try await settle()
        await engine.setProjectPaused(false)
        _ = try await engine.prepareJoin(name: "Fixture")
        for mode: MultiplayerMode in [.joining, .joined, .disconnected, .hosting] {
            await engine.setCapacityMode(mode, remoteActive: 1)
            try await settle()
        }
        let count = await provider.turns.count
        XCTAssertEqual(count, 0)
        await engine.setCapacityMode(.hosting)
        try await eventually { await provider.turns.count == 1 }
        try await provider.complete("main")
        try await eventually { await engine.snapshot().state.conductor.run == nil }
        try await engine.saveTickets([Ticket(id: "new", title: "New")])
        await engine.disconnect("Disconnected")
        try await settle()
        let disconnected = await provider.turns.count
        XCTAssertEqual(disconnected, 1)
        let (other, second) = try await project()
        try await other.saveTickets([Ticket(id: "pending", title: "Pending")])
        await other.shutdown()
        try await settle()
        let after = await second.turns.count
        XCTAssertEqual(after, 0)
    }
}

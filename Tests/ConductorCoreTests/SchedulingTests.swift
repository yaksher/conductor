import Foundation
import XCTest
@testable import ConductorCore

private extension ProjectEngine {
    /// Simulate reservations that outlive a ticket file edit or a remote connection.
    func overviewWithReservations() -> SchedulingOverview {
        func assignment(_ id: String) -> DispatchMessage {
            DispatchMessage(id, origin: .assignment, from: Agent.mainID, ticketID: id)
        }
        var busy = Agent(id: "busy", name: "Busy", path: "/busy", role: .worker)
        busy.run = Run(message: assignment("running"))
        busy.queue = [assignment("queued")]
        state.agents[busy.id] = busy
        var lead = Agent(id: "lead", name: "Lead", path: "/lead", role: .coordinator)
        lead.assignment = ActiveAssignment(assignment("waiting"))
        lead.queue = [DispatchMessage("One", origin: .result), DispatchMessage("Two", origin: .result)]
        state.agents[lead.id] = lead
        for id in ["paused", "failed", "stopping"] {
            var agent = Agent(id: id, name: id, path: "/" + id, role: .worker)
            if id == "stopping" {
                agent.run = Run(message: assignment(id), interrupting: true, discardOnInterrupt: true)
            } else {
                agent.paused = id == "paused"
                agent.failure = id == "failed" ? "Failure" : nil
                agent.queue = [assignment(id), DispatchMessage("Waiting", origin: .direct)]
            }
            state.agents[id] = agent
        }
        state.remoteJobs = ["peer": MultiplayerJob(machine: "offline", agent: "peer", ticket: "remote",
                                                   parent: "main", role: .worker, parentAssignment: nil)]
        return schedulingOverview()
    }
}

extension DispatcherTests {
    func testSchedulingCountsRunnableThreadsOnceAndExcludesHoldsAndReservations() async throws {
        let fixture = try ProjectFixture()
        let engine = try ProjectEngine(location: fixture.location, provider: { TestProvider() })
        addTeardownBlock { await engine.shutdown(); withExtendedLifetime(fixture) {} }
        let ids = ["running", "queued", "waiting", "paused", "failed", "stopping", "remote", "parent"]
        try await engine.saveTickets(ids.map { Ticket(id: $0, title: $0) } + [
            Ticket(id: "assigned", title: "Assigned", assignee: "other"),
            Ticket(id: "stopped", title: "Manually stopped", status: .inProgress, assignee: "busy"),
            Ticket(id: "closed", title: "Closed", status: .done),
            Ticket(id: "cancelled", title: "Cancelled", status: .cancelled),
            Ticket(id: "blocked", title: "Blocked", status: .blocked),
            Ticket(id: "review", title: "Check", status: .review, assignee: "busy"),
            Ticket(id: "depends", title: "Waiting", dependencies: ["review"]),
            Ticket(id: "ready", title: "Ready", parentID: "parent", dependencies: ["closed"])
        ])
        let schedule = await engine.overviewWithReservations()
        XCTAssertEqual(schedule.busyWorkers, 2)
        XCTAssertEqual(schedule.queuedWorkers, 0)
        XCTAssertEqual(schedule.spareWorkers, 2)
        XCTAssertEqual(schedule.busyCoordinators, 0)
        XCTAssertEqual(schedule.queuedCoordinators, 1)
        XCTAssertEqual(schedule.spareCoordinators, 3)
        XCTAssertEqual(schedule.remoteReservations, 1)
        XCTAssertEqual(schedule.reservedTickets, 4)
        XCTAssertEqual(schedule.readyLeaves, ["ready"])
        XCTAssertEqual(schedule.review, ["review"])
        XCTAssertEqual(schedule.waitingOnDependencies, 1)
        XCTAssertEqual(Set(schedule.holds), ["blocked", "assigned", "stopped", "paused", "failed", "stopping"])
    }

    func testSchedulingConductorAndLeadRefreshOnResultSteers() async throws {
        let (engine, provider) = try await setup()
        let worker = try await engine.delegate(.init(name: "Busy", prompt: "Work"))
        try await eventually { await engine.snapshot().state.agents[worker.id]?.run?.turnID != nil }
        var prerequisite = try await engine.saveTickets([
            Ticket(id: "prerequisite", title: "First", status: .review),
            Ticket(id: "next-task", title: "Second", dependencies: ["prerequisite"]),
            Ticket(id: "other-task", title: "Independent")
        ])[0]
        let lead = try await engine.delegate(.init(name: "Lead", prompt: "Coordinate", role: .coordinator))
        try await engine.submit("Plan")
        try await eventually { await engine.snapshot().state.conductor.run?.turnID != nil }
        try await eventually { await engine.snapshot().state.agents[lead.id]?.run?.turnID != nil }
        let starts = await provider.turns
        XCTAssertEqual(starts.count, 3)
        for turn in starts {
            let prompt = await provider.receivedPrompts[turn.message.id] ?? ""
            XCTAssertEqual(prompt.contains("reportRouting"), turn.agent == Agent.mainID)
            XCTAssertTrue(prompt.contains("designated coordinator"))
            if turn.agent == worker.id {
                XCTAssertFalse(prompt.contains("Scheduling overview"))
                continue
            }
            XCTAssertTrue(prompt.contains("already authorized"))
            XCTAssertTrue(prompt.contains("other-task"))
            XCTAssertFalse(prompt.contains("next-task"))
        }
        prerequisite.status = .done
        try await engine.saveTickets([prerequisite])
        for id in [Agent.mainID, lead.id] {
            let message = DispatchMessage("Reviewed", origin: .result, from: worker.id, steer: true)
            try await engine.enqueue(message, to: id)
            try await eventually { await provider.receivedPrompts[message.id] != nil }
            let prompt = await provider.receivedPrompts[message.id] ?? ""
            XCTAssertTrue(prompt.contains("next-task") && prompt.contains("other-task"))
            XCTAssertTrue(prompt.contains("recheck ready work"))
            XCTAssertFalse(prompt.contains("prerequisite"))
        }
        let steers = await provider.steers
        XCTAssertEqual(steers.map(\.message.origin), [.result, .result])
    }
}

private actor SchedulingReviews {
    var chats = [SideChat]()
    func check(_ chat: SideChat) -> String {
        chats.append(chat)
        return "Review parallel work (check \(chats.count))"
    }
}

extension CapacityAlertTests {
    func testSchedulingLunaFindsLaterReadyLeavesDuringWorkAndSuppressesRepeats() async throws {
        let reviews = SchedulingReviews()
        let (engine, provider) = try await lunaProject { await reviews.check($0) }
        try await engine.control("main", .pause)
        let worker = try await engine.delegate(.init(name: "Busy", prompt: "Work"))
        try await eventually { await engine.snapshot().state.agents[worker.id]?.run?.turnID != nil }
        let backlog = (0..<24).map { Ticket(id: "hold-\($0)", title: "Wait", status: .blocked) }
        try await engine.saveTickets(backlog + [
            Ticket(id: "parallel-a", title: "First"), Ticket(id: "parallel-b", title: "Second")
        ])
        try await engine.control("main", .resume)
        try await eventually { await engine.snapshot().state.conductor.run?.turnID != nil }
        let checks = await reviews.chats
        let chat = try XCTUnwrap(checks.first)
        XCTAssertEqual(chat.model.model, "gpt-6-luna")
        XCTAssertTrue(chat.idleReview == true)
        let overview = try JSONDecoder().decode(JSONValue.self, from: Data(chat.context.utf8))
        XCTAssertFalse(overview["tickets"].compact.contains("parallel-"))
        let schedule = overview["scheduling"]
        XCTAssertEqual(schedule["busyWorkers"], 1)
        XCTAssertEqual(schedule["spareAfterQueue"], 3)
        XCTAssertEqual(schedule["busyCoordinators"], 0)
        XCTAssertEqual(schedule["spareCoordinatorsAfterQueue"], 4)
        XCTAssertEqual(schedule["readyLeaves"]["ids"], ["parallel-a", "parallel-b"])
        XCTAssertEqual(schedule["holds"]["count"], 24)
        XCTAssertEqual(schedule["holds"]["ids"].array?.count, 16)
        try await provider.complete("main")
        try await eventually { await reviews.chats.count >= 3 }
        let turns = await provider.turns
        XCTAssertEqual(turns.map(\.message.origin), [.assignment, .capacity])
        try await engine.saveTickets([Ticket(id: "parallel-c", title: "New work")])
        try await eventually { await provider.turns.count == 3 }
        let visible = try await engine.history("main", forUserOnly: true)
        XCTAssertTrue(visible.isEmpty)
    }

    func testSchedulingLunaRequiresExactEnabledModelAndUnchangedWorkAtLaunch() async throws {
        XCTAssertEqual(CapacityMonitor().delay, .seconds(30))
        XCTAssertEqual(CapacityMonitor().interval, .seconds(300))
        let (engine, provider) = try await lunaProject()
        let variant = ModelOption(id: "gpt-6-luna-other", name: "Other", efforts: ["low"])
        await provider.setModels([variant])
        try await engine.refreshAccount()
        var task = try await engine.saveTickets([
            Ticket(id: "task", title: "Task"), Ticket(id: "hold", title: "Held", status: .blocked)
        ])[0]
        let noTimer = await engine.capacity.timer
        XCTAssertNil(noTimer)
        var settings = ProjectSettings()
        settings.modelOverrides["gpt-6-luna"] = false
        try await engine.configure(settings)
        let luna = ModelOption(id: "gpt-6-luna", name: "Luna", efforts: ["low"])
        await provider.setModels([variant, luna])
        try await engine.refreshAccount()
        let disabledTimer = await engine.capacity.timer
        XCTAssertNil(disabledTimer)
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        await provider.delayOpen(until: gate.stream)
        settings.modelOverrides["gpt-6-luna"] = true
        try await engine.configure(settings)
        try await eventually { await provider.openedModels.count == 1 }
        task.status = .done
        try await engine.saveTickets([task])
        gate.continuation.finish()
        try await eventually { await engine.snapshot().state.conductor.run == nil }
        let turns = await provider.turns
        XCTAssertTrue(turns.isEmpty, "An unrelated open ticket cannot keep a stale wake current")
    }
}

import XCTest
@testable import ConductorCore

extension DispatcherTests {
    @discardableResult private func route(_ engine: ProjectEngine, _ request: JSONValue) async throws -> JSONValue {
        try await eventually { await engine.snapshot().state.conductor.run?.turnID != nil }
        return try await tool(engine, Agent.mainID, "project_settings", ["reportRouting": request])
    }

    func testReportRoutingScopeValidationPermissionCyclesAndPersistence() async throws {
        for role in AgentRole.allCases {
            let tool = try XCTUnwrap(ProjectTools.definitions(role).first { $0.name == "project_settings" })
            XCTAssertEqual(tool.schema["properties"]["reportRouting"] != .null, role == .conductor)
        }
        let (engine, _) = try await setup()
        try await engine.submit("Route work")
        let a = try await engine.delegate(.init(name: "A", prompt: "Coordinate", role: .coordinator))
        let b = try await engine.delegate(.init(name: "B", prompt: "", role: .coordinator))
        let worker = try await engine.delegate(.init(name: "Build", prompt: "Work"))
        let workspace = JSONValue.string(try XCTUnwrap(worker.workspaceID))
        try await eventually { await engine.snapshot().state.agents[worker.id]?.run?.turnID != nil }
        let initial = try await route(engine, ["action": "list"])
        XCTAssertEqual(initial, ["threads": [:], "workspaces": [:]])
        try await route(engine, ["action": "set", "thread": .string(a.path), "coordinator": .string(b.path)])
        let saved = try await route(engine, ["action": "set", "workspace": workspace, "coordinator": .string(a.id)])
        XCTAssertEqual(saved["threads"][a.id].string, b.id)
        XCTAssertEqual(saved["workspaces"][try XCTUnwrap(worker.workspaceID)].string, a.id)
        let journal = try ProjectJournal(storage: engine.location.storage, readOnly: true).load()
        XCTAssertEqual(journal.reportRouting?.json, saved)
        XCTAssertNil(journal.agents[a.id]?.threadID)

        for id in [a.id, worker.id] {
            let read = try await tool(engine, id, "project_settings", [:])
            XCTAssertNil(read.object?["reportRouting"])
            let batch = try await tool(engine, id, "project_batch", ["calls": [
                ["tool": "project_settings", "arguments": ["reportRouting": ["action": "list"]]],
                ["tool": "project_settings", "arguments": ["reportRouting": ["action": "clear", "workspace": workspace]]]
            ], "parallel": true])
            XCTAssertEqual(batch.array?.map { $0["ok"] }, [false, false])
        }
        let bad: [JSONValue] = [
            ["action": "set", "thread": .string(b.id), "coordinator": .string(a.id)],
            ["action": "set", "thread": .string(a.id), "coordinator": .string(a.path)],
            ["action": "set", "thread": "main", "coordinator": .string(a.id)],
            ["action": "set", "thread": .string(a.id), "coordinator": .string(worker.path)],
            ["action": "set", "workspace": workspace, "coordinator": "main"],
            ["action": "set", "workspace": "missing", "coordinator": .string(a.id)],
            ["action": "set", "thread": "missing", "coordinator": .string(a.id)],
            ["action": "clear", "thread": .string(a.id), "workspace": workspace],
            ["action": "clear", "workspace": workspace, "coordinator": .string(a.id)],
            ["action": "list", "thread": .string(a.id)], ["action": "clear"], .null
        ]
        for request in bad {
            do { try await route(engine, request); XCTFail("Accepted \(request.compact)") }
            catch is ConductorError {}
        }
        let unchanged = try await route(engine, ["action": "list"])
        XCTAssertEqual(unchanged, saved)
        try await route(engine, ["action": "clear", "thread": .string(a.path)])
        let cleared = try await route(engine, ["action": "clear", "workspace": workspace])
        XCTAssertEqual(cleared, initial)
    }

    func testReportRoutingThreadWinsForCurrentAssignmentAndWorkspaceAppliesToFutureWorkers() async throws {
        let (engine, provider) = try await setup()
        try await engine.submit("Coordinate")
        let owner = try await engine.delegate(.init(name: "Original owner", prompt: "", role: .coordinator))
        let tree = try await engine.delegate(.init(name: "Tree lead", prompt: "", role: .coordinator))
        let thread = try await engine.delegate(.init(name: "Thread lead", prompt: "", role: .coordinator))
        let worker = try await engine.delegate(.init(name: "Shared", prompt: "Check", parentID: owner.id))
        let workspace = JSONValue.string(try XCTUnwrap(worker.workspaceID))
        try await eventually { await engine.snapshot().state.agents[worker.id]?.run?.turnID != nil }
        _ = try await tool(engine, Agent.mainID, "project_settings", ["workerStopRecipient": .string(owner.id)])
        try await route(engine, ["action": "set", "workspace": workspace, "coordinator": .string(tree.id)])
        try await route(engine, ["action": "set", "thread": .string(worker.path), "coordinator": .string(thread.path)])
        let later = try await engine.delegate(.init(name: "Later", prompt: "Test", workspaceID: worker.workspaceID))
        try await eventually { await engine.snapshot().state.agents[later.id]?.run?.turnID != nil }
        let summary = String(repeating: "result ", count: 300) + "end"
        try await provider.complete(worker.id, summary)
        try await provider.complete(later.id, "More findings")
        try await eventually { await engine.snapshot().state.agents[thread.id]?.run?.turnID != nil }
        try await eventually { await engine.snapshot().state.agents[tree.id]?.run?.turnID != nil }
        let state = await engine.snapshot().state
        let routed = try XCTUnwrap(state.agents[thread.id]?.run?.message)
        XCTAssertTrue(routed.text.hasSuffix(summary))
        XCTAssertEqual(routed.author?.id, worker.id)
        XCTAssertEqual(routed.author?.workspace, worker.workspaceID)
        XCTAssertFalse(routed.isForUser)
        XCTAssertEqual(state.agents[tree.id]?.run?.message.from, later.id)
        XCTAssertNil(state.agents[owner.id]?.run)
        XCTAssertTrue(state.agents.values.allSatisfy { $0.queue.isEmpty && $0.run?.steering == nil })
        let steers = await provider.steers
        XCTAssertTrue(steers.isEmpty)
        let main = try await engine.history(Agent.mainID)
        XCTAssertFalse(main.contains { $0.kind == .result })

        try await route(engine, ["action": "clear", "thread": .string(worker.id)])
        try await engine.saveTickets([Ticket(id: "another", title: "Check again")])
        try await engine.assign(ticketID: "another", to: worker.id)
        try await eventually { await engine.snapshot().state.agents[worker.id]?.run?.turnID != nil }
        try await provider.complete(worker.id, "Checked again")
        try await eventually { await provider.steers.count == 1 }
        let next = await provider.steers
        XCTAssertEqual(next.map(\.turn), [try XCTUnwrap(state.agents[tree.id]?.run?.turnID)])
        XCTAssertEqual(next.first?.message.text, "Ticket another\nChecked again")
    }

    func testReportRoutingOnlySignalsMatchingNestedParentAndRespectsManualPause() async throws {
        let (engine, provider) = try await setup()
        try await engine.submit("Coordinate")
        let lead = try await engine.delegate(.init(name: "Report lead", prompt: "", role: .coordinator))
        let owner = try await engine.delegate(.init(name: "Waiting parent", prompt: "Assign work", role: .coordinator))
        try await eventually { await engine.snapshot().state.agents[owner.id]?.run?.turnID != nil }
        let worker = try await engine.delegate(.init(name: "Child", prompt: "Check", parentID: owner.id))
        let nested = await engine.snapshot().state.agents[owner.id]?.assignment
        let assignment = try XCTUnwrap(nested)
        try await route(engine, ["action": "set", "thread": .string(worker.id), "coordinator": .string(lead.id)])
        try await provider.complete(owner.id, "Waiting")
        try await eventually { await engine.snapshot().state.agents[owner.id]?.automaticPause == .waiting }
        try await engine.control(owner.id, .pause)
        try await eventually { await engine.snapshot().state.agents[worker.id]?.run?.turnID != nil }
        let findings = String(repeating: "findings ", count: 250)
        try await provider.complete(worker.id, findings)
        try await eventually { await engine.snapshot().state.agents[lead.id]?.run?.turnID != nil }
        let held = await engine.snapshot().state
        let report = try XCTUnwrap(held.agents[lead.id]?.run?.message)
        XCTAssertNil(report.parentAssignmentID)
        XCTAssertTrue(report.text.hasSuffix(findings))
        let parent = try XCTUnwrap(held.agents[owner.id])
        XCTAssertTrue(parent.paused)
        XCTAssertNil(parent.run)
        XCTAssertEqual(parent.queue.map(\.parentAssignmentID), [assignment.id])
        XCTAssertTrue(parent.queue[0].text.contains(lead.path))
        XCTAssertFalse(parent.queue[0].text.contains("findings"))
        XCTAssertEqual(parent.queue[0].author?.id, worker.id)
        let persisted = try ProjectJournal(storage: engine.location.storage, readOnly: true).load()
        XCTAssertEqual(persisted.agents[owner.id]?.queue, parent.queue)
        let before = await provider.steers
        XCTAssertTrue(before.isEmpty)
        try await engine.control(owner.id, .resume)
        try await eventually { await engine.snapshot().state.agents[owner.id]?.run?.turnID != nil }
        try await provider.complete(owner.id, "Parent done")
        try await eventually { await provider.steers.count == 1 }
        let only = await provider.steers
        XCTAssertEqual(only.map(\.message.from), [owner.id])
        XCTAssertEqual(only.first?.message.text, "Parent done")
        let finished = await engine.snapshot().state
        XCTAssertNil(finished.agents[owner.id]?.assignment)
    }

    func testReportRoutingFallsBackForPausedLeadsAndDeduplicatesStopAndFailure() async throws {
        let (engine, provider) = try await setup()
        try await engine.submit("Route work")
        let lead = try await engine.delegate(.init(name: "Lead", prompt: "", role: .coordinator))
        let fallback = try await engine.delegate(.init(name: "Other", prompt: "", role: .coordinator))
        let worker = try await engine.delegate(.init(name: "Work", prompt: "Task"))
        try await eventually { await engine.snapshot().state.agents[worker.id]?.run?.turnID != nil }
        try await route(engine, ["action": "set", "thread": .string(worker.id), "coordinator": .string(lead.id)])
        try await route(engine, ["action": "set", "workspace": .string(try XCTUnwrap(worker.workspaceID)),
                                 "coordinator": .string(fallback.id)])
        try await engine.control(lead.id, .pause)
        try await engine.control(worker.id, .pause)
        try await eventually { await engine.snapshot().state.agents[fallback.id]?.run?.turnID != nil }
        let first = await engine.snapshot().state
        XCTAssertTrue(first.agents[fallback.id]?.run?.message.text.contains("Interrupted") == true)
        XCTAssertTrue(first.agents[lead.id]?.paused == true)
        XCTAssertTrue(first.agents[lead.id]?.queue.isEmpty == true)
        try await engine.control(fallback.id, .pause)
        try await engine.control(worker.id, .resume)
        try await eventually { await engine.snapshot().state.agents[worker.id]?.run?.turnID != nil }
        await engine.failRun(worker.id, error: "Check failed")
        try await eventually { await provider.steers.count == 1 }
        let alerts = await provider.steers
        XCTAssertTrue(alerts[0].message.text.contains("Needs attention. Check failed"))
        XCTAssertEqual(alerts[0].turn, first.conductor.run?.turnID)
        try await engine.control(lead.id, .resume)
        try await engine.control(worker.id, .resume)
        try await eventually { await engine.snapshot().state.agents[worker.id]?.run?.turnID != nil }
        try await engine.control(worker.id, .stop)
        try await eventually { await engine.snapshot().state.agents[lead.id]?.run?.turnID != nil }
        let final = await engine.snapshot().state
        XCTAssertTrue(final.agents[lead.id]?.run?.message.text.contains("Stopped by request") == true)
        XCTAssertTrue(final.agents[lead.id]?.queue.isEmpty == true)
        XCTAssertTrue(final.conductor.queue.isEmpty)
        let all = await provider.steers
        XCTAssertEqual(all.count, 1)
    }

    func testReportRoutingPreservesExplicitMessagesAndWorkerOwnedHelpers() async throws {
        let (engine, provider) = try await setup()
        try await engine.submit("Plan")
        let lead = try await engine.delegate(.init(name: "Lead", prompt: "", role: .coordinator))
        let worker = try await engine.delegate(.init(name: "Work", prompt: "Task"))
        try await eventually { await engine.snapshot().state.agents[worker.id]?.run?.turnID != nil }
        try await route(engine, ["action": "set", "workspace": .string(try XCTUnwrap(worker.workspaceID)),
                                 "coordinator": .string(lead.id)])
        let helper = try await engine.delegate(.init(name: "Helper", prompt: "Review", role: .subagent, parentID: worker.id))
        try await eventually { await engine.snapshot().state.agents[helper.id]?.run?.turnID != nil }
        try await provider.complete(helper.id, "Private findings")
        try await eventually { await provider.steers.count == 1 }
        _ = try await tool(engine, worker.id, "project_message_conductor", ["text": "Explicit internal update"])
        _ = try await tool(engine, worker.id, "project_message_user", ["text": "Public finding"])
        try await eventually { await engine.snapshot().state.conductor.deliveredReport != nil }
        try await provider.complete(worker.id, "Public finding")
        try await eventually { await engine.snapshot().state.agents[lead.id]?.run?.turnID != nil }
        let steers = await provider.steers
        XCTAssertEqual(steers.map(\.message.origin), [.result, .conductor, .reportContext])
        XCTAssertEqual(steers[0].message.from, helper.id)
        let state = await engine.snapshot().state
        XCTAssertEqual(steers[1].turn, state.conductor.run?.turnID)
        XCTAssertTrue(state.agents[lead.id]?.run?.message.text.hasSuffix("Public finding") == true)
        let history = try await engine.history(Agent.mainID)
        XCTAssertEqual(history.filter(\.isConductorMessage).map(\.text), ["Explicit internal update"])
        XCTAssertFalse(history.contains { $0.kind == .result })
        let user = try await engine.history(Agent.mainID, forUserOnly: true)
        XCTAssertEqual(user.map(\.text), ["Plan", "Public finding"])
        let board = try await engine.posts()
        XCTAssertTrue(board.isEmpty)
    }

    func testReportRoutingHoldsStopDuringProjectPauseAndResumesOriginalAssignment() async throws {
        let (engine, provider) = try await setup()
        try await engine.submit("Route work")
        let lead = try await engine.delegate(.init(name: "Lead", prompt: "", role: .coordinator))
        let worker = try await engine.delegate(.init(name: "Build", prompt: "Work"))
        try await eventually { await engine.snapshot().state.agents[worker.id]?.run?.turnID != nil }
        try await route(engine, ["action": "set", "thread": .string(worker.id), "coordinator": .string(lead.id)])
        await engine.setProjectPaused(true)
        try await eventually { await engine.snapshot().state.activeCount == 0 }
        let paused = await engine.snapshot().state
        XCTAssertEqual(paused.agents[lead.id]?.queue.map(\.from), [worker.id])
        XCTAssertTrue(paused.conductor.queue.allSatisfy { $0.origin == .continuation })
        XCTAssertNotNil(paused.agents[worker.id]?.assignment)
        await engine.setProjectPaused(false)
        try await eventually { await engine.snapshot().state.agents[worker.id]?.run?.turnID != nil }
        try await eventually { await engine.snapshot().state.agents[lead.id]?.run?.turnID != nil }
        let resumed = await engine.snapshot().state
        XCTAssertTrue(resumed.agents[lead.id]?.run?.message.text.contains("Interrupted") == true)
        XCTAssertEqual(resumed.agents[worker.id]?.assignment, paused.agents[worker.id]?.assignment)
        try await provider.complete(worker.id, "Resumed work completed")
        try await eventually { await provider.steers.count == 1 }
        let delivery = await provider.steers
        XCTAssertEqual(delivery.map(\.turn), [try XCTUnwrap(resumed.agents[lead.id]?.run?.turnID)])
        XCTAssertTrue(delivery[0].message.text.hasSuffix("Resumed work completed"))
    }

    func testReportRoutingCoordinatorResultsDoNotCascadeOrReplayAfterHandoff() async throws {
        let (engine, provider) = try await setup()
        try await engine.submit("Coordinate")
        let first = try await engine.delegate(.init(name: "Report lead", prompt: "", role: .coordinator))
        let second = try await engine.delegate(.init(name: "Next lead", prompt: "", role: .coordinator))
        let source = try await engine.delegate(.init(name: "Reporter", prompt: "Review", role: .coordinator))
        try await eventually { await engine.snapshot().state.agents[source.id]?.run?.turnID != nil }
        try await route(engine, ["action": "set", "thread": .string(source.id), "coordinator": .string(first.id)])
        try await route(engine, ["action": "set", "thread": .string(first.id), "coordinator": .string(second.id)])
        try await provider.complete(source.id, "Review finished")
        try await eventually { await engine.snapshot().state.agents[first.id]?.run?.turnID != nil }
        try await route(engine, ["action": "set", "thread": .string(source.id), "coordinator": .string(second.id)])
        try await provider.complete(first.id, "Acknowledged")
        try await eventually { await engine.snapshot().state.agents[first.id]?.automaticPause == .idle }
        let state = await engine.snapshot().state
        XCTAssertNil(state.agents[second.id]?.run)
        XCTAssertTrue(state.agents.values.allSatisfy { $0.queue.isEmpty })
        let steers = await provider.steers
        XCTAssertTrue(steers.isEmpty)
        let turns = await provider.turns.filter { $0.message.origin == .result }
        XCTAssertEqual(turns.map(\.agent), [first.id])
        XCTAssertEqual(turns.first?.message.text, "Review finished")
    }

    func testReportRoutingDroppedQueueAndRetiredWorkspace() async throws {
        let (engine, provider) = try await setup()
        try await engine.submit("Coordinate")
        let lead = try await engine.delegate(.init(name: "Lead", prompt: "", role: .coordinator))
        let worker = try await engine.delegate(.init(name: "Worker", prompt: ""))
        let workspace = try XCTUnwrap(worker.workspaceID)
        try await engine.control(worker.id, .pause)
        try await engine.saveTickets([Ticket(id: "queued", title: "Pending work")])
        try await engine.assign(ticketID: "queued", to: worker.id)
        try await route(engine, ["action": "set", "workspace": .string(workspace), "coordinator": .string(lead.id)])
        try await route(engine, ["action": "set", "thread": .string(worker.id), "coordinator": .string(lead.id)])
        let queued = await engine.snapshot().state.agents[worker.id]?.queue.first
        try await engine.removeQueued(XCTUnwrap(queued).id, from: worker.id)
        try await eventually { await engine.snapshot().state.agents[lead.id]?.run?.turnID != nil }
        let leadTurn = await engine.snapshot().state.agents[lead.id]?.run
        XCTAssertTrue(leadTurn?.message.text.contains("Removed from queue") == true)
        let steers = await provider.steers
        XCTAssertTrue(steers.isEmpty)
        try await engine.removeWorkspace(workspace)
        let routes = try await route(engine, ["action": "list"])
        XCTAssertEqual(routes, ["threads": [:], "workspaces": [:]])
    }

    func testReportRoutingMissingRemoteWorkerRetainsHostAttributionAfterRestart() async throws {
        let fixture = try ProjectFixture()
        let lead = Agent(id: "lead", name: "Lead", path: "/main/lead", role: .coordinator)
        let job = MultiplayerJob(machine: "client", agent: "client-worker", ticket: nil,
                                 parent: Agent.mainID, role: .worker, parentAssignment: nil)
        do {
            var state = ProjectState()
            state.agents[lead.id] = lead
            state.remoteJobs = [job.agent: job]
            state.reportRouting = ReportRouting(threads: [job.agent: lead.id])
            try ProjectJournal(storage: fixture.location.storage).save(state)
        }
        let provider = TestProvider()
        let engine = try ProjectEngine(location: fixture.location, provider: { provider })
        addTeardownBlock {
            await engine.shutdown()
            withExtendedLifetime(fixture) {}
        }
        try await engine.endRemoteReservation(job, reason: "Worker missing")
        try await engine.endRemoteReservation(job, reason: "Retried closure")
        let state = await engine.snapshot().state
        XCTAssertTrue(state.conductor.queue.isEmpty)
        XCTAssertNil(state.remoteJobs?[job.agent])
        let messages = try XCTUnwrap(state.agents[lead.id]?.queue)
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages.first?.author?.id, job.agent)
        XCTAssertEqual(messages.first?.author?.machineID, job.machine)
        XCTAssertTrue(messages.first?.text.contains("Worker missing") == true)
        await engine.connect()
        try await engine.submit("Forget old routes")
        let cleared = try await route(engine, ["action": "clear", "thread": .string(job.agent)])
        XCTAssertEqual(cleared["threads"], [:])
    }
}

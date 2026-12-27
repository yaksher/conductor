import Foundation
import XCTest
@testable import ConductorCore

extension DispatcherTests {
    func testCompletedSharedWorkspaceCleanup() async throws {
        let (engine, provider) = try await setup()
        let a = try await engine.delegate(Assignment(name: "A", prompt: "Build"))
        let b = try await engine.delegate(Assignment(name: "B", prompt: "Check", workspaceID: a.workspaceID))
        try await eventually { await provider.turns.count == 2 }
        try await provider.complete(a.id, "Ready")
        try await provider.complete(b.id, "Ready")
        try await eventually { await engine.snapshot().tickets.allSatisfy { $0.status == .review } }
        var snapshot = await engine.snapshot()
        let tree = try XCTUnwrap(snapshot.state.workspaces.first)
        let history = try await engine.history(a.id)
        XCTAssertFalse(history.isEmpty)
        var tickets = snapshot.tickets
        tickets[0].status = .done
        try await engine.saveTickets([tickets[0]])
        await engine.cleanCompletedWorkspaces()
        XCTAssertTrue(FileManager.default.fileExists(atPath: tree.git.path.path))
        tickets[1].status = .done
        try await engine.saveTickets([tickets[1]])
        await engine.cleanCompletedWorkspaces()
        snapshot = await engine.snapshot()
        XCTAssertTrue(snapshot.state.workspaces.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tree.git.path.path))
        let preserved = try await engine.history(a.id)
        XCTAssertEqual(preserved, history)
        try await eventually { await provider.released.count == 2 }
        for id in [a.id, b.id] {
            XCTAssertEqual(snapshot.state.agents[id]?.retired, true)
            XCTAssertNil(snapshot.state.agents[id]?.workspaceID)
        }
    }

    func testCleanupRequiresEveryWorkerTicketAndIdleUnscheduledOccupants() async throws {
        let (engine, provider) = try await setup()
        var settings = ProjectSettings()
        settings.maxWorkers = 1
        try await engine.configure(settings)
        let worker = try await engine.delegate(.init(name: "Worker", prompt: ""))
        let other = try await engine.delegate(.init(name: "Other", prompt: "", workspaceID: worker.workspaceID))
        let snapshot = await engine.snapshot()
        let tree = try XCTUnwrap(snapshot.state.workspaces.first)
        func kept(line: UInt = #line) async {
            await engine.cleanCompletedWorkspaces()
            let state = await engine.snapshot().state
            XCTAssertEqual(state.workspaces, [tree], line: line)
            XCTAssertTrue(FileManager.default.fileExists(atPath: tree.git.path.path), line: line)
        }
        try await engine.saveTickets([Ticket(title: "First", status: .done, assignee: worker.id)])
        await kept() // Other has no tickets yet.
        try await engine.saveTickets([Ticket(title: "Second", status: .done, assignee: other.id)])
        try await engine.control(other.id, .pause)
        await kept()
        try await engine.control(other.id, .resume)
        let schedule = ProjectSchedule(title: "Later", prompt: "Check", agentID: worker.id,
                                       nextRun: Date().addingTimeInterval(3600))
        try await engine.schedule(schedule)
        await kept()
        await engine.removeSchedule(schedule.id)
        await engine.setProjectPaused(true)
        await kept()
        await engine.setProjectPaused(false)
        _ = try await engine.delegate(.init(name: "Busy", prompt: "Plan", role: .coordinator))
        try await engine.submit("Wait for capacity", to: other.id)
        await kept()
        let queued = await engine.snapshot().state.agents[other.id]?.queue.first
        try await engine.removeQueued(try XCTUnwrap(queued).id, from: other.id)
        let helper = try await engine.delegate(.init(name: "Helper", prompt: "Read", role: .subagent,
                                                      workspaceID: tree.id))
        try await eventually { await provider.turns.contains { $0.agent == helper.id } }
        await kept()
        try await provider.complete(helper.id)
        try await eventually { await engine.snapshot().state.agents[helper.id]?.retired == true }
        await engine.cleanCompletedWorkspaces()
        let clean = await engine.snapshot()
        XCTAssertTrue(clean.state.workspaces.isEmpty)
        XCTAssertEqual(clean.state.liveWorkers, 1) // An unrelated coordinator still runs.
        XCTAssertEqual(clean.liveSubagents, 0)
    }

    func testCleanupWaitsForMultiplayerAndRechecksExternalTicketEdits() async throws {
        let (engine, _) = try await setup()
        let worker = try await engine.delegate(.init(name: "Local", prompt: ""))
        var ticket = try await engine.saveTickets([Ticket(title: "First", status: .done, assignee: worker.id)])[0]
        let incoming = AsyncThrowingStream<MultiplayerLink, Error>.makeStream()
        let listener = MultiplayerListener(invite: "test", connections: incoming.stream,
                                           close: { incoming.continuation.finish() })
        try await engine.startHosting(listener, name: "Host")
        await engine.cleanCompletedWorkspaces()
        let hosting = await engine.snapshot()
        XCTAssertEqual(hosting.state.workspaces.count, 1)
        await engine.disconnectMultiplayer()
        try await engine.prepareJoin(name: "Guest")
        await engine.cleanCompletedWorkspaces()
        let joining = await engine.snapshot()
        XCTAssertEqual(joining.state.workspaces.count, 1)
        await engine.disconnectMultiplayer()
        let store = TicketStore(root: engine.location.root)
        ticket.status = .review
        ticket = try store.save(ticket)
        await engine.cleanCompletedWorkspaces()
        let held = await engine.snapshot()
        XCTAssertEqual(held.state.workspaces.count, 1)
        ticket.status = .done
        try store.save(ticket)
        await engine.cleanCompletedWorkspaces()
        let clean = await engine.snapshot()
        XCTAssertTrue(clean.state.workspaces.isEmpty)
    }

    func testCleanupRetainsDetachedSessionCheckoutEvenWithMatchingLocalTicket() async throws {
        let fixture = try ProjectFixture()
        defer { withExtendedLifetime(fixture) {} }
        let location = fixture.location
        let trees = GitWorktrees(root: location.root, storage: location.worktrees)
        let tree = try trees.create(id: "remote", title: "Peer")
        var worker = Agent(id: "peer", name: "Peer", path: "/main/peer", role: .worker, workspaceID: "remote")
        worker.multiplayerSession = "previous-session"
        do {
            let journal = try ProjectJournal(storage: location.storage)
            var state = ProjectState()
            state.workspaces = [Workspace(id: "remote", name: "Peer", git: tree)]
            state.agents[worker.id] = worker
            try journal.save(state)
        }
        try TicketStore(root: location.root).save(Ticket(title: "Done", status: .done, assignee: worker.id))
        let engine = try ProjectEngine(location: location, provider: { TestProvider() })
        await engine.cleanCompletedWorkspaces()
        let snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.multiplayer.mode, .solo)
        XCTAssertEqual(snapshot.state.workspaces.first?.git, tree)
        XCTAssertTrue(FileManager.default.fileExists(atPath: tree.path.path))
        await engine.shutdown()
    }

    func testCleanupWaitsForSideReadAndCancelledReplyToReleaseCheckout() async throws {
        let fixture = try ProjectFixture()
        let provider = TestProvider()
        let gate = AsyncStream<Void>.makeStream()
        let read = AsyncStream<String>.makeStream()
        let engine = try ProjectEngine(location: fixture.location, sideChatReply: { chat in
            defer { read.continuation.finish() }
            let access = try XCTUnwrap(chat.access)
            let result = try await access.read("read_checkout", ["path": "fixture.txt"])
            read.continuation.yield(result)
            // The provider can finish teardown after its chat has disappeared.
            await Task.detached { for await _ in gate.stream { break } }.value
            return result
        }, provider: { provider })
        addTeardownBlock {
            gate.continuation.finish()
            await engine.shutdown()
            withExtendedLifetime(fixture) {}
        }
        await engine.connect()
        let worker = try await engine.delegate(.init(name: "Worker", prompt: ""))
        try await engine.saveTickets([Ticket(title: "Finished", status: .done, assignee: worker.id)])
        let chat = try await engine.openSideChat(title: "Check", parentID: worker.id)
        try await engine.sendSideChat(chat, text: "Read")
        try await eventually { await engine.sideWorkspaceUsers.count == 1 }
        await engine.cleanCompletedWorkspaces()
        let active = await engine.snapshot()
        XCTAssertEqual(active.liveSubagents, 1)
        XCTAssertEqual(active.state.workspaces.count, 1)
        do {
            try await engine.removeWorkspace(try XCTUnwrap(worker.workspaceID))
            XCTFail("Removed an active side chat's checkout")
        } catch is ConductorError {}
        var iterator = read.stream.makeAsyncIterator()
        let result = await iterator.next()
        XCTAssertTrue(result?.contains("temporary fixture") == true)
        await engine.closeSideChat(chat)
        await engine.cleanCompletedWorkspaces()
        let cancelled = await engine.snapshot()
        XCTAssertEqual(cancelled.state.workspaces.count, 1)
        gate.continuation.finish()
        try await eventually { await engine.snapshot().liveSubagents == 0 }
        await engine.cleanCompletedWorkspaces()
        let clean = await engine.snapshot()
        XCTAssertTrue(clean.state.workspaces.isEmpty)
    }
}

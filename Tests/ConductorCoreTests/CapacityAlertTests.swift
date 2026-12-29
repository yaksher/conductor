import Foundation
import XCTest
@testable import ConductorCore

extension ProjectEngine {
    func shortenCapacityDelay(interval: Duration = .milliseconds(220)) { capacity.delay = .milliseconds(100); capacity.interval = interval }

    func setCapacityMode(_ mode: MultiplayerMode, remoteActive: Int = 0) {
        multiplayer.status.mode = mode
        multiplayer.status.peers = [.init(id: "peer", name: "Peer", connected: true, capacity: 4, active: remoteActive)]
        publish()
    }
}

final class CapacityAlertTests: XCTestCase {
    func lunaProject(reply: @escaping @Sendable (SideChat) async throws -> String = { _ in "Review tickets" }) async throws -> (ProjectEngine, TestProvider) {
        let fixture = try ProjectFixture()
        let provider = TestProvider()
        await provider.setModels([.init(id: CapacityMonitor.model, name: "Luna", efforts: ["low"])])
        let engine = try ProjectEngine(location: fixture.location, sideChatReply: reply, provider: { provider })
        addTeardownBlock {
            await engine.shutdown()
            withExtendedLifetime(fixture) {}
        }
        await engine.shortenCapacityDelay()
        await engine.connect()
        return (engine, provider)
    }

    private func settle() async throws { try await Task.sleep(for: .milliseconds(250)) }

    func testSilentReviewRepeatsWithBlockedAndReviewWorkAndStopsWhenClosed() async throws {
        XCTAssertEqual(CapacityMonitor().delay, .seconds(30))
        XCTAssertEqual(CapacityMonitor().interval, .seconds(300))
        let checks = AsyncStream<SideChat>.makeStream()
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish(); checks.continuation.finish() }
        let (engine, provider) = try await lunaProject { chat in
            checks.continuation.yield(chat)
            for await _ in gate.stream { break }
            return ""
        }
        var iterator = checks.stream.makeAsyncIterator()
        var saved = try await engine.saveTickets([
            Ticket(id: "held", title: "Hold", details: "Private body", status: .blocked),
            Ticket(id: "review", title: "Review", status: .review),
            Ticket(id: "closed", title: "Closed", status: .done),
            Ticket(id: "cancel", title: "Cancelled", status: .cancelled)
        ])
        let start = ContinuousClock.now
        for _ in 0..<5 { await engine.publish() }
        let first = await iterator.next()
        let check = try XCTUnwrap(first)
        XCTAssertEqual(check.model, .init(model: "gpt-6-luna", effort: "low", fastMode: false))
        XCTAssertEqual(check.idleReview, true)
        XCTAssertTrue(check.context.contains("held") && check.context.contains("review"))
        XCTAssertFalse(check.context.contains("Private body") || check.context.contains("closed"))
        let detail = try await check.access?.read("read_tickets", [:])
        XCTAssertTrue(detail?.contains("Private body") == true)
        do { _ = try await check.access?.read("project_dispatch", [:]); XCTFail() } catch {}
        saved[0].status = .done
        try await engine.saveTickets([saved[0]])
        gate.continuation.finish()
        let next = await iterator.next()
        XCTAssertFalse(try XCTUnwrap(next).context.contains("held"))
        XCTAssertGreaterThanOrEqual(start.duration(to: .now), .milliseconds(250))
        saved[1].status = .cancelled
        try await engine.saveTickets([saved[1]])
        let timer = await engine.capacity.timer
        XCTAssertNil(timer)
        let turns = await provider.turns
        XCTAssertTrue(turns.isEmpty)
        do { _ = try await check.access?.read("read_agents", [:]); XCTFail() } catch {}
    }

    func testIdleFailuresAreQuietUntilActionableAndOnlyReportedOncePerOutage() {
        var monitor = CapacityMonitor()
        XCTAssertNil(monitor.recordFailure(.timeout))
        XCTAssertNil(monitor.recordFailure(.noAnswer))
        XCTAssertTrue(monitor.recordFailure(.instructions)?.contains("AGENTS.md") == true)
        XCTAssertNil(monitor.recordFailure(.instructions))
        monitor.cancel()
        XCTAssertNil(monitor.recordFailure(.instructions))
        XCTAssertNotNil(monitor.recordFailure(.signedOut))
        monitor.recovered()
        XCTAssertNotNil(monitor.recordFailure(.instructions))
    }

    func testTransientFailureRetriesWithoutWakingConductor() async throws {
        actor Attempts {
            var count = 0
            func reply() throws -> String {
                count += 1
                if count == 1 { throw SideChatFailure.timeout }
                return ""
            }
        }
        let attempts = Attempts()
        let (engine, provider) = try await lunaProject { _ in try await attempts.reply() }
        try await engine.saveTickets([Ticket(id: "task", title: "Task")])
        try await eventually { await attempts.count >= 2 }
        await assertNoIssues(engine)
        let turns = await provider.turns
        XCTAssertTrue(turns.isEmpty)
    }

    private func assertNoIssues(_ engine: ProjectEngine) async {
        await engine.issue("end of check")
        for await event in engine.events {
            if case .issue(let message) = event {
                XCTAssertEqual(message, "end of check")
                return
            }
        }
        XCTFail("Missing end of check")
    }

    func testStaleFailureCannotAlertAfterTicketChange() async throws {
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        let (engine, _) = try await lunaProject { _ in
            for await _ in gate.stream { break }
            throw SideChatFailure.isolation
        }
        await engine.shortenCapacityDelay(interval: .seconds(30))
        try await engine.saveTickets([Ticket(id: "task", title: "Task")])
        try await eventually { await engine.capacity.activeReview != nil }
        try await engine.saveTickets([Ticket(id: "other", title: "Other")])
        gate.continuation.yield(())
        try await eventually { await engine.capacity.activeReview == nil }
        await assertNoIssues(engine)
    }

    func testLateReviewCannotWakeAfterPause() async throws {
        let gate = AsyncStream<Void>.makeStream()
        let (engine, provider) = try await lunaProject { _ in
            gate.continuation.yield(())
            try? await Task.sleep(for: .seconds(1))
            return "Stale wake"
        }
        try await engine.saveTickets([Ticket(id: "task", title: "Task")])
        for await _ in gate.stream { break }
        await engine.setProjectPaused(true)
        try await settle()
        let turns = await provider.turns
        XCTAssertTrue(turns.isEmpty)
    }

    func testAcceptedUserSteerSurvivesInterruptionOfCapacityTurn() async throws {
        let (engine, provider) = try await lunaProject()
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
        let (engine, provider) = try await lunaProject()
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

    func testFullWorkerPoolStillAllowsReview() async throws {
        let (engine, provider) = try await lunaProject()
        var settings = ProjectSettings()
        settings.maxWorkers = 1
        try await engine.configure(settings)
        _ = try await engine.delegate(.init(name: "Worker", prompt: "Work"))
        try await eventually { await provider.turns.count == 2 }
        let turns = await provider.turns
        XCTAssertEqual(turns.first(where: { $0.agent == Agent.mainID })?.message.origin, .capacity)
    }

    func testLateOpenYieldsToUserAndDropsObsoleteNotice() async throws {
        let (engine, provider) = try await lunaProject()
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
        let (engine, provider) = try await lunaProject()
        try await engine.control("main", .pause)
        try await engine.saveTickets([Ticket(id: "wait", title: "Wait")])
        try await settle()
        await engine.setProjectPaused(true)
        try await engine.control("main", .resume)
        try await settle()
        await engine.setProjectPaused(false)
        _ = try await engine.prepareJoin(name: "Fixture")
        for mode: MultiplayerMode in [.joining, .joined, .disconnected] {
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
        let (other, second) = try await lunaProject()
        try await other.saveTickets([Ticket(id: "pending", title: "Pending")])
        await other.shutdown()
        try await settle()
        let after = await second.turns.count
        XCTAssertEqual(after, 0)
    }
}

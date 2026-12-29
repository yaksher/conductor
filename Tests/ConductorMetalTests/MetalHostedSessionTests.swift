import AppKit
import XCTest
import os
@testable import ConductorCore
@testable import ConductorMetal

final class MetalHostedSessionTests: XCTestCase {
    private func location() -> ProjectLocation {
        ProjectLocation(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    }

    @MainActor func testParkedClientKeepsOneSubscriptionAndFiltersMembershipAfterLeave() async throws {
        _ = NSApplication.shared
        let desktop = Desktop()
        let location = location()
        let (events, output) = AsyncStream<ProjectEvent>.makeStream()
        let stopped = OSAllocatedUnfairLock(initialState: false)
        var joining = ProjectSnapshot()
        joining.multiplayer.mode = .joining
        let client = ProjectClient(location: location, initialSnapshot: joining, events: events, stop: {
            stopped.withLock { $0 = true }
            output.finish()
        }) { request in
            if case .connect = request { return .ok }
            XCTFail("A parked project must not read or mark a thread")
            return .ok
        }
        let projects = MetalProjects(attach: { desktop, _ in Session(desktop, client: client) },
                                     mobileRunning: { false })
        let session = try await projects.open(desktop, location: location, history: false)
        XCTAssertTrue(session.engine?.client === client)
        XCTAssertFalse(session.canOpenConversation(Agent.mainID))
        await projects.park(session)
        output.yield(.reconnecting)
        let deadline = ContinuousClock.now + .seconds(3)
        while !session.reconnecting && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(session.reconnecting)
        var solo = ProjectSnapshot()
        var old = Agent(id: "past", name: "Past", path: "/past", role: .worker)
        old.multiplayerSession = "past-session"
        solo.state.agents[old.id] = old
        output.yield(.resync(solo))
        while session.reconnecting && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertFalse(session.reconnecting)
        XCTAssertTrue(session.canOpenConversation(Agent.mainID))
        XCTAssertFalse(session.canOpenConversation(old.id))
        let reopened = try await projects.open(desktop, location: location, history: false)
        XCTAssertTrue(reopened === session)
        XCTAssertFalse(stopped.withLock { $0 })
        await projects.shutdown()
        XCTAssertTrue(stopped.withLock { $0 })
    }

    @MainActor func testEmptyMetalChecksSharedHostBeforeSilentQuit() async {
        let projects = MetalProjects(mobileRunning: { false })
        let idle = await projects.hasActiveWork { false }
        let busy = await projects.hasActiveWork { true }
        let failed = await projects.hasActiveWork { throw ConductorError("Unavailable") }
        let late = await projects.hasActiveWork(timeout: .milliseconds(20)) {
            try await Task.sleep(for: .seconds(5))
            return false
        }
        XCTAssertFalse(idle)
        XCTAssertTrue(busy && failed && late)
    }

    @MainActor func testQuitReviewChecksParkedHostsMobileAndUnavailableStatus() async throws {
        _ = NSApplication.shared
        let desktop = Desktop()
        let parked = location()
        let current = location()
        let hosting = OSAllocatedUnfairLock(initialState: false)
        let mobile = OSAllocatedUnfairLock(initialState: false)
        let stalled = OSAllocatedUnfairLock(initialState: false)
        let connected = OSAllocatedUnfairLock(initialState: Set<String>())
        let projects = MetalProjects(attach: { desktop, location in
            let (events, output) = AsyncStream<ProjectEvent>.makeStream()
            let client = ProjectClient(location: location, initialSnapshot: .init(), events: events,
                                       stop: { output.finish() }) { request in
                if case .connect = request {
                    connected.withLock { _ = $0.insert(location.id) }
                    return .ok
                }
                guard case .snapshot = request else { throw ConductorError("Unexpected action") }
                var state = ProjectSnapshot()
                if location == parked && hosting.withLock({ $0 }) { state.multiplayer.mode = .hosting }
                return .snapshot(state)
            }
            return Session(desktop, client: client)
        }, mobileRunning: {
            if stalled.withLock({ $0 }) { try await Task.sleep(for: .seconds(5)) }
            return mobile.withLock { $0 }
        })
        mobile.withLock { $0 = true }
        let noProjectActive = await projects.hasActiveWork()
        XCTAssertTrue(noProjectActive)
        mobile.withLock { $0 = false }
        let first = try await projects.open(desktop, location: parked, history: false)
        await projects.park(first)
        _ = try await projects.open(desktop, location: current, history: false)
        let deadline = ContinuousClock.now + .seconds(3)
        // listen() schedules connect asynchronously, before it counts as pending.
        let expected = Set([parked.id, current.id])
        while (connected.withLock { $0 } != expected || projects.hasPendingActivity) && ContinuousClock.now < deadline {
            await Task.yield()
        }
        XCTAssertEqual(connected.withLock { $0 }, expected)
        XCTAssertFalse(projects.hasPendingActivity)
        let idle = await projects.hasActiveWork()
        XCTAssertFalse(idle)
        hosting.withLock { $0 = true }
        let hostActive = await projects.hasActiveWork()
        XCTAssertTrue(hostActive)
        hosting.withLock { $0 = false }
        mobile.withLock { $0 = true }
        let mobileActive = await projects.hasActiveWork()
        XCTAssertTrue(mobileActive)
        mobile.withLock { $0 = false }
        stalled.withLock { $0 = true }
        let unknown = await projects.hasActiveWork(timeout: .milliseconds(20))
        XCTAssertTrue(unknown)
        await projects.shutdown()
    }

    func testHostedActionsPreserveFilterReplyAndDeleteIdentity() async throws {
        let client = ProjectClient(location: location(), initialSnapshot: .init(), events: AsyncStream { $0.finish() }) {
            switch $0 {
            case .history("worker", 99, 12, true): return .items([])
            case .submit("reply", "worker", [], false, "source"): return .ok
            case .deleteMessage("worker", "source", 91, true): return .ok
            default: throw ConductorError("Unexpected request")
            }
        }
        let project = MetalProject(client: client) { XCTFail($0) }
        _ = try await project.history("worker", before: 99, limit: 12, forUserOnly: true)
        try await project.submit("reply", to: "worker", steer: false, replyingTo: "source")
        try await project.deleteMessage("source", in: "worker", sequence: 91, queued: true)
        await project.shutdown()
    }
}

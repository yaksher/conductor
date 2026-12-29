import Foundation
import XCTest
@testable import ConductorCore

private extension MobileControlSession {
    @discardableResult
    func operation(_ action: String, _ args: [String: Any] = [:], revision: String? = nil,
                   id: String = UUID().uuidString, ok: Bool = true,
                   file: StaticString = #filePath, line: UInt = #line) async throws -> MobileResponse {
        var body = args
        body["action"] = action
        body["id"] = id
        body["revision"] = revision
        let bytes = await handle(try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]))
        XCTAssertLessThanOrEqual(bytes.count, 256 * 1024, file: file, line: line)
        let result = try JSONDecoder().decode(MobileResponse.self, from: bytes)
        XCTAssertEqual(result.ok, ok, result.error ?? action, file: file, line: line)
        return result
    }

    func status() async throws -> MobileSnapshot {
        let result = try await operation("snapshot")
        return try XCTUnwrap(result.snapshot)
    }
}

final class MobileOperationTests: XCTestCase {
    private func project() async throws -> ProjectEngine {
        let fixture = try ProjectFixture()
        let provider = TestProvider()
        await provider.setModels([ModelOption(id: "local", name: "Local", efforts: ["high"], supportsFast: true)])
        let engine = try ProjectEngine(location: fixture.location, provider: { provider })
        addTeardownBlock {
            await engine.shutdown()
            withExtendedLifetime(fixture) {}
        }
        await engine.connect()
        return engine
    }

    func testProjectRevisionReplayIsolationAndMultiplayer() async throws {
        let engine = try await project()
        let a = MobileControlSession(engine: engine), b = MobileControlSession(engine: engine)
        let first = try await a.status(), second = try await b.status()
        XCTAssertEqual(first.capacity.count, 3)
        try await b.operation("pauseProject", revision: first.revision, ok: false)
        try await a.operation("pauseProject", ["command": "invalid"], revision: first.revision, ok: false)
        try await a.operation("pauseProject", revision: first.revision, id: "pause")
        try await a.operation("pauseProject", revision: first.revision, id: "pause")
        try await b.operation("post", ["text": "stale"], revision: second.revision, ok: false)
        let paused = try await a.status()
        XCTAssertTrue(paused.paused)
        try await a.operation("resumeProject", revision: paused.revision, id: "pause", ok: false)
        try await a.operation("resumeProject", revision: paused.revision)
        let active = try await a.status()
        try await a.operation("post", ["text": "once", "tags": ["tag"]], revision: active.revision, id: "post")
        try await a.operation("post", ["text": "once", "tags": ["tag"]], revision: active.revision, id: "post")
        let posts = try await engine.posts()
        XCTAssertEqual(posts.map(\.text), ["once"])
        let fresh = try await a.status()
        try await a.operation("dm", ["agentID": "main", "text": "hello"], revision: fresh.revision)
        await engine.mobileTestJoin()
        XCTAssertFalse(a.valid)
        let guest = MobileControlSession(engine: engine)
        let joined = try await guest.status()
        XCTAssertTrue(joined.actions.isEmpty)
        try await guest.operation("pauseProject", revision: joined.revision, ok: false)
        try await guest.operation("dm", ["agentID": "main", "text": "hello"], revision: joined.revision, ok: false)
        try await guest.operation("dispatch", ["role": "worker", "name": "Test", "text": "task"],
                                  revision: joined.revision, ok: false)
    }

    func testTicketEditsBoundToDetailAndCurrentContents() async throws {
        let engine = try await project()
        let session = MobileControlSession(engine: engine)
        let first = try await session.status()
        try await session.operation("createTicket", ["ticketID": "one", "title": "Title", "details": "Original",
            "status": "todo", "labels": ["phone"], "dependencies": []], revision: first.revision)
        let detail = try await session.operation("ticket", ["ticketID": "one"])
        XCTAssertEqual(detail.ticket?.details, "Original")
        let refreshed = try await session.status()
        let edit = ["ticketID": "one", "status": "blocked", "details": "Updated"]
        try await session.operation("editTicket", edit, revision: refreshed.revision, ok: false)
        try await session.operation("editTicket", edit, revision: detail.revision)
        let updated = try await session.operation("ticket", ["ticketID": "one"])
        XCTAssertEqual(updated.ticket?.status, "blocked")
        XCTAssertEqual(updated.ticket?.labels, ["phone"])
        let tickets = await engine.tickets
        var changed = try XCTUnwrap(tickets.first)
        changed.details = String(repeating: "x", count: 8193)
        try await engine.saveTickets([changed])
        try await session.operation("editTicket", edit, revision: updated.revision, ok: false)
        let clipped = try await session.operation("ticket", ["ticketID": "one"])
        XCTAssertEqual(clipped.ticket?.truncated, true)
        XCTAssertNil(clipped.revision)
    }

    func testQueueEditsDoNotOverwriteConcurrentChanges() async throws {
        let engine = try await project()
        try await engine.control("main", .pause, fromButton: false)
        try await engine.submit("first")
        let session = MobileControlSession(engine: engine)
        _ = try await session.status()
        let queue = try await session.operation("queue", ["agentID": "main"])
        let id = try XCTUnwrap(queue.queue?.first?.id)
        let target = ["agentID": "main", "queueID": id]
        await engine.setProjectPaused(true)
        try await session.operation("removeQueued", target, revision: queue.revision, ok: false)
        let paused = try await session.operation("queue", ["agentID": "main"])
        XCTAssertFalse(try XCTUnwrap(paused.queue?.first).editable)
        await engine.setProjectPaused(false)
        let beforeEdit = try await session.operation("queue", ["agentID": "main"])
        try await engine.editQueued(id, in: "main", original: "first", text: "second")
        try await session.operation("removeQueued", target, revision: beforeEdit.revision, ok: false)
        let refreshed = try await session.operation("queue", ["agentID": "main"])
        try await session.operation("editQueued", ["agentID": "main", "queueID": id, "text": "third"],
                                    revision: refreshed.revision)
        let final = try await session.operation("queue", ["agentID": "main"])
        XCTAssertEqual(final.queue?.first?.text, "third")
        try await session.operation("removeQueued", target, revision: final.revision)
        let empty = try await session.operation("queue", ["agentID": "main"])
        XCTAssertEqual(empty.queue, [])
    }

    func testEscapedSnapshotStaysBoundedAndClippedQueueCannotBeEdited() async throws {
        let engine = try await project()
        try await engine.control("main", .pause, fromButton: false)
        try await engine.submit(String(repeating: "x", count: 8193))
        await engine.mobileTestLargeSnapshot()
        let session = MobileControlSession(engine: engine)
        let snapshot = try await session.status()
        XCTAssertTrue(snapshot.truncated)
        XCTAssertLessThan(snapshot.threads.count, 96)
        let page = try await session.operation("queue", ["agentID": "main"])
        let row = try XCTUnwrap(page.queue?.first)
        XCTAssertFalse(row.editable)
        try await session.operation("editQueued", ["agentID": "main", "queueID": row.id, "text": "clobber"],
                                    revision: page.revision, ok: false)
    }

    func testDispatchRechecksAfterGitAndRollsBackOnlyNewCheckout() async throws {
        let engine = try await project()
        let session = MobileControlSession(engine: engine)
        try await engine.saveTickets([Ticket(id: "one", title: "Task")])
        let initial = try await session.status()
        let request = MobileRequest(id: "worker", action: .dispatch, revision: initial.revision,
                                    text: "task", ticketID: "one", name: "Worker", role: "worker")
        try await engine.mobileTestRace(request, session: session)
        let result = await engine.snapshot()
        XCTAssertEqual(result.state.agents.count, 1)
        XCTAssertTrue(result.state.workspaces.isEmpty)
        XCTAssertEqual(result.tickets.first?.details, "Changed during checkout")
        XCTAssertNil(result.tickets.first?.assignee)
        let path = engine.location.storage.appendingPathComponent("worktrees")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: path.path), [])
    }

    func testModelAndRoleAllowlist() async throws {
        let engine = try await project()
        let session = MobileControlSession(engine: engine)
        let first = try await session.status()
        let thread = try XCTUnwrap(first.threads.first)
        try await session.operation("selectModel", ["agentID": thread.id, "model": "unknown"],
                                    revision: thread.revision, ok: false)
        let fresh = try await session.status()
        try await session.operation("selectModel", ["agentID": thread.id, "model": "local",
            "effort": "high", "fastMode": true], revision: fresh.threads.first?.revision)
        let selected = try await session.status()
        XCTAssertEqual(selected.threads.first?.fastMode, true)
        try await session.operation("dispatch", ["role": "conductor", "name": "Test", "text": "task"],
                                    revision: selected.revision, ok: false)
        try await session.operation("dispatch", ["role": "coordinator", "name": "Test", "text": "task",
            "model": "local", "effort": "high", "fastMode": true], revision: selected.revision)
        let dispatched = try await session.status()
        XCTAssertEqual(dispatched.threads.first { $0.role == "coordinator" }?.fastMode, true)
    }
}

private extension ProjectEngine {
    func mobileTestRace(_ request: MobileRequest, session: MobileControlSession) async throws {
        // This actor stays occupied until delegate suspends for worktree creation.
        // Schedule the competing save on that same actor before entering dispatch.
        let edit = Task {
            var ticket = try XCTUnwrap(self.tickets.first)
            ticket.details = "Changed during checkout"
            try self.saveTickets([ticket])
        }
        do {
            _ = try await mobileOperation(request, session: session)
            XCTFail("Dispatched despite the competing edit")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Dispatch changed. Refresh and try again.")
        }
        try await edit.value
    }

    func mobileTestLargeSnapshot() {
        let escaped = String(repeating: "\u{0001}", count: 256)
        for i in 0..<96 {
            let id = "worker-\(i)"
            state.agents[id] = Agent(id: id, name: escaped, path: "/main/" + id, role: .worker)
            tickets.append(Ticket(id: "task-\(i)", title: escaped, assignee: escaped))
        }
    }

    func mobileTestJoin() {
        state.participation = Participation(host: "host", project: "test", machineID: "client", name: "Client")
        multiplayer.status.mode = .joined
        publish()
    }
}

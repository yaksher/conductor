import Foundation
import XCTest
@testable import ConductorCore

/// Exercise both sides of the wire, without launching a service or opening a
/// user's project. Use the same encoding and handler as the socket transport.
private extension HostProjectRPC {
    nonisolated func exchange<Request: Encodable, Reply: Decodable>(_ method: String, _ request: Request) async throws -> Reply {
        try await DaemonRPC.decode(Reply.self, from: handle(method, DaemonRPC.encode(request)))
    }

    nonisolated var testTransport: ProjectTransport {
        ProjectTransport(open: { try await self.exchange("project.open", $0) },
                         call: { try await self.exchange("project.call", $0) },
                         poll: { try await self.exchange("project.events", $0) })
    }
}

private actor EventLog {
    var entries = [ProjectEvent]()
    func collect(_ events: AsyncStream<ProjectEvent>) async {
        for await event in events { entries.append(event) }
    }

    var markers: [String] {
        entries.map {
            switch $0 {
            case .snapshot: "snapshot"
            case .resync: "resync"
            case .reconnecting: "reconnecting"
            case .items(let items): items.first?.text ?? "items"
            case .issue(let message): message
            case .post(let post): post.text
            }
        }
    }
}

final class ProjectRPCTests: XCTestCase {
    private func setup() throws -> (ProjectEngine, TestProvider, ProjectTransport) {
        let fixture = try ProjectFixture()
        let provider = TestProvider()
        let engine = try ProjectEngine(location: fixture.location, sideChatReply: { _ in "Test reply" }, provider: { provider })
        let registry = HostRegistry { location, _, _, _, _ in
            XCTAssertEqual(location.root, engine.location.root)
            XCTAssertEqual(location, ProjectLocation(root: location.root))
            return engine
        }
        let host = HostProjectRPC(registry: registry)
        addTeardownBlock {
            await registry.shutdown()
            withExtendedLifetime(fixture) {}
        }
        return (engine, provider, host.testTransport)
    }

    private func attach(_ engine: ProjectEngine, _ transport: ProjectTransport) async throws -> ProjectClient {
        let client = try await ProjectClient.attach(engine.location, request: .init(root: engine.location.root), transport: transport)
        addTeardownBlock { client.detach() }
        return client
    }

    private func record(_ client: ProjectClient) -> EventLog {
        let log = EventLog()
        let task = Task { await log.collect(client.events) }
        addTeardownBlock { task.cancel() }
        return log
    }

    func testTwoViewsGetTheSameLiveEventsAndDetachIndependently() async throws {
        let (engine, _, transport) = try setup()
        // The listener may not yet have drained the old events when a new
        // attachment is made. They must not overwrite its initial snapshot.
        await engine.issue("before attachment")
        await engine.setProjectPaused(true)
        async let first = attach(engine, transport)
        async let second = attach(engine, transport)
        let (a, b) = try await (first, second)
        XCTAssertTrue(a.initialSnapshot.state.paused)
        XCTAssertTrue(b.initialSnapshot.state.paused)
        let left = record(a), right = record(b)
        try await a.submit("new row")
        try await a.post("new post", tags: ["status"])
        await engine.issue("after attachment")
        let expected = ["new row", "snapshot", "new post", "after attachment"]
        try await eventually { await left.markers == expected }
        try await eventually { await right.markers == expected }

        a.detach()
        try await b.submit("still active")
        try await eventually { await right.markers.suffix(2) == ["still active", "snapshot"] }
        let closed = await left.markers
        XCTAssertEqual(closed, expected)
        let reopened = try await attach(engine, transport)
        XCTAssertEqual(reopened.initialSnapshot.state.conductor.queue.map(\.text), ["new row", "still active"])
        let history = try await reopened.history(Agent.mainID)
        XCTAssertEqual(history.map(\.text), ["new row", "still active"])
    }

    func testHumanChatViewsHaveIndependentPagesAndBodyFreeInvalidations() async throws {
        let (engine, _, wire) = try setup()
        let first = try await attach(engine, wire)
        try await first.hostMultiplayer(name: "Owner", loopbackOnly: true)
        let second = try await attach(engine, wire)
        let initial = try XCTUnwrap(second.initialSnapshot.humanChat)
        let scope = initial.scope
        let left = record(first), right = record(second)
        let channel = try await first.createHumanChatChannel(scope: scope, name: "Design")
        let directory = try await second.humanChatDirectory(scope: scope)
        XCTAssertTrue(directory.channels.contains(channel))
        let id = channel.id
        var saved = [HumanChatMessage]()
        for index in 1...3 {
            let sender = index == 2 ? second : first
            saved.append(try await sender.sendHumanChatMessage(scope: scope, channelID: id, text: "private-body-\(index)"))
        }
        _ = try await second.sendHumanChatMessage(scope: scope, channelID: "general", text: "other channel")
        for log in [left, right] {
            try await eventually {
                await log.entries.contains {
                    guard case .snapshot(let snapshot) = $0 else { return false }
                    return snapshot.humanChat?.revision == initial.revision + 5
                }
            }
            let events = try await DaemonRPC.encode(log.entries)
            XCTAssertFalse(String(decoding: events, as: UTF8.self).contains("private-body"))
        }
        async let newest = first.humanChatMessages(scope: scope, channelID: id, limit: 2)
        let earlier = try await second.humanChatMessages(scope: scope, channelID: id, before: saved[2].sequence, limit: 2)
        let latest = try await newest
        XCTAssertEqual(earlier, Array(saved.prefix(2)))
        XCTAssertEqual(latest, Array(saved.suffix(2)))
        let transcript = try await second.history(Agent.mainID, forUserOnly: true)
        let matches = try await first.search("private-body", agentID: Agent.mainID, forUserOnly: false)
        let board = try await second.posts()
        XCTAssertTrue(transcript.isEmpty && matches.isEmpty && board.isEmpty)
        first.detach()
        second.detach()
        let reopened = try await attach(engine, wire)
        let page = try await reopened.humanChatMessages(scope: scope, channelID: id)
        XCTAssertEqual(page, saved)
        do {
            _ = try await reopened.setHumanChatSharing(scope: scope, channelID: id, enabled: true, confirmed: false)
            XCTFail("Sharing requires confirmation")
        } catch is ConductorError {}
        let shared = try await reopened.setHumanChatSharing(scope: scope, channelID: id, enabled: true, confirmed: true)
        XCTAssertTrue(shared.allowsAgents)
        let published = try await reopened.posts()
        XCTAssertEqual(published.map(\.text), saved.map(\.text))
    }

    func testHumanChatResyncReloadsCurrentScopeAndRejectsStaleCommands() async throws {
        let (engine, _, wire) = try setup()
        let owner = try await attach(engine, wire)
        try await owner.hostMultiplayer(name: "Owner", loopbackOnly: true)
        let (fault, trigger) = AsyncStream<Void>.makeStream()
        let interrupted = ProjectTransport(open: wire.open, call: wire.call, poll: { poll in
            for await _ in fault { throw DaemonTransportError.disconnected }
            return try await wire.poll(poll)
        })
        let view = try await attach(engine, interrupted)
        let log = record(view)
        let stale = try XCTUnwrap(view.initialSnapshot.humanChat?.scope)
        let saved = try await owner.sendHumanChatMessage(scope: stale, channelID: "general", text: "recovered")
        try await owner.disconnectMultiplayer()
        try await owner.hostMultiplayer(name: "Owner", loopbackOnly: true)
        trigger.yield()
        trigger.finish()
        try await eventually { await log.markers.contains("resync") }
        let snapshots = await log.entries.compactMap { event -> HumanChatStatus? in
            guard case .resync(let snapshot) = event else { return nil }
            return snapshot.humanChat
        }
        let scope = try XCTUnwrap(snapshots.last?.scope)
        XCTAssertNotEqual(stale, scope)
        do {
            _ = try await view.sendHumanChatMessage(scope: stale, channelID: "general", text: "stale")
            XCTFail("Old chat scope accepted")
        } catch is ConductorError {}
        do {
            _ = try await view.humanChatMessages(scope: scope, channelID: "general", limit: -1)
            XCTFail("Negative chat limit accepted")
        } catch is ConductorError {}
        let retry = try await view.sendHumanChatMessage(scope: scope, channelID: "general", text: saved.text, id: saved.id)
        XCTAssertEqual(retry, saved)
        let page = try await view.humanChatMessages(scope: scope, channelID: "general")
        XCTAssertEqual(page, [saved])
    }

    func testHistorySearchRepliesQueueBoardAndProjectChangesRoundTrip() async throws {
        let (engine, _, transport) = try setup()
        let client = try await attach(engine, transport)
        try await client.setProjectPaused(true)
        let file = engine.location.root.appendingPathComponent("fixture.txt")
        try await client.submit("visible request", files: [file])
        await engine.record(.init(agentID: "main", kind: .result, text: "internal request"))
        let page = try await client.history("main", forUserOnly: true)
        XCTAssertEqual(page.map(\.text), ["visible request"])
        let original = try XCTUnwrap(page.first)
        XCTAssertEqual(original.files, [file])
        let source = try await client.replySource(original.id, in: "main")
        XCTAssertEqual(source, original)
        try await client.submit("follow up", steer: false, replyingTo: original.id)
        let latest = try await client.history("main", limit: 1)
        let reply = try XCTUnwrap(latest.first)
        XCTAssertEqual(reply.reply?.itemID, original.id)
        let previous = try await client.history("main", before: reply.sequence, limit: 1)
        XCTAssertEqual(previous.first?.text, "internal request")
        let newer = try await client.history("main", after: original.sequence, limit: 1)
        XCTAssertEqual(newer, previous)
        let visible = try await client.history("main", after: original.sequence, limit: 1, forUserOnly: true)
        XCTAssertEqual(visible, [reply])
        let atEnd = try await client.history("main", after: reply.sequence)
        XCTAssertTrue(atEnd.isEmpty)
        let matches = try await client.search("request", agentID: "main", forUserOnly: true)
        XCTAssertEqual(matches, page)
        try await client.removeQueued(reply.id, from: "main")

        let post = try await client.post("wire post", tags: ["#test"])
        let other = try await client.post("another")
        let posts = try await client.posts(before: other.sequence, limit: 1, query: "WIRE")
        XCTAssertEqual(posts, [post])
        XCTAssertEqual(posts.first?.tags, ["test"])
        let initial = client.initialSnapshot.state.settings
        var changed = initial
        changed.maxWorkers = 9
        try await client.configure(changed, replacing: initial)
        let schedule = ProjectSchedule(title: "Later", prompt: "Check", nextRun: .distantFuture)
        try await client.schedule(schedule)
        let saved = try await client.saveTickets([Ticket(id: "wire", title: "Test wire")])
        let snapshot = try await client.snapshot()
        XCTAssertEqual(snapshot.state.settings.maxWorkers, 9)
        XCTAssertEqual(snapshot.state.schedules, [schedule])
        XCTAssertEqual(snapshot.state.conductor.queue.map(\.id), [original.id])
        XCTAssertEqual(snapshot.tickets, saved)
        try await client.removeSchedule(schedule.id)
        _ = try await client.inspect(workspaceID: nil)
        do {
            _ = try await client.history("main", limit: -1)
            XCTFail("Negative page sizes must not trigger unlimited SQLite queries")
        } catch is ConductorError {}
        for limit in [-1, 0, 501, Int.max] {
            do {
                _ = try await client.history("main", after: 0, limit: limit)
                XCTFail("Invalid forward page size accepted")
            } catch is ConductorError {}
        }
    }

    func testReattachmentDuringStreamingReadsLiveTextAndGetsFinalRowWithTheSameIdentity() async throws {
        let (engine, provider, wire) = try setup()
        let first = try await attach(engine, wire)
        try await first.connect()
        try await first.submit("Stream a reply")
        try await eventually { await engine.snapshot().state.conductor.run?.turnID == "turn-0" }
        await engine.handle(.append(thread: "session-main", turn: "turn-0", id: "live", kind: .assistant, text: "Part"),
                            from: provider)
        first.detach()
        let next = try await attach(engine, wire)
        let log = record(next)
        let rows = try await next.history("main", forUserOnly: true)
        let partial = try XCTUnwrap(rows.last)
        XCTAssertTrue(partial.streaming)
        XCTAssertEqual(partial.text, "Part")
        await engine.handle(.append(thread: "session-main", turn: "turn-0", id: "live", kind: .assistant, text: " two"),
                            from: provider)
        try await eventually { await log.markers.contains("Part two") }
        let cursor = try XCTUnwrap(rows.first?.sequence)
        let growing = try await next.history("main", after: cursor, forUserOnly: true)
        XCTAssertEqual(growing.map(\.text), ["Part two"])
        XCTAssertEqual(growing.first?.sequence, partial.sequence)
        XCTAssertEqual(growing.first?.streaming, true)
        await engine.handle(.ended(thread: "session-main", turn: "turn-0", outcome: .success), from: provider)
        try await eventually {
            await log.entries.contains {
                guard case .items(let items) = $0 else { return false }
                return items.contains { $0.id == partial.id && !$0.streaming && $0.text == "Part two" }
            }
        }
        let final = try await next.history("main", forUserOnly: true)
        XCTAssertEqual(final.filter { $0.id == partial.id }.map(\.sequence), [partial.sequence])
        XCTAssertEqual(final.last?.text, "Part two")
        let completed = try await next.history("main", after: cursor, forUserOnly: true)
        XCTAssertEqual(completed, Array(final.dropFirst()))
    }

    func testApprovalLifetimeAndCommandChatIDsSurviveReattachAndRPCIDReuse() async throws {
        let (engine, provider, transport) = try setup()
        let first = try await attach(engine, transport)
        try await first.connect()
        try await first.submit("Review")
        try await eventually { await provider.turns.count == 1 }
        let request = try XCTUnwrap(Approval(id: 9, method: Approval.Kind.command.rawValue,
            params: ["threadId": "session-main", "turnId": "turn-0", "itemId": "i"],
            item: ["id": "i", "command": "git status"]))
        await engine.handle(.approval(request), from: provider)
        let snapshot = try await first.snapshot()
        let pending = try XCTUnwrap(snapshot.approvals.first)
        XCTAssertEqual(pending.request, request)
        let chatID = try await first.askAboutCommand(pending)
        try await eventually { await engine.snapshot().sideChats.first?.messages.count == 2 }
        let before = try await first.snapshot()
        let review = try XCTUnwrap(before.sideChats.first)
        XCTAssertEqual(review.id, chatID)
        XCTAssertEqual(review.approvalID, pending.lifetimeID)
        first.detach()

        let next = try await attach(engine, transport)
        XCTAssertEqual(next.initialSnapshot.approvals, [pending])
        XCTAssertEqual(next.initialSnapshot.sideChats.first?.messages, review.messages)
        let same = try await next.askAboutCommand(pending)
        XCTAssertEqual(same, chatID)
        await engine.handle(.resolved(9), from: provider)
        await engine.handle(.approval(request), from: provider)
        try await next.respond(9, result: ["decision": "accept"], lifetimeID: pending.lifetimeID)
        let decisions = await provider.decisions
        XCTAssertTrue(decisions.isEmpty)
        let replacement = try await next.snapshot()
        XCTAssertTrue(replacement.sideChats.isEmpty)
        let current = try XCTUnwrap(replacement.approvals.first)
        XCTAssertNotEqual(current.lifetimeID, pending.lifetimeID)
        try await next.respond(9, result: request.denial, lifetimeID: current.lifetimeID)
        let decision = await provider.decisions[9]
        XCTAssertEqual(decision, request.denial)
    }

    func testSnapshotOmitsSideReadAccessAndPreservesEphemeralCountsAndAccount() throws {
        let (engine, _, _) = try setup()
        var chat = SideChat(title: "Title", context: "Context", approvalID: UUID(),
                            messages: [.init(isUser: true, text: "Question")], model: .init(model: "test"))
        chat.override = chat.model
        chat.access = SideAccess(engine: engine, id: chat.id, token: UUID())
        chat.checkout = try XCTUnwrap(SideAccess.Checkout(engine.location.root))
        chat.workspaceID = "private-checkout"
        var account = AccountSummary(email: "fixture@example.invalid")
        account.tokens = .loaded([DailyTokens(id: Date(), count: 23)])
        account.windows = [.init(id: .init(bucket: "primary", slot: "1"), used: 42)]
        var snapshot = ProjectSnapshot(connection: .ready, account: account)
        snapshot.sideChats = [chat]
        snapshot.reservedSubagentCount = 2
        snapshot.multiplayer.mode = .hosting
        snapshot.multiplayer.invite = "session-only"
        let data = try DaemonRPC.encode(ProjectEvent.snapshot(snapshot))
        let encoded = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(encoded.contains("private-checkout"))
        XCTAssertFalse(encoded.contains(engine.location.root.path))
        guard case .snapshot(let received) = try DaemonRPC.decode(ProjectEvent.self, from: data) else {
            return XCTFail("Wrong event type")
        }
        let decoded = try XCTUnwrap(received.sideChats.first)
        XCTAssertNil(decoded.checkout)
        XCTAssertNil(decoded.access)
        XCTAssertEqual(decoded.id, chat.id)
        XCTAssertEqual(decoded.model, chat.model)
        XCTAssertFalse(decoded.usesProjectDefault)
        XCTAssertEqual(decoded.messages, chat.messages)
        XCTAssertEqual(received.liveSubagents, 2)
        XCTAssertEqual(received.activeCount, 2)
        XCTAssertEqual(received.account, account)
        XCTAssertEqual(received.multiplayer, snapshot.multiplayer)
    }
}

extension ProjectRPCTests {
    func testQuitSeesOverlappingActionsUntilLastReplyEvenAfterFailure() async throws {
        let (engine, _, _) = try setup()
        let (gate, release) = AsyncStream<Void>.makeStream()
        let client = ProjectClient(location: engine.location, initialSnapshot: .init(), events: engine.events) { request in
            switch request {
            case .hostMultiplayer:
                for await _ in gate {}
                return .ok
            case .post: throw ConductorError("Declined")
            default: return try await request.execute(on: engine)
            }
        }
        let hosting = Task { try await client.hostMultiplayer(name: "Fixture", loopbackOnly: true) }
        defer { release.finish(); hosting.cancel() }
        try await eventually { client.hasPendingActivity }
        do {
            try await client.post("Fail during host setup")
            XCTFail("Expected rejected post")
        } catch is ConductorError {}
        XCTAssertTrue(client.hasPendingActivity)
        release.finish()
        try await hosting.value
        XCTAssertFalse(client.hasPendingActivity)
    }

    func testDroppedReplyReattachesAndReloadsWithoutResendingMutation() async throws {
        let (engine, _, wire) = try setup()
        let (fault, trigger) = AsyncStream<Void>.makeStream()
        let unreliable = ProjectTransport(open: wire.open, call: { call in
            let result = try await wire.call(call)
            if case .submit = call.request {
                trigger.yield()
                trigger.finish()
                throw DaemonTransportError.disconnected // the host already accepted the row
            }
            return result
        }, poll: { poll in
            for await _ in fault { throw DaemonTransportError.disconnected }
            return try await wire.poll(poll)
        })
        let client = try await attach(engine, unreliable)
        let log = record(client)
        do {
            try await client.submit("only once")
            XCTFail("The caller must see the lost acknowledgement")
        } catch DaemonTransportError.disconnected {}
        try await eventually { await log.markers == ["reconnecting", "resync"] }
        let history = try await client.history("main")
        XCTAssertEqual(history.map(\.text), ["only once"])
        guard case .resync(let snapshot) = await log.entries.last else { return XCTFail("No recovery snapshot") }
        XCTAssertEqual(snapshot.state.conductor.queue.map(\.text), ["only once"])
        try await client.post("live again")
        try await eventually { await log.markers.last == "live again" }
    }

    func testRestartRejectsOldGenerationAndRestoresConnection() async throws {
        let (engine, _, wire) = try setup()
        let open = ProjectOpen(root: engine.location.root)
        let stale = ProjectCursor(generation: UUID(), sequence: 42)
        let oldCall = ProjectCall(projectID: engine.location.id, generation: stale.generation, request: .setProjectPaused(true))
        let current = try await wire.open(open)
        do {
            _ = try await wire.call(oldCall)
            XCTFail("A delayed command reached a replacement engine")
        } catch is ConductorError {}
        let (previous, inject) = AsyncStream<ProjectAttachment>.makeStream()
        inject.yield(ProjectAttachment(snapshot: current.snapshot, cursor: stale))
        inject.finish()
        let (restart, proceed) = AsyncStream<Void>.makeStream()
        let simulated = ProjectTransport(open: { request in
            for await old in previous { return old }
            return try await wire.open(request)
        }, call: { call in
            if call.generation == stale.generation, case .connect = call.request {
                proceed.finish()
                return .ok
            }
            return try await wire.call(call)
        }, poll: { poll in
            for await _ in restart {}
            return try await wire.poll(poll)
        })
        let client = try await attach(engine, simulated)
        let log = record(client)
        try await client.connect()
        try await eventually { await log.markers.prefix(2) == ["reconnecting", "resync"] }
        try await eventually { try await client.snapshot().connection == .ready }
        let snapshot = try await client.snapshot()
        XCTAssertFalse(snapshot.state.paused)
        try await client.post("after restart")
        try await eventually { await log.markers.last == "after restart" }
    }

    func testReplayOverflowResyncsAtTheCurrentBoundary() async throws {
        let (engine, _, wire) = try setup()
        let first = try await wire.open(.init(root: engine.location.root))
        for index in 0..<140 { await engine.issue("item \(index)") }
        let end = try await wire.open(.init(root: engine.location.root))
        let id = engine.location.id
        // Wait for the reader to reach the engine's latest event.
        let prior = ProjectCursor(generation: end.cursor.generation, sequence: end.cursor.sequence - 1)
        let last = try await wire.poll(.init(projectID: id, cursor: prior))
        guard case .issue("item 139") = last.events.first else { return XCTFail("Missing last event") }
        let missed = try await wire.poll(.init(projectID: id, cursor: first.cursor))
        XCTAssertEqual(missed.cursor.sequence, end.cursor.sequence)
        XCTAssertEqual(missed.events.count, 1)
        guard case .resync = missed.events.first else { return XCTFail("Missing resync") }
        await engine.issue("next")
        let live = try await wire.poll(.init(projectID: id, cursor: missed.cursor))
        guard case .issue("next") = live.events.first else { return XCTFail("Missing post-resync event") }
    }

    func testIdlePollIsBoundedAndCanBeCancelledWithoutLosingTheNextEvent() async throws {
        let replay = ProjectReplay()
        let cursor = ProjectCursor(generation: UUID(), sequence: 0)
        let empty = try await replay.poll(after: cursor, timeout: .milliseconds(10))
        XCTAssertEqual(empty?.cursor.sequence, 0)
        XCTAssertEqual(empty?.events.count, 0)
        let waiting = Task { try await replay.poll(after: cursor) }
        waiting.cancel()
        do {
            _ = try await waiting.value
            XCTFail("Cancelled waiter returned an event")
        } catch is CancellationError {}
        await replay.append(.issue("event"))
        let next = try await replay.poll(after: cursor)
        XCTAssertEqual(next?.cursor.sequence, 1)
        guard case .issue("event") = next?.events.first else { return XCTFail("Missing next event") }
    }
}

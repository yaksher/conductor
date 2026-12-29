import MetalKit
import XCTest
@testable import ConductorCore
@testable import ConductorMetal

private actor MetalHumanFixture {
    var last: Int64 = 4
    var keys = [UUID]()
    var directories = 0

    func advance(to value: Int64) { last = value }

    func call(_ request: ProjectRPC) throws -> ProjectReply {
        guard case .humanChat(_, let operation) = request else { throw ConductorError("Unexpected call") }
        switch operation {
        case .directory:
            directories += 1
            let channel = HumanChatChannel(id: "general", name: "general", participantIDs: [],
                                           allowsAgents: false, lastSequence: last)
            let other = HumanChatChannel(id: "other", name: "other", participantIDs: [],
                                         allowsAgents: false, lastSequence: 0)
            return .humanChat(.directory(.init(channels: [channel, other], people: [])))
        case let .messages(channel, before, _):
            let end = min(before - 1, last)
            let page = (max(1, end - 1)...end).map { sequence in
                HumanChatMessage(id: UUID(), channelID: channel, senderID: "peer", senderName: "Peer",
                                 text: String(sequence), date: .now, sequence: sequence)
            }
            return .humanChat(.messages(page))
        case let .send(channel, text, id):
            keys.append(id)
            if keys.count == 1 { throw ConductorError("Lost acknowledgement") }
            return .humanChat(.message(.init(id: id, channelID: channel, senderID: "host", senderName: "Owner",
                                             text: text, date: .now, sequence: last)))
        default: throw ConductorError("Unexpected operation")
        }
    }
}

@MainActor final class MetalHumanThreadTests: XCTestCase {
    private func client(_ fixture: MetalHumanFixture) -> ProjectClient {
        ProjectClient(location: ProjectLocation(root: FileManager.default.temporaryDirectory),
                      initialSnapshot: ProjectSnapshot(), events: AsyncStream { $0.finish() },
                      dispatch: { try await fixture.call($0) })
    }

    func testShortPagesOverlapAndGap() async {
        let fixture = MetalHumanFixture()
        let session = MetalHumanConversation(client: client(fixture), scope: "one", id: "general")
        await session.load()
        XCTAssertEqual(session.messages.map(\.sequence), [3, 4])
        XCTAssertTrue(session.hasEarlier)
        await session.load(earlier: true)
        XCTAssertFalse(session.hasEarlier)
        await fixture.advance(to: 5)
        await session.load()
        XCTAssertEqual(session.messages.map(\.sequence), [1, 2, 3, 4, 5])
        await fixture.advance(to: 9)
        await session.load()
        XCTAssertEqual(session.messages.map(\.sequence), [8, 9])
        XCTAssertTrue(session.hasEarlier)
    }

    func testSendRejectsWhitespaceAndCountsUTF8Bytes() async {
        let fixture = MetalHumanFixture()
        let session = MetalHumanConversation(client: client(fixture), scope: "one", id: "general")
        session.draft.text = "  \n"
        await session.send()
        session.draft.text = String(repeating: "é", count: 8193)
        XCTAssertTrue(session.draft.tooLong)
        await session.send()
        let oversizedKeys = await fixture.keys
        XCTAssertTrue(oversizedKeys.isEmpty)
        session.draft.text.removeLast()
        XCTAssertFalse(session.draft.tooLong)
        await session.send()
        session.draft.text = "edited after failed send"
        await session.send()
        let keys = await fixture.keys
        XCTAssertEqual(Set(keys).count, 2)
    }

    func testRetryKeepsDraftAndIdempotencyKey() async {
        let fixture = MetalHumanFixture()
        let session = MetalHumanConversation(client: client(fixture), scope: "one", id: "general")
        session.draft.text = "hello"
        await session.send()
        XCTAssertNotNil(session.actionError)
        XCTAssertEqual(session.draft.text, "hello")
        await session.send()
        let keys = await fixture.keys
        XCTAssertEqual(keys.count, 2)
        XCTAssertEqual(keys.first, keys.last)
        XCTAssertTrue(session.draft.text.isEmpty)
        XCTAssertNil(session.actionError)
    }

    func testReadCursorSurvivesNewConnectionButNotAnotherProject() async throws {
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let fixture = MetalHumanFixture()
        func open(_ project: String) async throws -> MetalHumanConversation {
            let sessions = MetalHumanSessions(client: client(fixture), preferences: prefs)
            var snapshot = ProjectSnapshot()
            snapshot.humanChat = .init(scope: project + ":" + UUID().uuidString, revision: 0,
                                       machineID: "host", isHost: true, canSend: true)
            sessions.update(snapshot)
            let deadline = ContinuousClock.now + .seconds(2)
            while sessions.loading && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            return try XCTUnwrap(sessions.conversation("general"))
        }
        let first = try await open("project")
        first.markRead(4)
        await fixture.advance(to: 6)
        let reopened = try await open("project")
        XCTAssertEqual(reopened.readThrough, 4)
        let other = try await open("other")
        XCTAssertEqual(other.readThrough, 0)
    }

    func testUnreadResyncPeersAndScopeIsolation() async throws {
        let fixture = MetalHumanFixture()
        let model = MetalHumanSessions(client: client(fixture))
        var snapshot = ProjectSnapshot()
        func update(_ scope: String, revision: Int64 = 0, resync: Bool = false) async throws {
            snapshot.humanChat = .init(scope: scope, revision: revision, machineID: "host", isHost: true, canSend: true)
            model.update(snapshot, resync: resync)
            let deadline = ContinuousClock.now + .seconds(2)
            while model.loading && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertFalse(model.loading)
        }
        try await update("one")
        let channel = try XCTUnwrap(model.channels.first)
        let first = try XCTUnwrap(model.conversation(channel.id))
        XCTAssertEqual(model.unread(channel), 4)
        first.markRead(3)
        first.markRead(1)
        XCTAssertEqual(model.unread(channel), 1)
        first.draft.text = "private"
        XCTAssertEqual(model.unsentDraftCount, 1)
        try await update("one", resync: true)
        snapshot.multiplayer.peers = [.init(id: "peer", name: "Peer", connected: true, capacity: 1, active: 0)]
        try await update("one")
        try await update("one", revision: 1)
        XCTAssertTrue(first === model.conversation(channel.id))
        try await update("two")
        let directories = await fixture.directories
        XCTAssertEqual(directories, 5)
        XCTAssertEqual(model.unsentDraftCount, 0)
        XCTAssertFalse(first === model.conversation(channel.id))
        XCTAssertEqual(model.unread(channel), 4)
    }
}

extension MetalHumanThreadTests {
    func testParkedSameScopeRestoresPrimarySplitAndDrafts() async throws {
        _ = NSApplication.shared
        guard let gpu = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let desktop = Desktop()
        let surface = Surface(canvas: try Canvas(gpu))
        desktop.view = surface
        surface.projectName = "Fixture"
        let connection = client(MetalHumanFixture())
        desktop.session = Session(desktop, client: connection)
        let state = surface.human
        func update(_ scope: String) async throws {
            surface.snapshot.humanChat = .init(scope: scope, revision: 0, machineID: "host", isHost: true, canSend: true)
            state.update(surface, client: connection, resync: true)
            let deadline = ContinuousClock.now + .seconds(3)
            while state.directory?.loading == true && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertEqual(state.directory?.loading, false)
        }
        try await update("first")
        desktop.handleHuman(.select("general"))
        desktop.handleHuman(.beside("other"))
        let first = try XCTUnwrap(state.directory?.conversation("general"))
        let second = try XCTUnwrap(state.directory?.conversation("other"))
        first.draft.text = "first draft"
        second.draft.text = "second draft"
        state.park()
        surface.human = MetalHumanChat()
        surface.page = .thread
        surface.human = state
        try await update("first")
        desktop.handleHuman(.select(try XCTUnwrap(state.primary)))
        state.beginFrame(surface)
        XCTAssertEqual(surface.page, .human)
        XCTAssertEqual(state.primary, "general")
        XCTAssertEqual(state.split, "other")
        XCTAssertEqual(state.directory?.conversation("general")?.draft.text, "first draft")
        XCTAssertEqual(state.directory?.conversation("other")?.draft.text, "second draft")
        try await update("different")
        XCTAssertNil(state.primary)
        XCTAssertNil(state.split)
        XCTAssertEqual(state.unsentDraftCount, 0)
    }
}

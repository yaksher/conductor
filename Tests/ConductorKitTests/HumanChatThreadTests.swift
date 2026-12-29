import XCTest
@testable import ConductorCore
@testable import ConductorKit

private actor ChatFixture {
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
            return .humanChat(.directory(.init(channels: [channel], people: [])))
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

@MainActor final class HumanChatThreadTests: XCTestCase {
    private func client(_ fixture: ChatFixture) -> ProjectClient {
        ProjectClient(location: ProjectLocation(root: FileManager.default.temporaryDirectory),
                      initialSnapshot: ProjectSnapshot(), events: AsyncStream { $0.finish() },
                      dispatch: { try await fixture.call($0) })
    }

    func testShortPagesOverlapAndGap() async {
        let fixture = ChatFixture()
        let session = HumanConversation(client: client(fixture), scope: "one", id: "general")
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

    func testRetryKeepsDraftAndIdempotencyKey() async {
        let fixture = ChatFixture()
        let session = HumanConversation(client: client(fixture), scope: "one", id: "general")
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
        let fixture = ChatFixture()
        func open(_ project: String) async throws -> HumanConversation {
            let sessions = HumanChatSessions(client: client(fixture), preferences: prefs)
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
        let fixture = ChatFixture()
        let model = HumanChatSessions(client: client(fixture))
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

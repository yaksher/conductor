import Foundation
import XCTest
@testable import ConductorCore

private extension ProjectEngine {
    func simulateHost() throws -> String {
        state.hostedProject = state.hostedProject ?? UUID().uuidString
        try journal.save(state)
        multiplayer.status.mode = .hosting
        multiplayer.status.name = "Owner"
        return try XCTUnwrap(humanChatStatus?.scope)
    }

    func simulatePeer(_ name: String) -> (String, UUID) {
        let peer = MultiplayerRuntime.machineID(name)
        let link = MultiplayerLink(peerID: name, frames: AsyncThrowingStream { _ in }, send: { _ in }, close: {})
        let connection = MultiplayerChannel(link, outgoing: AsyncStream.makeStream().continuation)
        connection.name = name
        connection.admitted = true
        multiplayer.channels[peer] = connection
        multiplayer.status.peers.append(MultiplayerPeer(id: peer, name: name, connected: true, capacity: 1, active: 0))
        return (peer, connection.id)
    }
}

final class HumanChatTests: XCTestCase {
    private func rejected<T>(_ operation: () async throws -> T) async {
        do {
            _ = try await operation()
            XCTFail("Expected chat request to fail")
        } catch {}
    }

    func testRestartRetryAndPublication() async throws {
        let fixture = try ProjectFixture()
        let uuid = UUID()
        let scope: String
        let channel: String
        let first: HumanChatMessage
        do {
            let engine = try ProjectEngine(location: fixture.location, provider: { TestProvider() })
            scope = try await engine.simulateHost()
            let created = try await engine.createHumanChatChannel(scope: scope, name: "Design")
            XCTAssertFalse(created.allowsAgents)
            channel = created.id
            first = try await engine.sendHumanChatMessage(scope: scope, channelID: channel, text: "one", id: uuid)
            await rejected { try await engine.setHumanChatSharing(scope: scope, channelID: channel, enabled: true, confirmed: false) }
            let empty = try await engine.posts()
            XCTAssertTrue(empty.isEmpty)
            _ = try await engine.setHumanChatSharing(scope: scope, channelID: channel, enabled: true, confirmed: true)
            _ = try await engine.sendHumanChatMessage(scope: scope, channelID: channel, text: "two")
        }
        let engine = try ProjectEngine(location: fixture.location, provider: { TestProvider() })
        let reopened = try await engine.simulateHost()
        await rejected { try await engine.humanChatDirectory(scope: scope) }
        let retry = try await engine.sendHumanChatMessage(scope: reopened, channelID: channel, text: "one", id: uuid)
        XCTAssertEqual(first, retry)
        await rejected { try await engine.sendHumanChatMessage(scope: reopened, channelID: channel, text: "different", id: uuid) }
        _ = try await engine.sendHumanChatMessage(scope: reopened, channelID: channel, text: "three")
        _ = try await engine.setHumanChatSharing(scope: reopened, channelID: channel, enabled: false, confirmed: false)
        let fourth = try await engine.sendHumanChatMessage(scope: reopened, channelID: channel, text: "four")
        _ = try await engine.sendHumanChatMessage(scope: reopened, channelID: "general", text: "hidden")
        let before = try await engine.posts()
        XCTAssertEqual(before.count, 3)
        _ = try await engine.setHumanChatSharing(scope: reopened, channelID: channel, enabled: true, confirmed: true)
        let after = try await engine.posts().sorted { $0.sequence < $1.sequence }
        XCTAssertEqual(after.map(\.text), ["one", "two", "three", "four"])
        XCTAssertEqual(Set(after.map(\.id)).count, 4)
        let page = try await engine.humanChatMessages(scope: reopened, channelID: channel, before: fourth.sequence, limit: 2)
        XCTAssertEqual(page.map(\.text), ["two", "three"])
    }

    func testBatchPublicationPreservesOtherChannelsAndSequencePrivacy() async throws {
        let fixture = try ProjectFixture()
        let engine = try ProjectEngine(location: fixture.location, provider: { TestProvider() })
        let scope = try await engine.simulateHost()
        let second = try await engine.createHumanChatChannel(scope: scope, name: "second")
        for n in 1...61 {
            _ = try await engine.sendHumanChatMessage(scope: scope, channelID: second.id, text: "other")
            let message = try await engine.sendHumanChatMessage(scope: scope, channelID: "general", text: String(n))
            XCTAssertEqual(message.sequence, Int64(n))
        }
        _ = try await engine.setHumanChatSharing(scope: scope, channelID: "general", enabled: true, confirmed: true)
        let posts = try await engine.posts()
        XCTAssertEqual(posts.map(\.text), (1...61).map(String.init))
        _ = try await engine.setHumanChatSharing(scope: scope, channelID: second.id, enabled: true, confirmed: true)
        let remaining = try await engine.posts(query: "other")
        XCTAssertEqual(remaining.count, 61)
    }

    func testAuthenticatedParticipantsOnly() async throws {
        let fixture = try ProjectFixture()
        let engine = try ProjectEngine(location: fixture.location, provider: { TestProvider() })
        let scope = try await engine.simulateHost()
        let (a, alice) = await engine.simulatePeer("Alice")
        let (b, bob) = await engine.simulatePeer("Bob")
        let (c, carol) = await engine.simulatePeer("Carol")
        guard case let .directory(directory) = try await engine.hostHumanChat(.directory, from: a, link: alice)
        else { return XCTFail() }
        let dm = try XCTUnwrap(directory.channels.first { $0.participantIDs.contains(b) })
        let id = UUID()
        let forged = """
        {"send":{"channelID":"\(dm.id)","text":"private","id":"\(id)","senderID":"host","senderName":"Owner"}}
        """
        let request = try JSONDecoder().decode(HumanChatRequest.self, from: Data(forged.utf8))
        await rejected { try await engine.hostHumanChat(request, from: a, link: bob) }
        await rejected { try await engine.hostHumanChat(request, from: a, link: UUID()) }
        guard case let .message(saved) = try await engine.hostHumanChat(request, from: a, link: alice)
        else { return XCTFail() }
        XCTAssertEqual(saved.senderID, a)
        XCTAssertEqual(saved.senderName, "Alice")
        let read = HumanChatRequest.messages(channelID: dm.id, before: .max, limit: 50)
        await rejected { try await engine.hostHumanChat(read, from: c, link: carol) }
        await rejected { try await engine.hostHumanChat(request, from: c, link: carol) }
        await rejected { try await engine.humanChatMessages(scope: scope, channelID: dm.id) }
        await rejected { try await engine.setHumanChatSharing(scope: scope, channelID: dm.id, enabled: true, confirmed: true) }
        let hostDirectory = try await engine.humanChatDirectory(scope: scope)
        let ownDM = try XCTUnwrap(hostDirectory.channels.first { $0.participantIDs.contains(a) })
        await rejected { try await engine.setHumanChatSharing(scope: scope, channelID: ownDM.id, enabled: true, confirmed: true) }
        _ = try await engine.hostHumanChat(request, from: b, link: bob)
        guard case let .messages(rows) = try await engine.hostHumanChat(read, from: b, link: bob) else { return XCTFail() }
        XCTAssertEqual(rows.map(\.senderID), [a, b])
        let board = try await engine.posts()
        XCTAssertTrue(board.isEmpty)
    }
}

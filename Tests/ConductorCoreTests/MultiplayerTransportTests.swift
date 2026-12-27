import CryptoKit
import Foundation
import Network
import XCTest
@testable import ConductorCore

final class MultiplayerTransportTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    private func listen() async throws -> MultiplayerListener {
        try await MultiplayerTransport.host(port: 0, loopbackOnly: true, identityDirectory: root)
    }

    private func join(_ invite: String, as name: String = "one") async throws -> MultiplayerLink {
        try await MultiplayerTransport.join(invite: invite, identityDirectory: root.appending(path: name))
    }

    func testLoopbackFramesAndShutdown() async throws {
        let server = try await listen()
        defer { server.close() }
        let client = try await join(server.invite)
        defer { client.close() }
        var connections = server.connections.makeAsyncIterator()
        guard let peer = try await connections.next() else { return XCTFail("Missing accepted link") }
        var incoming = peer.frames.makeAsyncIterator()
        var outgoing = client.frames.makeAsyncIterator()
        async let sent: Void = client.send(Data(repeating: 23, count: MultiplayerTransport.maxFrame))
        let payload = try await incoming.next()
        try await sent
        XCTAssertEqual(payload, Data(repeating: 23, count: MultiplayerTransport.maxFrame))
        for value in 1...12 { try await peer.send(Data([UInt8(value)])) }
        for value in 1...12 {
            let received = try await outgoing.next()
            XCTAssertEqual(received, Data([UInt8(value)]))
        }
        for count in [0, MultiplayerTransport.maxFrame + 1] {
            do { try await client.send(Data(count: count)); XCTFail("Invalid frame sent") }
            catch { XCTAssertEqual(error as? LinkError, .frame) }
        }
        server.close()
        let end = try await connections.next()
        XCTAssertNil(end)
        do { _ = try await outgoing.next(); XCTFail("Link remained open") }
        catch { XCTAssertEqual(error as? LinkError, .disconnected) }
    }

    func testBadHostPinAndBadInviteNeverReachListener() async throws {
        let server = try await listen()
        defer { server.close() }
        let credential = try MultiplayerInvite(server.invite)
        var accepts = server.connections.makeAsyncIterator()
        for index in [2, 3] {
            var fields = server.invite.components(separatedBy: ".")
            fields[index] = Data(count: 32).base64EncodedString()
            do {
                let link = try await join(fields.joined(separator: "."), as: "bad")
                link.close()
                XCTFail("Accepted invalid credentials")
            } catch {
                XCTAssertEqual(error as? LinkError, .authentication)
                XCTAssertFalse(error.localizedDescription.contains(fields[3]))
            }
        }
        let valid = try await join(server.invite)
        defer { valid.close() }
        let accepted = try await accepts.next()
        let identity = try MultiplayerIdentity.client(in: root.appending(path: "one"))
        let nonce = Data(repeating: 1, count: 32)
        let response = try credential.response(to: nonce, identity: identity)
        XCTAssertEqual(accepted?.peerID, try credential.authenticate(response, challenge: nonce))
        XCTAssertThrowsError(try credential.authenticate(response, challenge: Data(count: 32)))
        var altered = response
        altered[127] ^= 1
        XCTAssertThrowsError(try credential.authenticate(altered, challenge: nonce))
    }

    func testIdentitySurvivesReconnectButInvitesRotate() async throws {
        func connect(_ name: String) async throws -> (String, String, String) {
            let server = try await listen()
            defer { server.close() }
            let link = try await join(server.invite, as: name)
            defer { link.close() }
            var accepts = server.connections.makeAsyncIterator()
            let accepted = try await accepts.next()
            return (link.peerID, try XCTUnwrap(accepted?.peerID), server.invite)
        }
        let first = try await connect("first")
        let again = try await connect("first")
        let other = try await connect("other")
        XCTAssertEqual(first.0, again.0)
        XCTAssertEqual(first.1, again.1)
        XCTAssertNotEqual(other.1, again.1)
        XCTAssertNotEqual(try MultiplayerInvite(first.2).secret, try MultiplayerInvite(again.2).secret)
    }

    func testCancellingReadClosesPeer() async throws {
        let server = try await listen()
        defer { server.close() }
        let client = try await join(server.invite)
        defer { client.close() }
        var connections = server.connections.makeAsyncIterator()
        guard let peer = try await connections.next() else { return XCTFail("Missing accepted link") }
        let task = Task {
            var frames = client.frames.makeAsyncIterator()
            _ = try await frames.next()
        }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        do { try await task.value; XCTFail("Cancelled read succeeded") }
        catch { XCTAssertTrue(error is CancellationError) }
        var frames = peer.frames.makeAsyncIterator()
        do { _ = try await frames.next(); XCTFail("Peer remained open") }
        catch { XCTAssertEqual(error as? LinkError, .disconnected) }
    }

    func testTLSOverUnixSocketRejectsOversizedInboundLengthBeforeReadingBody() async throws {
        // Stand in for the Unix socket created by ssh -L, without an SSH
        // daemon, credentials or external traffic. Only the length is sent.
        let socket = "/tmp/conductor-test-\(UUID()).sock"
        let endpoint = NWEndpoint.unix(path: socket)
        let (parameters, pin) = try MultiplayerIdentity.server(in: root)
        let invite = MultiplayerInvite(port: 2345, pin: pin)
        parameters.requiredLocalEndpoint = endpoint
        let listener = try NWListener(using: parameters)
        defer { listener.cancel(); unlink(socket) }
        let ready = expectation(description: "Unix listener ready")
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.fulfill() }
        }
        let (accepted, output) = AsyncStream<NWConnection>.makeStream()
        listener.newConnectionHandler = { connection in
            output.yield(connection)
            connection.start(queue: .global())
            connection.send(content: Data(count: 32), completion: .idempotent)
            connection.receive(minimumIncompleteLength: 128, maximumLength: 128) { data, _, _, _ in
                guard let data, (try? invite.authenticate(data, challenge: Data(count: 32))) != nil else {
                    return connection.cancel()
                }
                connection.send(content: Data([1, 255, 255, 255, 255]), completion: .idempotent)
            }
        }
        listener.start(queue: .global())
        await fulfillment(of: [ready], timeout: 3)
        let client = try await MultiplayerTransport.connect(invite: invite, to: endpoint, identityDirectory: root)
        defer { client.close() }
        var peers = accepted.makeAsyncIterator()
        let peer = await peers.next()
        defer { peer?.cancel() }
        var frames = client.frames.makeAsyncIterator()
        do { _ = try await frames.next(); XCTFail("Invalid length accepted") }
        catch { XCTAssertEqual(error as? LinkError, .frame) }
    }

    func testListenerLimitsActiveConnections() async throws {
        let server = try await listen()
        defer { server.close() }
        var accepts = server.connections.makeAsyncIterator()
        var links: [MultiplayerLink] = []
        defer { for link in links { link.close() } }
        for _ in 0..<MultiplayerTransport.maxConnections {
            links.append(try await join(server.invite))
            guard let link = try await accepts.next() else { return XCTFail("Missing peer") }
            links.append(link)
        }
        do {
            let extra = try await join(server.invite)
            extra.close()
            XCTFail("Exceeded connection limit")
        } catch { XCTAssertEqual(error as? LinkError, .authentication) }
    }

    func testJoinStartsWithTLSAndCanCancelWhileWaitingForHandshake() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        defer { listener.cancel() }
        let ready = expectation(description: "Loopback listener ready")
        let started = expectation(description: "Client initiated TLS")
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.fulfill() }
        }
        let (accepted, output) = AsyncStream<NWConnection>.makeStream()
        listener.newConnectionHandler = { conn in
            output.yield(conn)
            conn.start(queue: .global())
            conn.receive(minimumIncompleteLength: 1, maximumLength: 1) { data, _, _, _ in
                XCTAssertEqual(data?.first, 0x16) // TLS handshake record
                started.fulfill()
            }
        }
        listener.start(queue: .global())
        await fulfillment(of: [ready], timeout: 3)
        let port = try XCTUnwrap(listener.port).rawValue
        let invite = MultiplayerInvite(port: port, pin: Data(count: 32))
        let attempt = Task { try await join(invite.encoded) }
        await fulfillment(of: [started], timeout: 3)
        attempt.cancel()
        do {
            let link = try await attempt.value
            link.close()
            XCTFail("Cancelled handshake succeeded")
        } catch { XCTAssertTrue(error is CancellationError) }
        output.finish()
        for await peer in accepted { peer.cancel() }
    }

    func testMalformedInviteAndInsecureIdentityAreRejected() throws {
        for invalid in ["", "conductor1.0.A.A", "conductor1.123.abc.def", String(repeating: "x", count: 1024)] {
            XCTAssertThrowsError(try MultiplayerInvite(invalid))
        }
        _ = try MultiplayerIdentity.client(in: root)
        let path = root.appending(path: "client.key").path
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        XCTAssertThrowsError(try MultiplayerIdentity.client(in: root))
    }

    func testSSHArgumentsAreFixedAndDestinationIsValidated() throws {
        func args(_ destination: String) throws -> [String] {
            try MultiplayerSSH.arguments(destination: destination, socket: "/tmp/private/s", port: 2345)
        }
        for invalid in ["", "-oProxyCommand=bad", "-v", "name@-host", "name@host@other", "bad host", "host;echo", "a\nb"] {
            XCTAssertThrowsError(try args(invalid))
        }
        let args = try args("me@host.example")
        XCTAssertEqual(Array(args.suffix(4)), ["-L", "/tmp/private/s:127.0.0.1:2345", "--", "me@host.example"])
        for arg in ["StrictHostKeyChecking=yes", "BatchMode=yes", "-a", "-x", "-N", "ExitOnForwardFailure=yes"] {
            XCTAssertTrue(args.contains(arg))
        }
    }
}

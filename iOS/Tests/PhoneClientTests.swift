import XCTest
@testable import ConductorMobile

@MainActor
final class PhoneClientTests: XCTestCase {
    private final class Fixture: PhoneVault, @unchecked Sendable {
        private let lock = NSLock()
        private var data: Data?
        private var date = Date(timeIntervalSince1970: 12345)
        private var reads = 0
        var readCount: Int { lock.withLock { reads } }
        func read() -> Data? { lock.withLock { reads += 1; return data } }
        private var locked = false
        func setLocked(_ value: Bool) { lock.withLock { locked = value } }
        func write(_ data: Data) throws {
            try lock.withLock {
                guard !locked else { throw PhoneClientError.storage }
                self.data = data
            }
        }
        func clear() throws {
            try lock.withLock {
                guard !locked else { throw PhoneClientError.storage }
                data = nil
            }
        }
        func advance(_ seconds: Double) { lock.withLock { date.addTimeInterval(seconds) } }
        func now() -> Date { lock.withLock { date } }
    }

    private actor Server: PhoneTransport {
        let device = UUID()
        let project = UUID()
        var requests = [URLRequest]()
        var status = 200
        var rotation = 0
        var paused = false
        var blocked = false
        var fault: URLError.Code?
        func fail(_ code: URLError.Code?) { fault = code }
        func respond(_ status: Int) { self.status = status }
        func pause() { paused = true }
        func resume() { paused = false }

        func perform(_ request: URLRequest) async throws -> (Data, URLResponse) {
            requests.append(request)
            if let fault { throw URLError(fault) }
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                                         headerFields: ["Retry-After": "3"]))
            if status != 200 { return (Data(), response) }
            let body: String
            switch url.path {
            case "/pair", "/renew":
                if url.path == "/renew" {
                    rotation += 1
                    blocked = true
                    let limit = ContinuousClock.now + .seconds(5)
                    while paused {
                        guard ContinuousClock.now < limit else { throw URLError(.timedOut) }
                        try await Task.sleep(for: .milliseconds(5))
                    }
                    blocked = false
                }
                body = """
                {"deviceID":"\(device)","token_type":"Bearer","access_token":"a\(rotation)","expires_in":900,
                 "refresh_token":"r\(rotation)","refresh_expires_in":604800}
                """
            case "/terminal":
                blocked = true
                let limit = ContinuousClock.now + .seconds(5)
                while paused {
                    guard ContinuousClock.now < limit else { throw URLError(.timedOut) }
                    try await Task.sleep(for: .milliseconds(5))
                }
                blocked = false
                return (try JSONEncoder().encode(MobileTerminalResponse(sequence: 1)), response)
            case "/projects":
                body = #"{"projects":[{"id":"\#(project)","name":"Test","ready":true}]}"#
            case "/api", "/api/images":
                let request = try JSONDecoder().decode(MobileRequest.self, from: XCTUnwrap(request.httpBody))
                body = #"{"id":"\#(request.id)","ok":true}"#
            default: body = "{}"
            }
            return (Data(body.utf8), response)
        }
    }

    private let vault = Fixture()
    private let server = Server()
    private let markerDirectory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: markerDirectory.path) {
            try FileManager.default.removeItem(at: markerDirectory)
        }
        try super.tearDownWithError()
    }

    private func makeClient() -> PhoneClient {
        PhoneClient(vault: vault, transport: server, removalMarker: PhoneRemovalMarker(directory: markerDirectory),
                    now: { [vault] in vault.now() },
                    cooldown: { [vault] in vault.advance(1) })
    }

    private func paired() async throws -> PhoneClient {
        let client = makeClient()
        try await client.pair(origin: "https://example.invalid", code: "fixture", name: "Test")
        return client
    }

    func testOriginAndTLSConfiguration() throws {
        XCTAssertEqual(try PhoneOrigin("HTTPS://EXAMPLE.invalid:443/").string, "https://example.invalid")
        XCTAssertEqual(try PhoneOrigin("https://[::1]:8443").string, "https://[::1]:8443")
        for value in ["http://host", "https://host/path", "https://host?code=x", "https://host#code=x",
                      "https://a@host", "https://h%6fst", "https://127.1", "https://0x7f000001",
                      "https://host:0", "https://host:65536", "https://host\\@other", "https://host:"] {
            XCTAssertThrowsError(try PhoneOrigin(value), value)
        }
        let config = PhoneTLS.configuration
        XCTAssertNil(config.urlCache)
        XCTAssertNil(config.httpCookieStorage)
        XCTAssertNil(config.urlCredentialStorage)
        XCTAssertFalse(config.httpShouldSetCookies)
        XCTAssertEqual(config.httpCookieAcceptPolicy, .never)
    }

    func testConcurrentReadsShareOneWaitAfterPairAndRenew() async throws {
        let before = vault.now()
        let client = try await paired()
        for round in 0...1 {
            if round == 1 { vault.advance(850) }
            try await withThrowingTaskGroup(of: Void.self) { group in
                for _ in 0..<8 { group.addTask { _ = try await client.projects() } }
                try await group.waitForAll()
            }
            XCTAssertEqual(vault.now().timeIntervalSince(before), round == 0 ? 1 : 852)
        }
        let rotation = await server.rotation
        XCTAssertEqual(rotation, 1)
    }

    func testRevocationInterruptedByRenewalOrUnauthorizedResponse() async throws {
        for interrupted in [true, false] {
            let client = makeClient()
            let app = AppSession(client: client)
            try await app.pair(XCTUnwrap(URL(string: "https://example.invalid")), "fixture", "Test")
            if interrupted {
                vault.advance(850)
                await server.fail(.networkConnectionLost)
            } else {
                await server.fail(nil)
                await server.respond(401)
            }
            do { try await app.revoke(); XCTFail("Revocation was not confirmed") } catch {}
            let path = await server.requests.last?.url?.path
            XCTAssertEqual(path, interrupted ? "/renew" : "/logout")
            XCTAssertNil(vault.read())
            XCTAssertNil(app.connection)
            XCTAssertEqual(app.pairingNotice, "Couldn’t confirm revocation. Revoke this device on the Mac.")
            await server.fail(nil)
        }
    }

    func testRotationAndWireContract() async throws {
        let client = try await paired()
        vault.advance(850)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<12 { group.addTask { try await client.reconnect() } }
            try await group.waitForAll()
        }
        let restored = makeClient()
        let origin = try await restored.restore()
        XCTAssertEqual(origin, "https://example.invalid")
        let projects = try await restored.projects()
        let project = try XCTUnwrap(projects.first)
        var request = MobileRequest(id: UUID().uuidString, action: .send)
        request.images = ["fixture"]
        _ = try await restored.send(request, projectID: project.id)
        try await restored.logout()
        XCTAssertNil(vault.read())
        let requests = await server.requests
        XCTAssertEqual(requests.map { $0.url?.path }, ["/pair", "/renew", "/projects", "/api/images", "/logout"])
        XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "Authorization") },
                       [nil, "Bearer r0", "Bearer a1", "Bearer a1", "Bearer a1"])
        XCTAssertEqual(requests.first { $0.url?.path == "/api/images" }?.value(forHTTPHeaderField: "X-Mobile-Project"), project.id)
        let device = server.device
        var ids = Set<UUID>()
        for item in requests {
            XCTAssertEqual(item.httpMethod, "POST")
            XCTAssertNil(item.url?.query)
            XCTAssertNil(item.value(forHTTPHeaderField: "Cookie"))
            XCTAssertEqual(item.value(forHTTPHeaderField: "Origin"), origin)
            XCTAssertEqual(item.value(forHTTPHeaderField: "X-Mobile-Client"), "ios")
            XCTAssertEqual(item.value(forHTTPHeaderField: "X-Mobile-Device"), item.url?.path == "/pair" ? nil : device.uuidString)
            let id = UUID(uuidString: item.value(forHTTPHeaderField: "X-Request-ID") ?? "")
            XCTAssertTrue(ids.insert(try XCTUnwrap(id)).inserted)
        }
    }

    func testFailedKeychainRemovalInvalidatesAndRetriesBeforeRestore() async throws {
        let client = try await paired()
        vault.setLocked(true)
        do { try await client.disconnect(); XCTFail() }
        catch { XCTAssertEqual(error as? PhoneClientError, .storage) }
        let info = await client.info()
        XCTAssertNil(info)
        XCTAssertNotNil(vault.read())
        do { _ = try await client.restore(); XCTFail() }
        catch { XCTAssertEqual(error as? PhoneClientError, .storage) }
        do { _ = try await client.projects(); XCTFail() }
        catch { XCTAssertEqual(error as? PhoneClientError, .unauthorized) }
        vault.setLocked(false)
        let restored = try await client.restore()
        XCTAssertNil(restored)
        XCTAssertNil(vault.read())
        let count = await server.requests.count
        XCTAssertEqual(count, 1)
    }

    func testPendingRemovalSurvivesRelaunchUntilRestoreCanDelete() async throws {
        let client = try await paired()
        vault.setLocked(true)
        do { try await client.disconnect(); XCTFail() }
        catch { XCTAssertEqual(error as? PhoneClientError, .storage) }
        let marker = PhoneRemovalMarker(directory: markerDirectory)
        XCTAssertTrue(try marker.isPending())
        for _ in 0..<2 {
            let restarted = makeClient()
            do { _ = try await restarted.restore(); XCTFail() }
            catch { XCTAssertEqual(error as? PhoneClientError, .storage) }
            let info = await restarted.info()
            XCTAssertNil(info)
            XCTAssertTrue(try marker.isPending())
        }
        XCTAssertEqual(vault.readCount, 0)
        XCTAssertNotNil(vault.read())
        vault.setLocked(false)
        let restored = try await makeClient().restore()
        XCTAssertNil(restored)
        XCTAssertFalse(try marker.isPending())
        XCTAssertNil(vault.read())
        let nextLaunch = try await makeClient().restore()
        XCTAssertNil(nextLaunch)
        let paths = await server.requests.map { $0.url?.path }
        XCTAssertEqual(paths, ["/pair"])
    }

    func testRelaunchCannotPairBeforePendingRemovalSucceeds() async throws {
        let client = try await paired()
        vault.setLocked(true)
        do { try await client.disconnect(); XCTFail() }
        catch { XCTAssertEqual(error as? PhoneClientError, .storage) }
        let marker = PhoneRemovalMarker(directory: markerDirectory)
        do { _ = try await paired(); XCTFail() }
        catch { XCTAssertEqual(error as? PhoneClientError, .storage) }
        XCTAssertTrue(try marker.isPending())
        let blockedPaths = await server.requests.map { $0.url?.path }
        XCTAssertEqual(blockedPaths, ["/pair"])
        vault.setLocked(false)
        try await makeClient().pair(origin: "https://replacement.invalid", code: "fixture", name: "Replacement")
        XCTAssertFalse(try marker.isPending())
        let restored = try await makeClient().restore()
        XCTAssertEqual(restored, "https://replacement.invalid")
        let paths = await server.requests.map { $0.url?.path }
        XCTAssertEqual(paths, ["/pair", "/pair"])
    }

    func testMarkerWriteFailureStillDeletesWritableCredential() async throws {
        let client = try await paired()
        // Make creation of the marker directory impossible without changing
        // permissions or exhausting the simulator's actual storage.
        let obstruction = URL(fileURLWithPath: markerDirectory.path, isDirectory: false)
        try Data().write(to: obstruction)
        XCTAssertThrowsError(try PhoneRemovalMarker(directory: markerDirectory).begin())
        do { try await client.disconnect() }
        catch { XCTAssertEqual(error as? PhoneClientError, .storage) }
        XCTAssertNil(vault.read())
        let info = await client.info()
        XCTAssertNil(info)
        try FileManager.default.removeItem(at: obstruction)
        let restored = try await makeClient().restore()
        XCTAssertNil(restored)
    }

    func testDisconnectDuringRenewal() async throws {
        let client = try await paired()
        await server.pause()
        vault.advance(900)
        let task = Task { try await client.reconnect() }
        try await waitForPausedRequest()
        try await client.disconnect()
        await server.resume()
        do { try await task.value; XCTFail() } catch is CancellationError {}
        XCTAssertNil(vault.read())
        let info = await client.info()
        XCTAssertNil(info)
    }

    func testLockedAtRotationDoesNotRespendRefresh() async throws {
        let client = try await paired()
        vault.advance(860)
        await server.pause()
        let rotation = Task { try await client.reconnect() }
        try await waitForPausedRequest()
        vault.setLocked(true)
        await server.resume()
        do { try await rotation.value; XCTFail() }
        catch { XCTAssertEqual(error as? PhoneClientError, .storage) }
        for _ in 0..<2 {
            do { try await client.reconnect(); XCTFail() }
            catch { XCTAssertEqual(error as? PhoneClientError, .storage) }
        }
        vault.setLocked(false)
        try await client.reconnect()
        let restored = makeClient()
        _ = try await restored.restore()
        _ = try await restored.projects()
        let requests = await server.requests
        XCTAssertEqual(requests.map { $0.url?.path }, ["/pair", "/renew", "/projects"])
        XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "Authorization"), "Bearer a1")
    }

    func testActiveRotationSurvivesCancelledWaiterAndBackground() async throws {
        let client = try await paired()
        await server.pause()
        vault.advance(850)
        await client.setActive(true)
        try await waitForPausedRequest()
        let waiter = Task { try await client.reconnect() }
        waiter.cancel()
        await client.setActive(false)
        await server.resume()
        try await waiter.value
        try await client.reconnect()
        let count = await server.rotation
        XCTAssertEqual(count, 1)
        vault.advance(604801)
        let restored = try await makeClient().restore()
        XCTAssertNil(restored)
        XCTAssertNil(vault.read())
    }

    private func waitForPausedRequest() async throws {
        let limit = ContinuousClock.now + .seconds(3)
        while await !server.blocked {
            guard ContinuousClock.now < limit else { throw PhoneClientError.offline }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func testLostRenewalIsNeverReplayed() async throws {
        let client = try await paired()
        vault.advance(850)
        await server.fail(.networkConnectionLost)
        for _ in 0..<2 {
            do { try await client.reconnect(); XCTFail() }
            catch { XCTAssertEqual(error as? PhoneClientError, .unauthorized) }
        }
        let restored = try await makeClient().restore()
        XCTAssertNil(restored)
        let requests = await server.requests
        XCTAssertEqual(requests.map { $0.url?.path }, ["/pair", "/renew"])
    }

    func testInterruptedRenewalMarkerCannotRestore() async throws {
        let client = try await paired()
        vault.advance(850)
        await server.pause()
        let rotation = Task { try await client.reconnect() }
        try await waitForPausedRequest()
        let restarted = try await makeClient().restore()
        XCTAssertNil(restarted)
        await server.resume()
        try await rotation.value
    }

    func testOfflineAndRateLimitedRenewalRetainCredential() async throws {
        let client = try await paired()
        vault.advance(850)
        await server.fail(.notConnectedToInternet)
        do { try await client.reconnect(); XCTFail() }
        catch { XCTAssertEqual(error as? PhoneClientError, .offline) }
        await server.fail(nil)
        await server.respond(429)
        do { try await client.reconnect(); XCTFail() }
        catch { XCTAssertEqual(error as? PhoneClientError, .rateLimited(3)) }
        vault.advance(4)
        await server.respond(200)
        try await client.reconnect()
        let rotations = await server.rotation
        XCTAssertEqual(rotations, 1)
    }

    func testRenewalDrainsTerminalResponseBeforeReplacingAccess() async throws {
        let client = try await paired()
        await server.pause()
        let poll = Task { try await client.terminal(.init(action: .poll, sessionID: UUID())) }
        try await waitForPausedRequest()
        vault.advance(850)
        let rotation = Task { try await client.reconnect() }
        let directory = Task { try await client.projects() }
        try await Task.sleep(for: .milliseconds(40))
        let pending = await server.requests
        XCTAssertEqual(pending.map { $0.url?.path }, ["/pair", "/terminal"])
        await server.resume()
        let response = try await poll.value
        XCTAssertEqual(response.sequence, 1)
        try await rotation.value
        _ = try await directory.value
        let requests = await server.requests
        XCTAssertEqual(requests.map { $0.url?.path }, ["/pair", "/terminal", "/renew", "/projects"])
    }

    func testTerminalDenialDoesNotRevokeOrReplay() async throws {
        let client = try await paired()
        await server.respond(403)
        do { _ = try await client.terminal(.init(action: .start, columns: 80, rows: 24)); XCTFail() }
        catch { XCTAssertEqual(error as? PhoneClientError, .rejected(403)) }
        let requests = await server.requests
        XCTAssertEqual(requests.map { $0.url?.path }, ["/pair", "/terminal"])
        XCTAssertNil(requests.last?.value(forHTTPHeaderField: "X-Mobile-Project"))
        XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "Authorization"), "Bearer a0")
        XCTAssertNotNil(vault.read())
    }

    func testEncodedBodySizes() async throws {
        let client = try await paired()
        var request = MobileRequest(id: UUID().uuidString, action: .send)
        request.text = String(repeating: Character(UnicodeScalar(92)), count: 9000)
        do { _ = try await client.send(request, projectID: server.project.uuidString); XCTFail() }
        catch { XCTAssertEqual(error as? PhoneClientError, .rejected(413)) }
        request.text = nil
        request.images = [String(repeating: "/", count: 4096)]
        _ = try await client.send(request, projectID: server.project.uuidString)
        let requests = await server.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertLessThan(try XCTUnwrap(requests.last?.httpBody?.count), 5000)
    }

    func testCooldownAndNoMutationReplay() async throws {
        let client = try await paired()
        let request = MobileRequest(id: UUID().uuidString, action: .approve)
        await server.respond(429)
        for _ in 0..<2 {
            do { _ = try await client.send(request, projectID: server.project.uuidString); XCTFail() }
            catch { XCTAssertEqual(error as? PhoneClientError, .rateLimited(3)) }
        }
        vault.advance(4)
        await server.respond(403)
        do { _ = try await client.projects(); XCTFail() }
        catch { XCTAssertEqual(error as? PhoneClientError, .rejected(403)) }
        XCTAssertNotNil(vault.read())
        await server.respond(401)
        do { _ = try await client.send(request, projectID: server.project.uuidString); XCTFail() }
        catch { XCTAssertEqual(error as? PhoneClientError, .unauthorized) }
        XCTAssertNil(vault.read())
        let requests = await server.requests
        XCTAssertEqual(requests.map { $0.url?.path }, ["/pair", "/api", "/projects", "/api"])
    }
}

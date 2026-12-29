import Foundation
import XCTest
@testable import ConductorCore

@MainActor
final class MobileTokenTests: XCTestCase {
    private final class Authority: MobileAuthority, MobileTerminalGrant, @unchecked Sendable {
        let project = UUID()
        private let lock = NSLock()
        private var active = true
        var valid: Bool { lock.withLock { active } }
        func invalidate() { lock.withLock { active = false } }
        @MainActor var duringCheck: (() async -> Void)?
        func canPair() async -> Bool {
            await duringCheck?()
            return valid
        }
        func handle(_ data: Data) async -> Data {
            await duringCheck?()
            return data
        }
        func projects() async -> Data { Data("{}".utf8) }
        func handle(_ data: Data, project: UUID, imageSubmission: Bool) async -> Data {
            self.project == project ? data : Data()
        }
    }

    private struct Grant: Decodable {
        let deviceID: UUID
        let token_type, access_token, refresh_token: String
        let expires_in, refresh_expires_in: Int
    }

    private var instant = ContinuousClock.now
    private var date = Date()
    private lazy var limiter = MobileTokenLimiter(now: { [unowned self] in self.instant })
    private lazy var sessions = MobileSessions(now: { [unowned self] in self.date }, limiter: limiter, makeSession: nil)
    private let authority = Authority()

    private func request(_ path: String, _ token: String? = nil, _ id: UUID? = nil,
                         body: String = "{}", native: Bool = true) -> MobileHTTPRequest {
        var headers = ["x-request-id": UUID().uuidString]
        if native { headers["x-mobile-client"] = "ios" }
        if let token { headers[native ? "authorization" : "cookie"] = native ? "Bearer " + token : token }
        if let id { headers["x-mobile-device"] = id.uuidString }
        if path.hasPrefix("/api") { headers["x-mobile-project"] = authority.project.uuidString }
        return MobileHTTPRequest(method: "POST", path: path, headers: headers, body: Data(body.utf8))
    }

    private func pair(native: Bool = true) async throws -> MobileHTTPResponse {
        let challenge = try sessions.issuePairing(for: authority)
        return try await sessions.respond(request("/pair", body: #"{"name":"Fixture","code":"\#(challenge.code)"}"#,
                                                  native: native))
    }

    private func reject(_ req: MobileHTTPRequest, _ error: MobileHTTPError, on other: MobileSessions? = nil,
                        line: UInt = #line) async {
        do {
            _ = try await (other ?? sessions).respond(req)
            XCTFail("Unexpected success", line: line)
        } catch let failure {
            XCTAssertEqual(failure as? MobileHTTPError, error, line: line)
        }
    }

    func testRotationAndReuseRevokesDescendants() async throws {
        let response = try await pair()
        XCTAssertNil(response.setCookie)
        XCTAssertNil(response.setRefreshCookie)
        let original = try JSONDecoder().decode(Grant.self, from: response.body)
        XCTAssertEqual(original.token_type, "Bearer")
        XCTAssertEqual(original.expires_in, 900)
        XCTAssertEqual(original.refresh_expires_in, 604800)
        XCTAssertEqual(Data(base64Encoded: original.access_token)?.count, 32)
        XCTAssertNotEqual(original.access_token, original.refresh_token)
        let id = original.deviceID
        let reuse = request("/renew", original.refresh_token, id)
        var latest = original
        for _ in 0..<2 {
            instant += .seconds(1)
            let next = try await sessions.respond(request("/renew", latest.refresh_token, id))
            let rotated = try JSONDecoder().decode(Grant.self, from: next.body)
            XCTAssertEqual(rotated.deviceID, id)
            XCTAssertNotEqual(latest.access_token, rotated.access_token)
            XCTAssertNotEqual(latest.refresh_token, rotated.refresh_token)
            latest = rotated
        }
        instant += .seconds(1)
        await reject(request("/api", original.access_token, id), .unauthorized)
        await reject(request("/projects", latest.access_token, id), .limited)
        instant += .seconds(1)
        _ = try await sessions.respond(request("/projects", latest.access_token, id))
        instant += .seconds(1)
        await reject(reuse, .unauthorized)
        XCTAssertTrue(sessions.devices.isEmpty)
        XCTAssertFalse(authority.valid)
        instant += .seconds(1)
        await reject(request("/renew", latest.refresh_token, id), .unauthorized)
    }

    func testPollingReplayIDsAreScopedToAccessEpoch() async throws {
        var grant = try JSONDecoder().decode(Grant.self, from: await pair().body)
        let ids = (0..<256).map { _ in UUID().uuidString }
        for _ in 0..<3 {
            instant += .seconds(1)
            for id in ids {
                var headers = request("/projects", grant.access_token, grant.deviceID).headers
                headers["x-request-id"] = id
                let poll = MobileHTTPRequest(method: "POST", path: "/projects", headers: headers, body: Data("{}".utf8))
                _ = try await sessions.respond(poll)
                await reject(poll, .replay)
            }
            instant += .seconds(890)
            let old = grant
            let next = try await sessions.respond(request("/renew", old.refresh_token, old.deviceID))
            grant = try JSONDecoder().decode(Grant.self, from: next.body)
            instant += .seconds(1)
            await reject(request("/projects", old.access_token, old.deviceID), .unauthorized)
        }
    }

    func testSharedBudgetAndAuthenticatedImagePreflight() async throws {
        let grant = try JSONDecoder().decode(Grant.self, from: await pair().body)
        let other = MobileSessions(limiter: limiter, makeSession: nil)
        let invalid = request("/api/images", "invalid", grant.deviceID)
        var valid = request("/api/images", grant.access_token, grant.deviceID)
        let read = request("/projects", grant.access_token, grant.deviceID)
        instant += .milliseconds(999)
        for req in [valid, invalid] {
            XCTAssertThrowsError(try sessions.authorizeImages(req)) { XCTAssertEqual($0 as? MobileHTTPError, .limited) }
        }
        await reject(read, .limited)
        await reject(request("/pair", native: false), .limited, on: other)
        instant += .milliseconds(1)
        _ = try await sessions.respond(read)
        valid.imageAdmission = try sessions.authorizeImages(valid)
        XCTAssertThrowsError(try sessions.authorizeImages(invalid)) { XCTAssertEqual($0 as? MobileHTTPError, .unauthorized) }
        await reject(read, .limited)
        // A body already admitted is unaffected by another client's cooldown.
        _ = try await sessions.respond(valid)
        await reject(valid, .replay)
        await reject(request("/renew", grant.refresh_token, grant.deviceID), .limited)
        instant += .seconds(1)
        var pending = request("/api/images", grant.access_token, grant.deviceID)
        pending.imageAdmission = try sessions.authorizeImages(pending)
        _ = try await sessions.respond(request("/renew", grant.refresh_token, grant.deviceID))
        await reject(pending, .unauthorized)
        await reject(request("/session", native: false), .limited, on: other)
    }

    func testExactReplayWhileHostValidationSuspends() async throws {
        let grant = try JSONDecoder().decode(Grant.self, from: await pair().body)
        let renewal = request("/renew", grant.refresh_token, grant.deviceID)
        instant += .seconds(1)
        authority.duringCheck = { [unowned self] in
            self.authority.duringCheck = nil
            self.instant += .seconds(1)
            await self.reject(renewal, .unauthorized)
        }
        await reject(renewal, .unauthorized)
        XCTAssertTrue(sessions.devices.isEmpty)
        XCTAssertFalse(authority.valid)
    }

    func testContinuousExpiryAndClientBinding() async throws {
        let grant = try JSONDecoder().decode(Grant.self, from: await pair().body)
        let id = grant.deviceID
        instant += .seconds(1)
        await reject(request("/api", MobileHTTPResponse.cookie + "=" + grant.access_token, id, native: false), .unauthorized)
        instant += .seconds(1)
        await reject(request("/api", grant.refresh_token, id), .unauthorized)
        instant += .seconds(1)
        await reject(request("/renew", grant.access_token, id), .unauthorized)
        date -= 10000
        instant += .seconds(897)
        await reject(request("/projects", grant.access_token, id), .unauthorized)
        XCTAssertEqual(sessions.devices.count, 1)
        instant += .seconds(604800 - 900)
        await reject(request("/renew", grant.refresh_token, id), .unauthorized)
        XCTAssertTrue(sessions.devices.isEmpty)
    }

    func testTerminalRequiresNativeGrantAndSurvivesOnlyValidRotation() async throws {
        let grant = try JSONDecoder().decode(Grant.self, from: await pair().body)
        let id = grant.deviceID
        instant += .seconds(1)
        XCTAssertTrue(try XCTUnwrap(sessions.devices.first).isNative)
        XCTAssertFalse(try XCTUnwrap(sessions.devices.first).allowsTerminal)
        await reject(request("/terminal", grant.access_token, id), .forbidden)
        let terminal = Authority()
        try sessions.setTerminal(true, for: id) { terminal }
        XCTAssertTrue(try XCTUnwrap(sessions.devices.first).allowsTerminal)
        let command = request("/terminal", grant.access_token, id)
        _ = try await sessions.respond(command)
        await reject(command, .replay)
        instant += .seconds(1)
        let renewal = request("/renew", grant.refresh_token, id)
        let rotated = try JSONDecoder().decode(Grant.self, from: await sessions.respond(renewal).body)
        instant += .seconds(1)
        _ = try await sessions.respond(request("/terminal", rotated.access_token, id))
        XCTAssertTrue(terminal.valid)
        instant += .seconds(1)
        await reject(renewal, .unauthorized)
        XCTAssertFalse(terminal.valid)
        XCTAssertThrowsError(try sessions.setTerminal(true, for: id))
    }

    func testIndependentEditionsRevokeAndExpireRealNativeShells() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        // The two management processes each own a limiter and session store.
        let metal = MobileSessions(limiter: MobileTokenLimiter(now: { [unowned self] in self.instant }), makeSession: nil)
        defer { sessions.stop(); metal.stop() }
        let desktopGrant = try JSONDecoder().decode(Grant.self, from: await pair().body)
        let challenge = try metal.issuePairing(for: Authority(), duration: .twelveHours)
        let response = try await metal.respond(request("/pair", body: #"{"name":"Fixture","code":"\#(challenge.code)"}"#))
        let metalGrant = try JSONDecoder().decode(Grant.self, from: response.body)
        instant += .seconds(1)
        await reject(request("/projects", desktopGrant.access_token, desktopGrant.deviceID), .unauthorized, on: metal)
        await reject(request("/projects", metalGrant.access_token, metalGrant.deviceID), .unauthorized)
        XCTAssertThrowsError(try sessions.setTerminal(true, for: metalGrant.deviceID))

        func startShell(_ store: MobileSessions, _ grant: Grant, _ directory: String) async throws -> Int32 {
            let root = home.appending(path: directory)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            func call(_ action: MobileTerminalRequest) async throws -> MobileTerminalResponse {
                let body = String(decoding: try JSONEncoder().encode(action), as: UTF8.self)
                let req = request("/terminal", grant.access_token, grant.deviceID, body: body)
                let result = try await store.respond(req)
                let state = try JSONDecoder().decode(MobileTerminalResponse.self, from: result.body)
                XCTAssertNil(state.error)
                XCTAssertFalse(state.closed)
                return state
            }
            await reject(request("/terminal", grant.access_token, grant.deviceID), .forbidden, on: store)
            try store.setTerminal(true, for: grant.deviceID) { MobileTerminalSession(home: root) }
            let start = try await call(.init(action: .start, columns: 80, rows: 24))
            let command = "tty; pwd; echo $HOME; [[ -t 0 && . -ef $HOME ]] && echo $$ > shell.pid\n"
            var state = try await call(.init(action: .input, sessionID: start.sessionID, sequence: start.sequence,
                                              offset: start.offset, input: Data(command.utf8)))
            var output = state.output
            let file = root.appending(path: "shell.pid")
            for _ in 0..<150 {
                if let value = try? String(contentsOf: file), let pid = Int32(value.trimmingCharacters(in: .whitespacesAndNewlines)),
                   pid > 1, kill(pid, 0) == 0 { return pid }
                try await Task.sleep(for: .milliseconds(20))
                state = try await call(.init(action: .poll, sessionID: state.sessionID,
                                             sequence: state.sequence, offset: state.offset))
                output.append(state.output)
            }
            XCTFail("No interactive shell in the disposable home: " + String(decoding: output, as: UTF8.self))
            throw ConductorError("No interactive shell in the disposable home")
        }

        func checkReaped(_ pid: Int32) async throws {
            for _ in 0..<150 where kill(pid, 0) == 0 { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertEqual(kill(pid, 0), -1)
            XCTAssertEqual(errno, ESRCH)
        }

        instant += .seconds(1)
        let first = try await startShell(sessions, desktopGrant, "Standard")
        let second = try await startShell(metal, metalGrant, "Metal")
        XCTAssertNotEqual(first, second)
        sessions.revoke(desktopGrant.deviceID)
        try await checkReaped(first)
        XCTAssertEqual(kill(second, 0), 0)
        XCTAssertTrue(try XCTUnwrap(metal.devices.first).allowsTerminal)
        instant += .seconds(12 * 3600)
        XCTAssertTrue(metal.devices.isEmpty)
        try await checkReaped(second)
    }

    func testTerminalRevocationWhileHandlingRequestAndExpiry() async throws {
        let grant = try JSONDecoder().decode(Grant.self, from: await pair().body)
        let id = grant.deviceID
        let terminal = Authority()
        try sessions.setTerminal(true, for: id) { terminal }
        instant += .seconds(1)
        terminal.duringCheck = { [unowned self] in
            do { try self.sessions.setTerminal(false, for: id) }
            catch { XCTFail("Revocation failed") }
        }
        await reject(request("/terminal", grant.access_token, id), .forbidden)
        XCTAssertFalse(terminal.valid)
        XCTAssertFalse(try XCTUnwrap(sessions.devices.first).allowsTerminal)
        let replacement = Authority()
        try sessions.setTerminal(true, for: id) { replacement }
        instant += .seconds(604800)
        XCTAssertTrue(sessions.devices.isEmpty)
        XCTAssertFalse(replacement.valid)
    }

    func testTerminalTeardownOnSessionEnd() async throws {
        enum End: CaseIterable { case logout, revoke, stop, hostLost }
        for reason in End.allCases {
            instant += .seconds(1)
            let host = Authority()
            let code = try sessions.issuePairing(for: host).code
            let response = try await sessions.respond(request("/pair", body: #"{"name":"Fixture","code":"\#(code)"}"#))
            let grant = try JSONDecoder().decode(Grant.self, from: response.body)
            let terminal = Authority()
            try sessions.setTerminal(true, for: grant.deviceID) { terminal }
            instant += .seconds(1)
            switch reason {
            case .logout: _ = try await sessions.respond(request("/logout", grant.access_token, grant.deviceID))
            case .revoke: sessions.revoke(grant.deviceID)
            case .stop: sessions.stop()
            case .hostLost: host.invalidate()
            }
            XCTAssertTrue(sessions.devices.isEmpty)
            XCTAssertFalse(terminal.valid)
        }
    }

    func testWebCannotEnableOrUseTerminalEvenWithoutHTTPValidation() async throws {
        let response = try await pair(native: false)
        let device = try XCTUnwrap(sessions.devices.first)
        XCTAssertFalse(device.isNative)
        XCTAssertThrowsError(try sessions.setTerminal(true, for: device.id) { Authority() })
        let cookie = String(try XCTUnwrap(response.setCookie).prefix { $0 != ";" })
        instant += .seconds(1)
        await reject(request("/terminal", cookie, device.id, native: false), .forbidden)
    }

    func testRefreshOnlyBootstrapRevokesOnlySpentWebFamily() async throws {
        for includeID in [true, false] {
            let store = MobileSessions(limiter: MobileTokenLimiter(now: { [unowned self] in self.instant }), makeSession: nil)
            defer { store.stop() }
            func webPair(_ host: Authority) async throws -> (UUID, String) {
                let code = try store.issuePairing(for: host).code
                let reply = try await store.respond(request("/pair", body: #"{"name":"Web","code":"\#(code)"}"#, native: false))
                let cookie = String(try XCTUnwrap(reply.setRefreshCookie).prefix { $0 != ";" })
                instant += .seconds(1)
                let info = try await store.respond(request("/session", cookie, native: false))
                let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: info.body) as? [String: Any])
                instant += .seconds(1)
                return (try XCTUnwrap(UUID(uuidString: fields["deviceID"] as? String ?? "")), cookie)
            }
            let first = Authority(), peer = Authority()
            let (id, stale) = try await webPair(first)
            let (otherID, _) = try await webPair(peer)
            let rotation = try await store.respond(request("/renew", stale, id, native: false))
            let access = String(try XCTUnwrap(rotation.setCookie).prefix { $0 != ";" })
            let replay = request("/session", stale, includeID ? id : nil, native: false)
            await reject(replay, .limited, on: store)
            XCTAssertTrue(first.valid)
            instant += .seconds(1)
            // Access-only traffic ignores accompanying stale refresh cookies.
            _ = try await store.respond(request("/session", access + "; " + stale, id, native: false))
            XCTAssertTrue(first.valid)
            await reject(replay, .unauthorized, on: store)
            XCTAssertFalse(first.valid)
            XCTAssertTrue(peer.valid)
            XCTAssertEqual(store.devices.map(\.id), [otherID])
        }
    }

    func testBootstrapDuringWebRotationHonorsGateThenRevokes() async throws {
        let web = try await pair(native: false)
        let id = try XCTUnwrap(sessions.devices.first?.id)
        let cookie = String(try XCTUnwrap(web.setRefreshCookie).prefix { $0 != ";" })
        instant += .seconds(1)
        let bootstrap = request("/session", cookie, native: false)
        authority.duringCheck = { [unowned self] in
            self.authority.duringCheck = nil
            self.instant += .milliseconds(999)
            await self.reject(bootstrap, .limited)
            XCTAssertTrue(self.authority.valid)
            self.instant += .milliseconds(1)
            await self.reject(bootstrap, .unauthorized)
        }
        await reject(request("/renew", cookie, id, native: false), .unauthorized)
        XCTAssertTrue(sessions.devices.isEmpty)
        XCTAssertFalse(authority.valid)
    }

    func testForgetClearsOnlyBrowserCookiesWithoutRevokingOrProbing() async throws {
        let web = try await pair(native: false)
        let id = try XCTUnwrap(sessions.devices.first?.id)
        let result = try await sessions.respond(request("/forget", nil, id, native: false))
        XCTAssertTrue(result.setCookie?.hasSuffix("Max-Age=0") == true)
        XCTAssertTrue(result.setRefreshCookie?.hasSuffix("Max-Age=0") == true)
        instant += .seconds(1)
        let access = String(try XCTUnwrap(web.setCookie).prefix { $0 != ";" })
        _ = try await sessions.respond(request("/projects", access, id, native: false))
        XCTAssertTrue(authority.valid)
        await reject(request("/forget", nil, id), .missing)
    }

    func testWebRenewalKeepsSecretsOutOfJSON() async throws {
        let pair = try await pair(native: false)
        let access = try XCTUnwrap(pair.setCookie)
        let refresh = try XCTUnwrap(pair.setRefreshCookie)
        for cookie in [access, refresh] {
            XCTAssertTrue(cookie.contains("Secure; HttpOnly; SameSite=Strict"))
        }
        let id = try XCTUnwrap(sessions.devices.first?.id)
        let cookie = String(refresh.prefix { $0 != ";" })
        instant += .seconds(900)
        let info = try await sessions.respond(request("/session", cookie, native: false))
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: info.body) as? [String: Any])
        XCTAssertEqual(fields["expires_in"] as? Int, 0)
        await reject(request("/renew", cookie, id, native: false), .limited)
        instant += .seconds(1)
        let renewed = try await sessions.respond(request("/renew", cookie, id, native: false))
        XCTAssertNotEqual(renewed.setCookie, access)
        XCTAssertNotEqual(renewed.setRefreshCookie, refresh)
        for response in [pair, info, renewed] {
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
            XCTAssertEqual(Set(json.keys), ["deviceID", "durationHours", "expiresAt", "expires_in"])
        }
        instant += .seconds(1)
        await reject(request("/renew", cookie, id, native: false), .unauthorized)
        XCTAssertTrue(sessions.devices.isEmpty)
    }
}

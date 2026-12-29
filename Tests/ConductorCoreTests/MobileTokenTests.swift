import Foundation
import XCTest
@testable import ConductorCore

@MainActor
final class MobileTokenTests: XCTestCase {
    private final class Authority: MobileAuthority, @unchecked Sendable {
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
        let valid = request("/api/images", grant.access_token, grant.deviceID)
        try sessions.authorizeImages(valid)
        _ = try await sessions.respond(valid)
        await reject(valid, .replay)
        await reject(request("/pair", native: false), .limited, on: other)
        date += 5000
        instant += .milliseconds(999)
        XCTAssertThrowsError(try sessions.authorizeImages(invalid)) { XCTAssertEqual($0 as? MobileHTTPError, .limited) }
        instant += .milliseconds(1)
        XCTAssertThrowsError(try sessions.authorizeImages(invalid)) { XCTAssertEqual($0 as? MobileHTTPError, .unauthorized) }
        await reject(request("/renew", grant.refresh_token, grant.deviceID), .limited)
        instant += .seconds(1)
        _ = try await sessions.respond(request("/renew", grant.refresh_token, grant.deviceID))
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

import Darwin
import Foundation
import Security
import XCTest
@testable import ConductorCore

final class MobileServerTests: XCTestCase {
    func testOnlyCanonicalHTTPSOrigins() throws {
        XCTAssertEqual(try MobileOrigin("HTTPS://MAC.Example:443/").value, "https://mac.example")
        XCTAssertEqual(try MobileOrigin("https://[::1]:9090").authority, "[::1]:9090")
        XCTAssertEqual(try MobileOrigin("https://192.0.2.1").port, 443)
        for bad in ["http://mac.example", "https://", "https://user@host", "https://host/path",
                    "https://host?", "https://host/#", "https://host:0", "https://host:65536",
                    "https://host:abc", "https://%68ost", "https://host..example", "https://host.",
                    "https://127.1", "https://2130706433", "https://host\r\nHost: bad"] {
            XCTAssertThrowsError(try MobileOrigin(bad), bad)
        }
    }

    @MainActor
    func testOfflineTLSChecksTrustAndExactDNSOrIPAddress() throws {
        // Create a short-lived, private fixture. Never import it into a Keychain
        // or change system trust, and never start a public listener.
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appending(path: "fixture.cnf")
        try """
        [req]
        distinguished_name = name
        prompt = no
        x509_extensions = server
        [name]
        CN = mac.example
        [server]
        subjectAltName = DNS:mac.example,IP:192.0.2.1,IP:2001:db8::1
        extendedKeyUsage = serverAuth
        """.write(to: config, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/openssl")
        process.environment = ["HOME": root.path]
        process.arguments = ["req", "-x509", "-nodes", "-newkey", "rsa:2048", "-sha256", "-days", "1",
                             "-config", config.path, "-keyout", "/dev/null", "-outform", "DER"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let certificate = try XCTUnwrap(SecCertificateCreateWithData(nil, data as CFData))
        for host in ["mac.example", "192.0.2.1", "[2001:db8::1]", "other.example", "192.0.2.2", "[2001:db8::2]"] {
            let origin = try MobileOrigin("https://" + host + ":8443")
            let trust = try MobileServer.tlsTrust(certificate, origin: origin)
            XCTAssertFalse(SecTrustEvaluateWithError(trust, nil))
            XCTAssertEqual(SecTrustSetAnchorCertificates(trust, [certificate] as CFArray), errSecSuccess)
            XCTAssertEqual(SecTrustSetAnchorCertificatesOnly(trust, true), errSecSuccess)
            XCTAssertEqual(SecTrustEvaluateWithError(trust, nil), ["mac.example", "192.0.2.1", "[2001:db8::1]"].contains(host), host)
        }
    }

    private var deviceID = UUID()
    private var projectID = UUID()

    private func raw(_ path: String = "/api", body: String = "{}", cookie: String? = nil,
                     id: UUID = UUID()) -> String {
        var lines = ["POST \(path) HTTP/1.1", "Host: mac.example", "Origin: https://mac.example",
                     "X-Forwarded-Proto: https", "Content-Type: application/json",
                     "X-Request-ID: \(id)", "Content-Length: \(body.utf8.count)"]
        if path != "/pair" && path != "/session" { lines.append("X-Mobile-Device: \(deviceID)") }
        if path == "/api" || path == "/api/images" { lines.append("X-Mobile-Project: \(projectID)") }
        if let cookie { lines.append("Cookie: \(cookie)") }
        return lines.joined(separator: "\r\n") + "\r\n\r\n" + body
    }

    private func parse(_ string: String) throws -> MobileHTTPRequest {
        var reader = MobileHTTPRequest.Reader()
        let request = try reader.append(Data(string.utf8))
        return try XCTUnwrap(request)
    }

    func testNoCredentialsInQueryOrFragment() throws {
        let code = "0123456789ABCDEFGHJKMNPQRS"
        func get(_ path: String) throws -> MobileHTTPRequest {
            try parse("GET \(path) HTTP/1.1\r\nHost: mac.example\r\n\r\n")
        }
        XCTAssertThrowsError(try get("/?code=" + code))
        XCTAssertThrowsError(try get("/#code=" + code))
        for bad in ["/?code=", "/?code=" + code + "0", "/?code=" + code + "&x=1",
                    "/app.js?code=" + code, "/?other=" + code, "/?code=" + String(repeating: "I", count: 26)] {
            XCTAssertThrowsError(try get(bad))
        }
        XCTAssertThrowsError(try parse(raw("/?code=" + code)))
    }

    func testBoundedSingleRequestFraming() throws {
        var reader = MobileHTTPRequest.Reader()
        let input = Data(raw(body: "{\"text\":\"こんにちは\"}").utf8)
        for byte in input.dropLast() {
            XCTAssertNil(try reader.append(Data([byte])))
        }
        XCTAssertEqual(try reader.append(input.suffix(1))?.path, "/api")
        for bad in ["Host: second", "Transfer-Encoding: chunked", "Content-Encoding: gzip",
                    " content-type: text/html", "Content-Length: 2", "Host : second", "Bad\nValue: hi"] {
            let request = raw().replacingOccurrences(of: "Host:", with: "\(bad)\r\nHost:")
            var parser = MobileHTTPRequest.Reader()
            XCTAssertThrowsError(try parser.append(Data(request.utf8)))
        }
        for request in [raw() + raw(), raw("/api?data=foo"), String(repeating: "H", count: 8192),
                        raw().replacingOccurrences(of: "Length: 2", with: "Length: 16385")] {
            var parser = MobileHTTPRequest.Reader()
            XCTAssertThrowsError(try parser.append(Data(request.utf8)))
        }
    }

    func testOriginAndCSRFChecks() throws {
        let origin = try MobileOrigin("https://mac.example")
        XCTAssertNoThrow(try parse(raw()).validate(origin: origin, proxy: true))
        for invalid in ["Host: attacker.example", "Origin: null", "Origin: http://mac.example",
                        "Origin: https://mac.example.attacker.example", "X-Forwarded-Proto: http",
                        "Content-Type: text/plain", "X-Request-ID: not-a-uuid"] {
            let key = invalid.components(separatedBy: ":")[0] + ":"
            let lines = raw().components(separatedBy: "\r\n")
            for replacement in [[invalid], []] {
                let request = try parse((lines.prefix(1) + replacement + lines.dropFirst().filter { !$0.hasPrefix(key) })
                    .joined(separator: "\r\n"))
                XCTAssertThrowsError(try request.validate(origin: origin, proxy: true))
            }
        }
        let crossSite = raw().replacingOccurrences(of: "Host:", with: "Sec-Fetch-Site: cross-site\r\nHost:")
        XCTAssertThrowsError(try parse(crossSite).validate(origin: origin, proxy: false))
        let direct = try parse(raw().replacingOccurrences(of: "X-Forwarded-Proto: https\r\n", with: ""))
        XCTAssertNoThrow(try direct.validate(origin: origin, proxy: false))
    }

    func testStrictNativeHeadersAndCookieSeparation() throws {
        let origin = try MobileOrigin("https://mac.example")
        let ios = "X-Mobile-Client: ios\r\nAuthorization: Bearer aBc+/=\r\n"
        func check(_ text: String) throws -> MobileHTTPRequest {
            let request = try parse(text)
            try request.validate(origin: origin, proxy: true)
            return request
        }
        let native = raw().replacingOccurrences(of: "Host:", with: ios + "Host:")
        let request = try check(native)
        XCTAssertTrue(request.isNative)
        XCTAssertEqual(request.token, "aBc+/=")
        XCTAssertEqual(request.deviceID, deviceID)
        XCTAssertEqual(request.projectID, projectID)
        for extra in ["Cookie: foo=bar", "Sec-Fetch-Site: same-origin", "Sec-Fetch-Mode: cors",
                      "Authorization: Bearer other", "X-Mobile-CLIENT: ios",
                      "X-Mobile-Project: \(UUID())", "X-Mobile-Device: \(UUID())"] {
            XCTAssertThrowsError(try check(native.replacingOccurrences(of: "Host:", with: extra + "\r\nHost:")))
        }
        for field in ["X-Mobile-Device: \(deviceID)", "X-Mobile-Project: \(projectID)", "X-Mobile-Client: ios"] {
            XCTAssertThrowsError(try check(native.replacingOccurrences(of: field + "\r\n", with: "")))
            XCTAssertThrowsError(try check(native.replacingOccurrences(of: field, with: field + "x")))
        }
        let pair = raw("/pair").replacingOccurrences(of: "Host:", with: ios + "Host:")
        XCTAssertThrowsError(try check(pair))
        XCTAssertNoThrow(try check(pair.replacingOccurrences(of: "Authorization: Bearer aBc+/=\r\n", with: "")))
        for malformed in ["Basic abc", "Bearer ", "Bearer x y", "Bearer x,y", "Bearer " + String(repeating: "x", count: 129)] {
            XCTAssertNil(try check(native.replacingOccurrences(of: "Bearer aBc+/=", with: malformed)).token)
        }
        let terminal = raw("/terminal").replacingOccurrences(of: "Host:", with: ios + "Host:")
        XCTAssertNoThrow(try check(terminal))
        XCTAssertThrowsError(try check(raw("/terminal", cookie: "__Host-ConductorMobile=test")))
        XCTAssertThrowsError(try check(terminal.replacingOccurrences(of: "Host:", with: "X-Mobile-Project: \(UUID())\r\nHost:")))
        let forget = raw("/forget", cookie: "__Host-ConductorMobile=test")
        XCTAssertNoThrow(try check(forget))
        XCTAssertThrowsError(try check(forget.replacingOccurrences(of: "Origin: https://mac.example", with: "Origin: https://other.example")))
        XCTAssertThrowsError(try check(forget.replacingOccurrences(of: "Host:", with: "Sec-Fetch-Site: cross-site\r\nHost:")))
        XCTAssertThrowsError(try check(forget.replacingOccurrences(of: "X-Forwarded-Proto: https", with: "X-Forwarded-Proto: http")))
        XCTAssertThrowsError(try check(raw("/forget").replacingOccurrences(of: "Host:", with: ios + "Host:")))
        let web = try check(raw(cookie: "__Host-ConductorMobile=test; __Host-ConductorRefresh=other"))
        XCTAssertEqual(web.token, "test")
        XCTAssertEqual(web.refreshToken, "other")
        XCTAssertNil(try check(raw(cookie: "__Host-ConductorMobile=a; __Host-ConductorMobile=b")).token)
    }

    func testBrowserHostnameLockIgnoresPortAndReleasesOnStop() throws {
        let fixture = try ProjectFixture()
        defer { withExtendedLifetime(fixture) {} }
        func reserve(_ origin: String) throws -> MobileListenerLock {
            try MobileListenerLock(support: fixture.folder, origin: MobileOrigin(origin))
        }
        for (first, alias) in [("HTTPS://Mac.Example:443/", "https://mac.example:9443"),
                               ("https://[0:0:0:0:0:0:0:1]", "https://[::1]:8443")] {
            do {
                let lock = try reserve(first)
                defer { withExtendedLifetime(lock) {} }
                XCTAssertThrowsError(try reserve(alias)) {
                    XCTAssertTrue($0.localizedDescription.contains("different hostname"))
                }
                XCTAssertNoThrow(try reserve("https://metal.example"))
            }
            XCTAssertNoThrow(try reserve(alias))
        }
    }

    func testListenerLockRejectsUnsafeFilesAndCompetingInstallations() throws {
        let fixture = try ProjectFixture()
        let support = fixture.folder
        let path = support.appending(path: "Conductor/local.conductor.desktop.MobileListener.lock")
        let files = FileManager.default
        let other = support.appending(path: "other")
        defer { withExtendedLifetime(fixture) {} }
        do {
            let lease = try MobileListenerLock(support: support, family: .desktop)
            try withExtendedLifetime(lease) {
                XCTAssertNoThrow(try MobileListenerLock(support: support, family: .metal))
                XCTAssertThrowsError(try MobileListenerLock(support: support, family: .desktop)) {
                    XCTAssertTrue($0.localizedDescription.contains("Another Conductor"))
                }
            }
        }
        XCTAssertTrue(files.fileExists(atPath: path.path))
        XCTAssertNoThrow(try MobileListenerLock(support: support, family: .desktop))
        try files.linkItem(at: path, to: other)
        XCTAssertThrowsError(try MobileListenerLock(support: support, family: .desktop))
        try files.removeItem(at: other)
        try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path.path)
        XCTAssertThrowsError(try MobileListenerLock(support: support, family: .desktop))
        try files.moveItem(at: path, to: other)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: other.path)
        try files.createSymbolicLink(at: path, withDestinationURL: other)
        XCTAssertThrowsError(try MobileListenerLock(support: support, family: .desktop))
    }

    private func pairBody(_ code: String) -> String {
        "{\"name\":\"My phone\",\"code\":\"\(code)\"}"
    }

    private func cookies(_ response: String) throws -> String {
        let fields = response.components(separatedBy: "\r\n").filter { $0.hasPrefix("Set-Cookie: ") }
        XCTAssertEqual(fields.count, 2)
        XCTAssertTrue(fields.allSatisfy { $0.contains("Path=/; Secure; HttpOnly; SameSite=Strict;") })
        return fields.map { String($0.dropFirst("Set-Cookie: ".count).prefix { $0 != ";" }) }.joined(separator: "; ")
    }

    private func selectProject(_ response: String) throws {
        let json = try XCTUnwrap(response.components(separatedBy: "\r\n\r\n").last)
        projectID = try firstMobileProject(Data(json.utf8))
    }

    @MainActor
    func testExplicitSessionRenewal() async throws {
        let fixture = try ProjectFixture()
        let engine = try ProjectEngine(location: fixture.location, provider: { TestProvider() })
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var instant = ContinuousClock.now
        let sessions = MobileSessions(now: { now }, limiter: MobileTokenLimiter(now: { instant })) {
            MobileControlSession(engine: engine)
        }
        for duration in MobileSessionDuration.allCases {
            instant = instant.advanced(by: .seconds(1))
            let pairing = try sessions.issuePairing(duration: duration)
            let response = try await sessions.respond(parse(raw("/pair", body: pairBody(pairing.code))))
            let cookie = try cookies(String(decoding: response.encoded, as: UTF8.self))
            let device = try XCTUnwrap(sessions.devices.first)
            deviceID = device.id
            XCTAssertEqual(device.expiresAt.timeIntervalSince(now), Double(duration.seconds))
            XCTAssertTrue(response.setRefreshCookie?.hasSuffix("Max-Age=\(duration.seconds)") == true)
            XCTAssertTrue(response.setCookie?.hasSuffix("Max-Age=900") == true)
            instant += .seconds(1)
            now = device.expiresAt.addingTimeInterval(-1)
            let info = try await sessions.respond(parse(raw("/session", cookie: cookie)))
            XCTAssertNil(info.setCookie)
            XCTAssertEqual(sessions.devices.first?.expiresAt, device.expiresAt)
            instant = instant.advanced(by: .seconds(1))
            let renewed = try await sessions.respond(parse(raw("/renew", cookie: cookie)))
            XCTAssertNotEqual(renewed.setCookie, response.setCookie)
            XCTAssertNotEqual(renewed.setRefreshCookie, response.setRefreshCookie)
            let updated = try XCTUnwrap(sessions.devices.first)
            XCTAssertEqual(updated.id, device.id)
            XCTAssertEqual(updated.expiresAt, device.expiresAt.addingTimeInterval(Double(duration.seconds - 1)))
            if duration == .sevenDays { sessions.revoke(device.id) }
            else { now = updated.expiresAt }
            instant = instant.advanced(by: .seconds(1))
            let current = try cookies(String(decoding: renewed.encoded, as: UTF8.self))
            do { _ = try await sessions.respond(parse(raw("/renew", cookie: current))); XCTFail("Renewed ended session") }
            catch { XCTAssertEqual(error as? MobileHTTPError, .unauthorized) }
        }
        await engine.shutdown()
        withExtendedLifetime(fixture) {}
    }

    @MainActor
    func testCodesAndDeviceLifetime() async throws {
        let fixture = try ProjectFixture()
        let engine = try ProjectEngine(location: fixture.location, provider: { TestProvider() })
        var now = Date()
        var controls = [MobileControlSession]()
        var instant = ContinuousClock.now
        let sessions = MobileSessions(now: { now }, limiter: MobileTokenLimiter(now: { instant })) {
            let session = MobileControlSession(engine: engine)
            controls.append(session)
            return session
        }
        func check(_ raw: String, _ expected: MobileHTTPError) async throws {
            instant = instant.advanced(by: .seconds(1))
            let request = try parse(raw)
            do {
                _ = try await sessions.respond(request)
                XCTFail("Expected rejection")
            } catch {
                XCTAssertEqual(error as? MobileHTTPError, expected)
            }
        }
        func pair() async throws -> String {
            instant = instant.advanced(by: .seconds(1))
            let code = try sessions.issuePairing().code.lowercased().replacingOccurrences(of: "-", with: " ")
            let input = raw("/pair", body: pairBody(code))
            let response = try await sessions.respond(parse(input))
            XCTAssertNil(sessions.pairingExpiresAt)
            try await check(input, .unauthorized)
            return try XCTUnwrap(response.setCookie?.components(separatedBy: ";").first)
        }
        let cancelled = try sessions.issuePairing()
        sessions.cancelPairing()
        try await check(raw("/pair", body: pairBody(cancelled.code)), .unauthorized)
        let expired = try sessions.issuePairing()
        now = expired.expiresAt
        try await check(raw("/pair", body: pairBody(expired.code)), .unauthorized)
        let old = try sessions.issuePairing()
        let replaced = try sessions.issuePairing()
        let badName = pairBody(replaced.code).replacingOccurrences(of: "My phone", with: "  ")
        try await check(raw("/pair", body: badName), .invalid)
        for attempt in 1...10 {
            try await check(raw("/pair", body: pairBody(old.code)), attempt == 10 ? .limited : .unauthorized)
        }
        try await check(raw("/pair", body: pairBody(replaced.code)), .unauthorized)
        XCTAssertTrue(controls.allSatisfy { !$0.valid })
        controls.removeAll()

        let first = try await pair()
        XCTAssertEqual(sessions.devices.first?.expiresAt.timeIntervalSince(now), 604_800)
        let firstDevice = try XCTUnwrap(sessions.devices.first?.id)
        let second = try await pair()
        XCTAssertEqual(sessions.devices.count, 2)
        deviceID = firstDevice
        instant = instant.advanced(by: .seconds(1))
        let swapped = raw("/api/images", cookie: second)
        var reader = MobileHTTPRequest.Reader()
        XCTAssertThrowsError(try reader.append(Data(swapped.utf8), authorizeImages: sessions.authorizeImages)) {
            XCTAssertEqual($0 as? MobileHTTPError, .unauthorized)
        }
        try await check(raw(cookie: first + "; " + second), .unauthorized)
        try await check(raw("/logout", body: "[]", cookie: first), .invalid)
        let logout = try parse(raw("/logout", cookie: first))
        let response = try await sessions.respond(logout)
        XCTAssertTrue(response.setCookie?.contains("Max-Age=0") == true)
        XCTAssertFalse(controls[0].valid)
        XCTAssertTrue(controls[1].valid)
        try await check(raw(cookie: first), .unauthorized)
        instant += .seconds(1)
        let session = try XCTUnwrap(sessions.devices.first)
        deviceID = session.id
        let header = raw("/api/images", cookie: second)
        var upload = MobileHTTPRequest.Reader()
        XCTAssertNil(try upload.append(Data(header.dropLast().utf8), authorizeImages: sessions.authorizeImages))
        instant = instant.advanced(by: .seconds(1))
        now = session.expiresAt
        let expiredRequest = try XCTUnwrap(upload.append(Data(header.suffix(1).utf8)))
        do {
            _ = try await sessions.respond(expiredRequest)
            XCTFail("Accepted upload after session expiry")
        } catch {
            XCTAssertEqual(error as? MobileHTTPError, .unauthorized)
        }
        try await check(raw(cookie: second), .unauthorized)
        XCTAssertFalse(controls[1].valid)
        let third = try await pair()
        for _ in 1..<8 { _ = try await pair() }
        XCTAssertThrowsError(try sessions.issuePairing())
        XCTAssertEqual(sessions.devices.count, 8)
        engine.mobileAccess.invalidate()
        try await check(raw(cookie: third), .unauthorized)
        XCTAssertTrue(sessions.devices.isEmpty)
        await engine.shutdown()
        withExtendedLifetime(fixture) {}
    }

    @MainActor
    func testNativeLoopbackCredentials() async throws {
        let fixture = try ProjectFixture()
        let engine = try ProjectEngine(location: fixture.location, provider: { TestProvider() })
        let server = MobileServer(support: fixture.folder)
        let port = UInt16.random(in: 49152...65535)
        try await server.start(origin: "https://mac.example", port: port, identity: nil) {
            MobileControlSession(engine: engine)
        }
        defer { server.stop(); withExtendedLifetime(fixture) {} }
        func send(_ path: String, body: String = "{}", bearer: String? = nil, expected: Int = 200) async throws -> Data {
            let auth = bearer.map { "Authorization: Bearer \($0)\r\n" } ?? ""
            let request = raw(path, body: body).replacingOccurrences(of: "Host:", with: "X-Mobile-Client: ios\r\n" + auth + "Host:")
            let response = try await Task.detached { try Self.loopback(port, request) }.value
            XCTAssertTrue(response.hasPrefix("HTTP/1.1 \(expected) "))
            XCTAssertTrue(response.contains("Cache-Control: private, no-store"))
            XCTAssertFalse(response.contains("Set-Cookie:"))
            if expected == 401 { XCTAssertTrue(response.contains("WWW-Authenticate: Bearer")) }
            return Data(try XCTUnwrap(response.components(separatedBy: "\r\n\r\n").last).utf8)
        }
        struct Grant: Decodable {
            let deviceID: UUID
            let access_token, refresh_token: String
        }
        let code = try server.issuePairing().code
        let pair = try await send("/pair", body: pairBody(code))
        let grant = try JSONDecoder().decode(Grant.self, from: pair)
        deviceID = grant.deviceID
        _ = try await send("/api/images", bearer: grant.refresh_token, expected: 429)
        _ = try await send("/projects", bearer: grant.access_token, expected: 429)
        try await Task.sleep(for: .seconds(1))
        projectID = try firstMobileProject(await send("/projects", bearer: grant.access_token))
        _ = try await send("/terminal", bearer: grant.access_token, expected: 403)
        _ = try await send("/api/images", bearer: grant.refresh_token, expected: 401)
        try await Task.sleep(for: .seconds(1))
        let renewal = try await send("/renew", bearer: grant.refresh_token)
        let next = try JSONDecoder().decode(Grant.self, from: renewal)
        XCTAssertNotEqual(next.access_token, grant.access_token)
        XCTAssertEqual(next.deviceID, deviceID)
        try await Task.sleep(for: .seconds(1))
        _ = try await send("/logout", bearer: next.access_token)
        XCTAssertTrue(server.devices.isEmpty)
        try await Task.sleep(for: .seconds(1))
        _ = try await send("/projects", bearer: next.access_token, expected: 401)
        await engine.shutdown()
    }

    @MainActor
    func testLoopbackPairControlReplayRevokeAndStop() async throws {
        let fixture = try ProjectFixture()
        let provider = TestProvider()
        let engine = try ProjectEngine(location: fixture.location, provider: { provider })
        await engine.connect()
        let server = MobileServer(support: fixture.folder)
        XCTAssertThrowsError(try server.issuePairing())
        let port = UInt16.random(in: 49152...65535)
        let start = ContinuousClock.now
        try await server.start(origin: "https://mac.example", port: port, identity: nil) { MobileControlSession(engine: engine) }
        XCTAssertGreaterThanOrEqual(start.duration(to: .now), .seconds(1))
        defer { server.stop() }
        let otherPort = try MobileOrigin("https://mac.example:8443")
        XCTAssertThrowsError(try MobileListenerLock(support: fixture.folder, origin: otherPort))
        XCTAssertThrowsError(try MobileListenerLock(support: fixture.folder))
        func send(_ request: String, _ status: Int) async throws -> String {
            let response = try await Task.detached { try Self.loopback(port, request) }.value
            XCTAssertTrue(response.hasPrefix("HTTP/1.1 \(status) "))
            XCTAssertTrue(response.contains("Cache-Control: private, no-store"))
            return response
        }
        let web = try await send("GET / HTTP/1.1\r\nHost: mac.example\r\nX-Forwarded-Proto: https\r\n\r\n", 200)
        XCTAssertTrue(web.contains("Content-Security-Policy:"))
        XCTAssertTrue(web.contains("Content-Type: text/html"))
        let code = try server.issuePairing().code
        let pair = raw("/pair", body: pairBody(code))
        _ = try await send(pair.replacingOccurrences(of: "Proto: https", with: "Proto: http"), 403)
        let response = try await send(pair, 200)
        XCTAssertTrue(response.contains("Max-Age=604800"))
        XCTAssertFalse(response.contains(code))
        let cookie = try cookies(response)
        deviceID = try XCTUnwrap(server.devices.first?.id)
        let limited = try await send(pair, 429)
        XCTAssertTrue(limited.contains("Retry-After: 1"))
        try await Task.sleep(for: .seconds(1))
        try selectProject(await send(raw("/projects", cookie: cookie), 200))
        let api = raw(body: #"{"id":"read","action":"snapshot"}"#, cookie: cookie)
        let snapshot = try await send(api, 200)
        func decoded(_ response: String) throws -> MobileResponse {
            let json = try XCTUnwrap(response.components(separatedBy: "\r\n\r\n").last)
            return try JSONDecoder().decode(MobileResponse.self, from: Data(json.utf8))
        }
        let main = try XCTUnwrap(decoded(snapshot).snapshot?.threads.first)
        XCTAssertEqual(main.id, Agent.mainID)
        _ = try await send(api, 409)
        try await checkImageSend(main, fixture: fixture, provider: provider, cookie: cookie, send: send)
        // Leave the existing idle pause/revoke scenario independent of the upload.
        try await provider.complete(main.id)
        try await eventually { await engine.snapshot().state.conductor.run == nil }
        let updated = try await send(raw(body: #"{"id":"again","action":"snapshot"}"#, cookie: cookie), 200)
        let active = try XCTUnwrap(decoded(updated).snapshot?.threads.first)
        let pause = #"{"id":"hold","action":"pause","agentID":"main","revision":"\#(active.revision)"}"#
        let ack = try await send(raw(body: pause, cookie: cookie), 200)
        XCTAssertTrue(try decoded(ack).ok)
        let paused = await engine.snapshot()
        XCTAssertTrue(paused.state.conductor.paused)
        server.revoke(try XCTUnwrap(server.devices.first?.id))
        try await Task.sleep(for: .seconds(1))
        _ = try await send(raw("/session", cookie: cookie), 401)
        _ = try await send(raw("/api/images", cookie: cookie), 429)
        let pending = try server.issuePairing()
        await engine.disconnectMultiplayer()
        try await Task.sleep(for: .seconds(1))
        _ = try await send(raw("/pair", body: pairBody(pending.code)), 401)
        XCTAssertNil(server.pairingExpiresAt)
        XCTAssertTrue(server.devices.isEmpty)
        _ = try server.issuePairing()
        server.stop()
        XCTAssertFalse(server.isRunning)
        XCTAssertNoThrow(try MobileListenerLock(support: fixture.folder, origin: otherPort))
        XCTAssertNoThrow(try MobileListenerLock(support: fixture.folder))
        XCTAssertTrue(server.devices.isEmpty)
        XCTAssertNil(server.pairingExpiresAt)
        await engine.shutdown()
        withExtendedLifetime(fixture) {}
    }

    @MainActor
    func testManagedListenerSurvivesAppDetachAndForwardsAuthenticatedUploads() async throws {
        let fixture = try ProjectFixture()
        let provider = TestProvider()
        let engine = try ProjectEngine(location: fixture.location, provider: { provider })
        await engine.connect()
        let host = HostMobileRPC(engine: engine)
        let service = ManagementMobile(support: fixture.folder) { request in
            let reply = try await host.handle("mobile.session", DaemonRPC.encode(request))
            return try DaemonRPC.decode(Data.self, from: reply)
        }
        let client = MobileClient(service: service)
        let port = UInt16.random(in: 49152...65535)
        _ = try await client.start(origin: "https://mac.example", port: port, identity: nil, approvals: false)
        defer { service.stop() }
        func send(_ request: String, _ status: Int) async throws -> String {
            let response = try await Task.detached { try Self.loopback(port, request) }.value
            XCTAssertTrue(response.hasPrefix("HTTP/1.1 \(status) "))
            return response
        }
        let code = try await client.issuePairing(duration: .sevenDays)
        let response = try await send(raw("/pair", body: pairBody(code.code)), 200)
        let initial = try cookies(response)
        _ = try await client.issuePairing()
        await service.cancelPairings()
        let attached = MobileClient(service: service)
        let state = try await attached.status()
        XCTAssertTrue(state.running)
        XCTAssertNil(state.pairingExpiresAt)
        XCTAssertEqual(state.devices.count, 1)
        let paired = try XCTUnwrap(state.devices.first)
        deviceID = paired.id
        XCTAssertEqual(paired.duration, .sevenDays)
        do {
            try await attached.setTerminal(true, for: paired.id)
            XCTFail("Granted terminal to browser")
        } catch {
            XCTAssertEqual(error as? MobileHTTPError, .forbidden)
        }
        let denied = try await attached.status()
        XCTAssertEqual(denied.devices.first?.allowsTerminal, false)
        _ = try await send(raw("/terminal", cookie: initial), 403)
        try await Task.sleep(for: .seconds(1))
        let renewed = try await send(raw("/renew", cookie: initial), 200)
        let cookie = try cookies(renewed)
        XCTAssertNotEqual(initial, cookie)
        let refreshed = try await attached.status()
        XCTAssertGreaterThan(try XCTUnwrap(refreshed.devices.first?.expiresAt), paired.expiresAt)
        try await Task.sleep(for: .seconds(1))
        try selectProject(await send(raw("/projects", cookie: cookie), 200))
        let snapshot = try await send(raw(body: #"{"id":"read","action":"snapshot"}"#, cookie: cookie), 200)
        let json = try XCTUnwrap(snapshot.components(separatedBy: "\r\n\r\n").last)
        let body = try JSONDecoder().decode(MobileResponse.self, from: Data(json.utf8))
        let main = try XCTUnwrap(body.snapshot?.threads.first)
        try await checkImageSend(main, fixture: fixture, provider: provider, cookie: cookie, send: send)
        try await attached.revoke(XCTUnwrap(state.devices.first?.id))
        try await Task.sleep(for: .seconds(1))
        _ = try await send(raw("/session", cookie: cookie), 401)
        await engine.disconnectMultiplayer()
        let status = try await attached.status()
        XCTAssertTrue(status.running)
        XCTAssertTrue(status.devices.isEmpty)
        await engine.shutdown()
        withExtendedLifetime(fixture) {}
    }

    @MainActor
    private func checkImageSend(_ thread: MobileThread, fixture: ProjectFixture, provider: TestProvider,
                                cookie: String, send: (String, Int) async throws -> String) async throws {
        func decode(_ response: String) throws -> MobileResponse {
            let body = try XCTUnwrap(response.components(separatedBy: "\r\n\r\n").last)
            return try JSONDecoder().decode(MobileResponse.self, from: Data(body.utf8))
        }
        let image = try XCTUnwrap(MobileWeb.data(path: "/icon-180.png"))
        let url = "data:image/png;base64," + image.base64EncodedString()
        let message: [String: Any] = ["action": "send", "id": "phone-image", "agentID": thread.id,
                                      "revision": thread.revision, "text": "", "images": [url]]
        let body = String(decoding: try JSONSerialization.data(withJSONObject: message), as: UTF8.self)
        XCTAssertGreaterThan(body.utf8.count, 16384)
        let path = "/api/images"
        try await Task.sleep(for: .seconds(1))
        _ = try await send(raw(path), 401)
        _ = try await send(raw(path, cookie: cookie).replacingOccurrences(of: "Origin: https://mac.example", with: "Origin: null"), 403)
        _ = try await send(raw(path, cookie: cookie).replacingOccurrences(of: "Length: 2", with: "Length: 6291457"), 413)
        let nonce = UUID()
        try await Task.sleep(for: .seconds(1))
        let result = try await send(raw(path, body: body, cookie: cookie, id: nonce), 200)
        XCTAssertTrue(try decode(result).ok)
        _ = try await send(raw(path, cookie: cookie, id: nonce), 409)
        let retry = try await send(raw(path, body: body, cookie: cookie), 200)
        XCTAssertTrue(try decode(retry).ok)
        let mismatch = try await send(raw(path, body: body.replacingOccurrences(of: "phone-image", with: "stale"), cookie: cookie), 200)
        XCTAssertFalse(try decode(mismatch).ok)
        try await eventually { await provider.turns.count == 1 }
        let turns = await provider.turns
        let turn = try XCTUnwrap(turns.first)
        XCTAssertEqual(turn.message.text, "")
        let file = try XCTUnwrap(turn.message.files.first)
        XCTAssertEqual(file.deletingLastPathComponent().standardizedFileURL.path,
                       fixture.location.storage.appending(path: "MobileImages").standardizedFileURL.path)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path), [file.lastPathComponent])
        XCTAssertTrue(try Data(contentsOf: file).starts(with: image.prefix(8)))
        let config = ThreadConfiguration(agent: .main, directory: fixture.location.root, instructions: "Test",
                                         permissions: .init(), tools: [], environment: [:])
        let params = CodexProvider.turnParams(thread: turn.thread, message: turn.message, prompt: "", config: config)
        // The provider normalizes Darwin aliases such as /var to /private/var.
        let local = try XCTUnwrap(ProjectArtifact(selectedFile: file)?.availableURL)
        XCTAssertTrue(FileManager.default.contentsEqual(atPath: file.path, andPath: local.path))
        XCTAssertEqual(params["input"].array?.last, ["type": "localImage", "path": .string(local.path)])
        let history = try await send(raw(body: #"{"id":"history","action":"history","agentID":"main"}"#, cookie: cookie), 200)
        XCTAssertTrue(history.contains("Attachment sent"))
        XCTAssertFalse(history.contains(file.lastPathComponent))
    }

    // Simulate a local HTTPS terminator. No DNS lookup or non-loopback traffic.
    private static func loopback(_ port: UInt16, _ request: String) throws -> String {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ConductorError("Could not create test socket.") }
        defer { close(fd) }
        var timeout = timeval(tv_sec: 4, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else { throw ConductorError("Could not connect to loopback listener.") }
        let sent = request.withCString { Darwin.send(fd, $0, request.utf8.count, 0) }
        guard sent == request.utf8.count else { throw ConductorError("Could not send test request.") }
        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while response.count <= 512 * 1024 {
            let count = recv(fd, &buffer, buffer.count, 0)
            guard count >= 0 else { throw ConductorError("Loopback read failed.") }
            if count == 0 { return String(decoding: response, as: UTF8.self) }
            response.append(contentsOf: buffer.prefix(count))
        }
        throw ConductorError("Unexpectedly large test response.")
    }
}


func firstMobileProject(_ data: Data) throws -> UUID {
    struct List: Decodable {
        struct Project: Decodable { let id: UUID }
        let projects: [Project]
    }
    return try XCTUnwrap(JSONDecoder().decode(List.self, from: data).projects.first?.id)
}

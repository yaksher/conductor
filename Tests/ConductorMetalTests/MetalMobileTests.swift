import AppKit
import XCTest
@testable import ConductorCore
@testable import ConductorMetal

@MainActor
private final class MobileFixture: MetalMobileService {
    var running = false
    var devices = [MobileDevice]()
    var unavailable = false
    var pending: MobilePairing?
    var events = [String]()
    var revoked: UUID?
    var rejectCancellation = false
    let origin = "https://phone.example.invalid"

    func status() async throws -> MobileStatus {
        if unavailable { throw ConductorError("Unavailable") }
        return MobileStatus(running: running, origin: running ? origin : "", localPort: running ? 8787 : nil,
                            allowsApprovals: false, devices: devices, pairingExpiresAt: pending?.expiresAt)
    }

    func start(origin: String, port: UInt16, identity: SecIdentity?, approvals: Bool) async throws -> MobileStatus {
        XCTAssertEqual(origin, self.origin)
        XCTAssertEqual(port, 8787)
        XCTAssertNil(identity)
        XCTAssertFalse(approvals)
        events.append("start")
        running = true
        return try await status()
    }

    func issuePairing(duration: MobileSessionDuration) async throws -> MobilePairing {
        events.append("issue-\(duration.rawValue)")
        await Task.yield()
        let code = MobilePairing(code: "TEST-ONLY", expiresAt: Date().addingTimeInterval(60))
        pending = code
        return code
    }

    func cancelPairing() async throws {
        events.append("cancel")
        if rejectCancellation { throw ConductorError("Cancellation failed") }
        pending = nil
    }

    func revoke(_ id: UUID) async throws { revoked = id }
    func stop() async throws { running = false; pending = nil }
}

final class MetalMobileTests: XCTestCase {
    @MainActor
    func testValidationRecoveryAndDeviceRevocation() async throws {
        let fixture = MobileFixture()
        let control = MetalMobileControl(client: fixture)
        defer { control.detach() }
        for invalid in ["0", "65536", ""] {
            await control.start(address: fixture.origin, proxyPort: invalid, approvals: true)
            XCTAssertNotNil(control.error)
        }
        await control.start(address: "http://phone.example.invalid", proxyPort: nil, approvals: false)
        XCTAssertNotNil(control.error)
        XCTAssertTrue(fixture.events.isEmpty)
        await control.start(address: " \(fixture.origin)/ ", proxyPort: "8787", approvals: false)
        XCTAssertTrue(control.running)
        XCTAssertNil(control.error)
        fixture.unavailable = true
        await control.refresh()
        XCTAssertTrue(control.statusUnavailable)
        XCTAssertTrue(control.running)
        XCTAssertNil(control.beginPairing())
        fixture.unavailable = false
        await control.refresh()
        XCTAssertFalse(control.statusUnavailable)
        let id = UUID()
        control.revoke(id)
        let ready = await control.prepareToDetach()
        XCTAssertTrue(ready)
        XCTAssertEqual(fixture.revoked, id)
        await control.stop()
        XCTAssertFalse(control.running)
    }

    @MainActor
    func testCancellationOrderedAfterLateIssuanceAndRetriedBeforeDetach() async throws {
        let fixture = MobileFixture()
        fixture.running = true
        let notifications = NotificationCenter()
        let control = MetalMobileControl(client: fixture, notifications: notifications)
        defer { control.detach() }
        await control.refresh()
        fixture.rejectCancellation = true
        let issuance = try XCTUnwrap(control.beginPairing(duration: .sevenDays))
        notifications.post(name: NSApplication.willResignActiveNotification, object: nil)
        XCTAssertNil(control.pairing)
        let timedOut = await control.prepareToDetach(timeout: .zero)
        XCTAssertFalse(timedOut)
        await issuance.value
        let failed = await control.prepareToDetach()
        XCTAssertFalse(failed)
        XCTAssertEqual(fixture.events.prefix(2), ["issue-168", "cancel"])
        XCTAssertNil(control.pairing)
        XCTAssertNil(control.beginPairing())
        fixture.rejectCancellation = false
        let ready = await control.prepareToDetach()
        XCTAssertTrue(ready)
        XCTAssertNil(fixture.pending)
        XCTAssertTrue(fixture.running)
    }

    @MainActor
    func testUnavailableStatusHidesAndRevokesOutstandingCode() async throws {
        let fixture = MobileFixture()
        fixture.running = true
        let control = MetalMobileControl(client: fixture)
        defer { control.detach() }
        await control.refresh()
        await control.beginPairing()?.value
        XCTAssertNotNil(control.pairing)
        fixture.unavailable = true
        await control.refresh()
        XCTAssertNil(control.pairing)
        XCTAssertTrue(control.running)
        XCTAssertTrue(control.statusUnavailable)
        let ready = await control.prepareToDetach()
        XCTAssertTrue(ready)
        XCTAssertEqual(fixture.events, ["issue-12", "cancel"])
        XCTAssertNil(fixture.pending)
    }

    @MainActor
    func testCodeQRRequiresOptInAndActivePairing() async throws {
        let fixture = MobileFixture()
        fixture.running = true
        let control = MetalMobileControl(client: fixture)
        defer { control.detach() }
        await control.refresh()
        await control.beginPairing()?.value
        let code = try XCTUnwrap(control.pairing)
        let qr = MetalMobileSheet.qrAddress
        XCTAssertEqual(qr(control.origin, code, false), fixture.origin)
        XCTAssertEqual(qr(control.origin, code, true), fixture.origin + "/?code=TESTONLY")
        XCTAssertEqual(qr(control.origin, MobilePairing(code: "OLD", expiresAt: .distantPast), true), fixture.origin)
        fixture.pending = nil
        await control.refresh()
        XCTAssertNil(control.pairing)
        XCTAssertEqual(qr(control.origin, control.pairing, true), fixture.origin)
    }
}

extension MetalMobileTests {
    @MainActor func testDeviceListAndBackgroundWarningInAttachedSheet() async throws {
        _ = NSApplication.shared
        let fixture = MobileFixture()
        fixture.running = true
        fixture.devices = try (1...3).map { i in
            let data = try JSONSerialization.data(withJSONObject: [
                "id": UUID().uuidString, "name": "Fixture \(i)", "duration": 12,
                "pairedAt": 0, "expiresAt": 43200, "lastSeen": 10
            ])
            return try JSONDecoder().decode(MobileDevice.self, from: data)
        }
        let control = MetalMobileControl(client: fixture, notifications: NotificationCenter())
        let parent = NSWindow(contentRect: .init(x: 0, y: 0, width: 650, height: 560),
                              styleMask: [.titled], backing: .buffered, defer: false)
        parent.alphaValue = 0
        parent.orderFront(nil)
        defer { control.detach(); parent.orderOut(nil) }
        await control.refresh()
        let sheet = MetalMobileSheet(control: control)
        sheet.present(parent: parent, path: "/fixture")
        XCTAssertTrue(sheet.window === parent.attachedSheet)
        let labels = sheet.subviews.compactMap { ($0 as? NSTextField)?.stringValue }
        XCTAssertTrue(labels.contains("Paired devices (3)"))
        XCTAssertTrue(labels.contains("Review commands on this Mac"))
        XCTAssertTrue(labels.contains { $0.contains("runs in the background") })
        let rows = try XCTUnwrap(sheet.subviews.compactMap { ($0 as? NSScrollView)?.documentView }.first)
        let buttons = rows.subviews.compactMap { ($0 as? NSButton)?.identifier?.rawValue }
        XCTAssertEqual(buttons, fixture.devices.map { $0.id.uuidString })
        XCTAssertTrue(fixture.events.isEmpty)
    }
}

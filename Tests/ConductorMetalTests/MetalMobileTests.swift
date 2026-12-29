import AppKit
import XCTest
@testable import ConductorCore
@testable import ConductorMetal

@MainActor
private final class MobileFixture: MetalMobileService {
    var running = false
    var warning: MobileStatus.ShutdownWarning?
    var devices = [MobileDevice]()
    var unavailable = false
    var pending: MobilePairing?
    var events = [String]()
    var revoked: UUID?
    var rejectCancellation = false
    var retainChallenge = false
    var loseIssueReply = false
    var failStop = false
    var nextIssue: (() async -> Void)?
    var nextStatus: (() async -> Void)?
    var now = Date()
    let origin = "https://phone.example.invalid"

    func status() async throws -> MobileStatus {
        if unavailable { throw ConductorError("Unavailable") }
        let snapshot = MobileStatus(running: running, origin: running ? origin : "", localPort: running ? 8787 : nil,
                            allowsApprovals: false, devices: devices, pairingExpiresAt: pending?.expiresAt, warning: warning)
        let hook = nextStatus
        nextStatus = nil
        await hook?()
        return snapshot
    }

    func start(origin: String, port: UInt16, identity: SecIdentity?, approvals: Bool) async throws -> MobileStatus {
        XCTAssertEqual(origin, self.origin)
        XCTAssertEqual(port, 8787)
        XCTAssertNil(identity)
        XCTAssertFalse(approvals)
        events.append("start")
        warning = nil
        pending = nil
        running = true
        return try await status()
    }

    func issuePairing(duration: MobileSessionDuration) async throws -> MobilePairing {
        events.append("issue-\(duration.rawValue)")
        await nextIssue?()
        nextIssue = nil
        await Task.yield()
        let code = MobilePairing(code: "TEST-ONLY", expiresAt: now.addingTimeInterval(60))
        pending = code
        if loseIssueReply { throw ConductorError("Lost reply") }
        return code
    }

    func cancelPairing() async throws {
        events.append("cancel")
        if rejectCancellation { throw ConductorError("Cancellation failed") }
        if !retainChallenge { pending = nil }
    }

    func setTerminal(_ enabled: Bool, for deviceID: UUID) async throws {
        events.append("terminal-\(enabled)-\(deviceID)")
    }

    func revoke(_ id: UUID) async throws { revoked = id }
    func stop() async throws {
        if failStop { throw ConductorError("Lost stop") }
        running = false
        pending = nil
    }
}

final class MetalMobileTests: XCTestCase {
    @MainActor private func capture(_ window: NSWindow, _ name: String) throws {
        guard let path = ProcessInfo.processInfo.environment["CONDUCTOR_CAPTURE_DIR"] else { return }
        let root = try XCTUnwrap(window.contentView)
        let folder = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let original = window.appearance
        defer { window.appearance = original }
        for mode in ["dark", "light"] {
            window.appearance = NSAppearance(named: mode == "dark" ? .darkAqua : .aqua)
            let bitmap = try XCTUnwrap(MetalChrome.snapshot(in: root))
            let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            root.effectiveAppearance.performAsCurrentDrawingAppearance {
                root.displayIgnoringOpacity(root.bounds, in: context)
            }
            NSGraphicsContext.restoreGraphicsState()
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                .write(to: folder.appending(path: "mobile-\(name)-\(mode).png"))
        }
    }

    @MainActor private func makeControl(_ fixture: MobileFixture) async -> MetalMobileControl {
        fixture.running = true
        let control = MetalMobileControl(client: fixture, notifications: NotificationCenter(), now: { fixture.now })
        await control.refresh()
        return control
    }

    @MainActor private func drain(_ control: MetalMobileControl) async {
        for _ in 0..<1000 where control.busy { await Task.yield() }
        XCTAssertFalse(control.busy)
    }

    @MainActor func testLostIssueReplyAndSuccessfulCancelRequireFreshStatus() async {
        let fixture = MobileFixture()
        let control = await makeControl(fixture)
        defer { control.detach() }
        fixture.loseIssueReply = true
        fixture.retainChallenge = true
        await control.beginPairing()?.value
        XCTAssertNotNil(control.error)
        XCTAssertNotNil(fixture.pending)
        XCTAssertNil(control.pairing)
        XCTAssertTrue(control.cancellationPending)
        XCTAssertFalse(control.readyToDetach)
        XCTAssertNil(control.beginPairing())
        for _ in 0..<3 { await control.refresh() }
        XCTAssertEqual(fixture.events, ["issue-168", "cancel"])
        fixture.retainChallenge = false
        fixture.nextStatus = { [weak control] in
            XCTAssertTrue(control?.cancellationPending == true)
            XCTAssertFalse(control?.readyToDetach == true)
        }
        control.cancelPairing()
        await drain(control)
        XCTAssertEqual(fixture.events, ["issue-168", "cancel", "cancel"])
        XCTAssertNil(fixture.pending)
        XCTAssertTrue(control.readyToDetach)
        XCTAssertNil(control.error)
    }

    @MainActor func testOrphanAndReplacementCancelOnceWithoutPollingLoop() async {
        let fixture = MobileFixture()
        fixture.pending = MobilePairing(code: "ORPHAN", expiresAt: Date().addingTimeInterval(60))
        fixture.rejectCancellation = true
        let control = await makeControl(fixture)
        defer { control.detach() }
        await drain(control)
        for _ in 0..<3 { await control.refresh() }
        XCTAssertTrue(control.cancellationPending)
        XCTAssertEqual(fixture.events, ["cancel"])
        XCTAssertNil(control.beginPairing())
        fixture.rejectCancellation = false
        control.cancelPairing()
        await drain(control)
        await control.beginPairing()?.value
        XCTAssertNotNil(control.pairing)
        fixture.pending = MobilePairing(code: "REPLACED", expiresAt: fixture.now.addingTimeInterval(120))
        fixture.retainChallenge = true
        await control.refresh()
        await drain(control)
        XCTAssertNil(control.pairing)
        XCTAssertTrue(control.cancellationPending)
        XCTAssertEqual(fixture.events, ["cancel", "cancel", "issue-168", "cancel"])
        fixture.pending = nil
        await control.refresh()
        XCTAssertTrue(control.readyToDetach)
    }

    @MainActor func testDismissalBeforeIssueStartsSkipsCodeCreation() async {
        let fixture = MobileFixture()
        let control = await makeControl(fixture)
        defer { control.detach() }
        XCTAssertNotNil(control.beginPairing())
        control.cancelPairing()
        await drain(control)
        XCTAssertEqual(fixture.events, ["cancel"])
        XCTAssertNil(fixture.pending)
        XCTAssertTrue(control.readyToDetach)
    }

    @MainActor func testLateStatusCannotRedisplayCancelledCode() async {
        let fixture = MobileFixture()
        let control = await makeControl(fixture)
        defer { control.detach() }
        fixture.nextStatus = { [weak control] in
            guard let control else { return }
            XCTAssertNil(control.pairing)
            control.cancelPairing()
            await self.drain(control)
        }
        await control.beginPairing()?.value
        XCTAssertNil(control.pairing)
        XCTAssertNil(fixture.pending)
        XCTAssertEqual(fixture.events, ["issue-168", "cancel"])
        XCTAssertTrue(control.readyToDetach)
    }

    @MainActor func testFailedStopCancelsChallengeAndPreservesRetry() async {
        let fixture = MobileFixture()
        let control = await makeControl(fixture)
        defer { control.detach() }
        await control.beginPairing()?.value
        fixture.failStop = true
        fixture.rejectCancellation = true
        await control.stop()
        XCTAssertTrue(control.running)
        XCTAssertNil(control.pairing)
        XCTAssertTrue(control.cancellationPending)
        XCTAssertEqual(fixture.events, ["issue-168", "cancel"])
        fixture.failStop = false
        await control.stop()
        XCTAssertFalse(control.running)
        XCTAssertTrue(control.readyToDetach)
    }

    @MainActor func testOnlyCurrentUnexpiredCodeCanBeCopied() async throws {
        let fixture = MobileFixture()
        let control = await makeControl(fixture)
        defer { control.detach() }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let clipboard = MetalPrivateClipboard(board: board, notifications: NotificationCenter())
        await control.beginPairing()?.value
        let old = try XCTUnwrap(control.pairing)
        XCTAssertTrue(control.copyPairing(old, to: clipboard))
        XCTAssertEqual(board.string(forType: .string), old.code)
        XCTAssertTrue(board.types?.contains(.init("org.nspasteboard.ConcealedType")) == true)
        board.clearContents()
        control.cancelPairing()
        XCTAssertFalse(control.copyPairing(old, to: clipboard))
        await drain(control)
        fixture.now.addTimeInterval(1)
        await control.beginPairing()?.value
        let current = try XCTUnwrap(control.pairing)
        XCTAssertFalse(control.copyPairing(old, to: clipboard))
        fixture.now.addTimeInterval(60)
        XCTAssertFalse(control.copyPairing(current, to: clipboard))
        XCTAssertNil(board.string(forType: .string))
        await control.refresh()
        await drain(control)
        XCTAssertNil(control.pairing)
        XCTAssertNil(fixture.pending)
        XCTAssertEqual(fixture.events.filter { $0 == "cancel" }.count, 2)
    }

    @MainActor func testPairingReplyAfterShutdownIsNeverDisplayed() async throws {
        let fixture = MobileFixture()
        fixture.running = true
        let control = MetalMobileControl(client: fixture, notifications: NotificationCenter())
        defer { control.detach() }
        await control.refresh()
        control.onSheetUpdate = { [weak control] in
            XCTAssertNil(control?.pairing, "Displayed an unverified reply during shutdown")
        }
        fixture.running = false
        fixture.warning = .pending
        let request = try XCTUnwrap(control.beginPairing())
        await request.value
        XCTAssertNotNil(fixture.pending)
        XCTAssertEqual(control.warning, .pending)
        XCTAssertTrue(control.readyToDetach)
        fixture.warning = nil
        await control.refresh()
        XCTAssertNil(control.warning)
        XCTAssertNil(control.error)
    }

    @MainActor func testAutomaticShutdownWarnsInSheetAndClearsAfterRestart() async throws {
        _ = NSApplication.shared
        let fixture = MobileFixture()
        fixture.running = true
        let control = MetalMobileControl(client: fixture, notifications: NotificationCenter())
        let parent = NSWindow(contentRect: .init(x: 0, y: 0, width: 650, height: 660),
                              styleMask: [.titled], backing: .buffered, defer: false)
        parent.alphaValue = 0
        parent.orderFront(nil)
        defer { control.detach(); parent.orderOut(nil) }
        await control.refresh()
        await control.beginPairing()?.value
        XCTAssertNotNil(control.pairing)
        let sheet = MetalMobileSheet(control: control)
        sheet.present(parent: parent)
        let root = try XCTUnwrap(parent.attachedSheet?.contentView)
        func shows(_ message: String) -> Bool {
            root.subviews.compactMap { $0 as? NSTextField }.contains { $0.stringValue == message }
        }
        fixture.running = false
        fixture.warning = .pending
        await control.refresh()
        XCTAssertNil(control.pairing)
        XCTAssertTrue(shows(MobileStatus.ShutdownWarning.pending.message))
        XCTAssertNil(control.beginPairing())
        fixture.warning = .unconfirmed
        let deadline = ContinuousClock.now + .seconds(3)
        while control.warning == .pending, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(shows(MobileStatus.ShutdownWarning.unconfirmed.message))
        XCTAssertFalse(control.statusUnavailable)
        XCTAssertTrue(control.readyToDetach)
        await control.start(address: fixture.origin, proxyPort: "8787", consent: .init(allProjects: true))
        XCTAssertTrue(control.running)
        XCTAssertNil(control.warning)
        XCTAssertFalse(shows(MobileStatus.ShutdownWarning.unconfirmed.message))
        XCTAssertNil(control.pairing)
    }

    @MainActor
    func testValidationRecoveryAndDeviceRevocation() async throws {
        let fixture = MobileFixture()
        let control = MetalMobileControl(client: fixture)
        defer { control.detach() }
        await control.start(address: fixture.origin, proxyPort: "8787", consent: .init(approvals: true))
        XCTAssertFalse(control.running)
        XCTAssertTrue(fixture.events.isEmpty)
        for invalid in ["0", "65536", ""] {
            await control.start(address: fixture.origin, proxyPort: invalid, consent: .init(allProjects: true, approvals: true))
            XCTAssertNotNil(control.error)
        }
        await control.start(address: "http://phone.example.invalid", proxyPort: nil, consent: .init(allProjects: true))
        XCTAssertNotNil(control.error)
        XCTAssertTrue(fixture.events.isEmpty)
        await control.start(address: " \(fixture.origin)/ ", proxyPort: "8787", consent: .init(allProjects: true))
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
        fixture.nextIssue = { [weak control] in
            guard let control else { return }
            notifications.post(name: NSApplication.willResignActiveNotification, object: nil)
            XCTAssertNil(control.pairing)
            let timedOut = await control.prepareToDetach(timeout: .zero)
            XCTAssertFalse(timedOut)
        }
        let issuance = try XCTUnwrap(control.beginPairing(duration: .sevenDays))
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
        XCTAssertFalse(ready)
        XCTAssertTrue(control.cancellationPending)
        XCTAssertEqual(fixture.events, ["issue-168", "cancel"])
        XCTAssertNil(fixture.pending)
        fixture.unavailable = false
        await control.refresh()
        XCTAssertTrue(control.readyToDetach)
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
        XCTAssertEqual(qr(control.origin, code, true), fixture.origin + "/#code=TESTONLY")
        XCTAssertEqual(qr(control.origin, MobilePairing(code: "OLD", expiresAt: .distantPast), true), fixture.origin)
        fixture.pending = nil
        await control.refresh()
        XCTAssertNil(control.pairing)
        XCTAssertEqual(qr(control.origin, control.pairing, true), fixture.origin)
    }
}

extension MetalMobileTests {
    private func device(id: UUID = UUID(), native: Bool = true, enabled: Bool = false,
                        paired: Int = 100, expiry: Date = .distantFuture,
                        lastSeen: Date = Date(timeIntervalSinceReferenceDate: 120)) throws -> MobileDevice {
        let data = try JSONSerialization.data(withJSONObject: [
            "id": id.uuidString, "name": "Same name", "duration": 168, "pairedAt": paired,
            "expiresAt": expiry.timeIntervalSinceReferenceDate, "lastSeen": lastSeen.timeIntervalSinceReferenceDate,
            "isNative": native, "allowsTerminal": enabled
        ])
        return try JSONDecoder().decode(MobileDevice.self, from: data)
    }

    @MainActor func testTerminalRechecksNativePairingBeforeGrant() async throws {
        let fixture = MobileFixture()
        fixture.running = true
        let native = try device()
        fixture.devices = [native]
        let control = MetalMobileControl(client: fixture)
        defer { control.detach() }
        await control.refresh()
        let grant = try XCTUnwrap(TerminalGrant(native))
        XCTAssertEqual(grant.shortID, String(native.id.uuidString.prefix(8)))
        XCTAssertNil(try TerminalGrant(device(native: false)))
        XCTAssertNil(try TerminalGrant(device(enabled: true)))
        for changed in try [device(), device(id: native.id, paired: 101), device(id: native.id, native: false),
                            device(id: native.id, expiry: .distantPast), device(id: native.id, enabled: true)] {
            fixture.devices = [changed]
            control.allowTerminal(grant)
            _ = await control.prepareToDetach()
            XCTAssertNotNil(control.error)
            XCTAssertTrue(fixture.events.isEmpty)
        }
        fixture.devices = [native]
        control.allowTerminal(grant)
        _ = await control.prepareToDetach()
        control.disableTerminal(native.id)
        _ = await control.prepareToDetach()
        XCTAssertEqual(fixture.events, ["terminal-true-\(native.id)", "terminal-false-\(native.id)"])
    }

    @MainActor func testSetupRequiresScopeAndKeepsApprovalsSeparate() async throws {
        _ = NSApplication.shared
        let fixture = MobileFixture()
        let control = MetalMobileControl(client: fixture, notifications: NotificationCenter())
        let parent = NSWindow(contentRect: .init(x: 0, y: 0, width: 650, height: 660),
                              styleMask: [.titled], backing: .buffered, defer: false)
        parent.alphaValue = 0
        parent.orderFront(nil)
        defer { control.detach(); parent.orderOut(nil) }
        let sheet = MetalMobileSheet(control: control)
        sheet.present(parent: parent)
        let buttons = sheet.subviews.compactMap { $0 as? NSButton }
        let start = try XCTUnwrap(buttons.first { $0.title == "Start Mobile Control" })
        let scope = try XCTUnwrap(buttons.first { $0.title.contains("current and future") })
        let approvals = try XCTUnwrap(buttons.first { $0.title.contains("command approvals") })
        XCTAssertEqual(scope.state, .off)
        XCTAssertEqual(approvals.state, .off)
        let address = try XCTUnwrap(sheet.subviews.compactMap { $0 as? NSTextField }.first { $0.placeholderString != nil })
        address.stringValue = fixture.origin
        sheet.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        XCTAssertTrue(start is MetalButton)
        XCTAssertTrue(address is MetalField)
        XCTAssertTrue(sheet.subviews.contains { $0 is MetalSegments })
        try capture(try XCTUnwrap(parent.attachedSheet), "setup")
        XCTAssertFalse(start.isEnabled)
        scope.performClick(nil)
        XCTAssertTrue(start.isEnabled)
        XCTAssertEqual(approvals.state, .off)
        XCTAssertTrue(fixture.events.isEmpty)
    }

    @MainActor func testTerminalDialogRequiresExplicitConsentAndDetachesWithSheet() async throws {
        _ = NSApplication.shared
        let fixture = MobileFixture()
        fixture.running = true
        let native = try device()
        fixture.devices = [native]
        let control = MetalMobileControl(client: fixture, notifications: NotificationCenter())
        let parent = NSWindow(contentRect: .init(x: 0, y: 0, width: 650, height: 660),
                              styleMask: [.titled], backing: .buffered, defer: false)
        parent.alphaValue = 0
        parent.orderFront(nil)
        defer { control.detach(); parent.orderOut(nil) }
        await control.refresh()
        let sheet = MetalMobileSheet(control: control)
        sheet.present(parent: parent)
        let panel = try XCTUnwrap(parent.attachedSheet)
        func prompt() throws -> NSWindow {
            let rows = try XCTUnwrap(sheet.subviews.compactMap { ($0 as? NSScrollView)?.documentView }.first)
            let toggle = try XCTUnwrap(rows.subviews.compactMap { $0 as? NSButton }.first { $0.title == "Terminal" })
            toggle.performClick(nil)
            XCTAssertEqual(toggle.state, .off)
            let dialog = try XCTUnwrap(panel.attachedSheet)
            XCTAssertTrue(dialog.title.contains(native.shortID))
            XCTAssertNil(dialog.defaultButtonCell)
            return dialog
        }
        func waitUntil(_ done: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while !done(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertTrue(done())
        }
        for action in ["Cancel", "Allow Terminal"] {
            let child = try prompt()
            if action == "Cancel" { try capture(child, "terminal-consent") }
            let buttons = try XCTUnwrap(child.contentView).subviews.compactMap { $0 as? NSButton }
            XCTAssertTrue(fixture.events.isEmpty)
            try XCTUnwrap(buttons.first { $0.title == action }).performClick(nil)
            try await waitUntil { panel.attachedSheet == nil && (action == "Cancel" || !fixture.events.isEmpty) }
        }
        XCTAssertEqual(fixture.events, ["terminal-true-\(native.id)"])
        try await waitUntil { !control.busy }
        let pending = try prompt()
        control.detach()
        try await waitUntil { parent.attachedSheet == nil && pending.sheetParent == nil }
        XCTAssertEqual(fixture.events, ["terminal-true-\(native.id)"])
    }

    @MainActor func testDeviceListAndBackgroundWarningInAttachedSheet() async throws {
        _ = NSApplication.shared
        let fixture = MobileFixture()
        fixture.running = true
        let now = Date()
        fixture.devices = try [(true, false), (false, false), (true, true)].enumerated().map { index, kind in
            let seen = now.addingTimeInterval(-Double(index + 1) * 600)
            return try device(native: kind.0, enabled: kind.1, paired: Int(seen.timeIntervalSinceReferenceDate) - 3600,
                              expiry: seen.addingTimeInterval(7 * 86400), lastSeen: seen)
        }
        let control = MetalMobileControl(client: fixture, notifications: NotificationCenter())
        let parent = NSWindow(contentRect: .init(x: 0, y: 0, width: 650, height: 560),
                              styleMask: [.titled], backing: .buffered, defer: false)
        parent.alphaValue = 0
        parent.orderFront(nil)
        defer { control.detach(); parent.orderOut(nil) }
        await control.refresh()
        let sheet = MetalMobileSheet(control: control)
        sheet.present(parent: parent)
        let deadline = ContinuousClock.now + .seconds(2)
        while parent.attachedSheet == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(sheet.window)
        XCTAssertTrue(sheet.subviews.contains { $0 is MetalPicker })
        try capture(try XCTUnwrap(sheet.window), "devices")
        XCTAssertTrue(sheet.window === parent.attachedSheet)
        let labels = sheet.subviews.compactMap { ($0 as? NSTextField)?.stringValue }
        XCTAssertTrue(labels.contains("Paired devices (3)"))
        XCTAssertTrue(labels.contains("Review commands on this Mac"))
        XCTAssertTrue(labels.contains { $0.contains("runs in the background") })
        let rows = try XCTUnwrap(sheet.subviews.compactMap { ($0 as? NSScrollView)?.documentView }.first)
        let buttons = rows.subviews.compactMap { $0 as? NSButton }
        let revoke = buttons.filter { $0.title == "Revoke" }
        XCTAssertEqual(revoke.compactMap { $0.identifier?.rawValue }, fixture.devices.map { $0.id.uuidString })
        let terminal = buttons.filter { $0.title == "Terminal" }
        XCTAssertEqual(terminal.map(\.state), [.off, .on])
        XCTAssertEqual(terminal.compactMap { $0.identifier?.rawValue }, fixture.devices.filter(\.isNative).map { $0.id.uuidString })
        XCTAssertTrue(fixture.events.isEmpty)
    }
}

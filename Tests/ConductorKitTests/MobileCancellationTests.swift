import AppKit
import XCTest
@testable import ConductorCore
@testable import ConductorKit

@MainActor
private final class PairingService: MacMobileService {
    var now = Date(timeIntervalSinceReferenceDate: 1000)
    var challenge: Date?
    var loseIssueReply = false
    var loseStatus = false
    var failStop = false
    var failCancel = false
    var retainChallenge = false
    var cancellations = 0
    var nextStatus: (() async -> Void)?
    var nextIssue: (() async -> Void)?
    var running = true
    var warning: MobileStatus.ShutdownWarning?
    var allowRestart = false

    func status() async throws -> MobileStatus {
        let snapshot = MobileStatus(running: running, origin: "https://fixture.invalid", localPort: 8787,
                                    allowsApprovals: false, devices: [], pairingExpiresAt: challenge, warning: warning)
        let hook = nextStatus
        nextStatus = nil
        await hook?()
        if loseStatus { throw ConductorError("Status unavailable") }
        return snapshot
    }

    func issuePairing(duration: MobileSessionDuration) async throws -> MobilePairing {
        let expires = now.addingTimeInterval(300)
        challenge = expires
        await nextIssue?()
        if loseIssueReply { throw ConductorError("Lost reply") }
        return MobilePairing(code: "FIXTURE", expiresAt: expires)
    }

    func cancelPairing() async throws {
        cancellations += 1
        if failCancel { throw ConductorError("Cancellation failed") }
        if !retainChallenge { challenge = nil }
    }

    func stop() async throws {
        if failStop { throw ConductorError("Stop failed") }
        running = false
        challenge = nil
    }

    func start(origin: String, port: UInt16, identity: SecIdentity?, approvals: Bool) async throws -> MobileStatus {
        guard allowRestart else { throw ConductorError("Unexpected start") }
        warning = nil
        challenge = nil
        running = true
        return try await status()
    }
    func revoke(_ id: UUID) async throws { XCTFail("Unexpected revoke") }
    func setTerminal(_ enabled: Bool, for deviceID: UUID) async throws { XCTFail("Unexpected grant") }
}

final class MobileCancellationTests: XCTestCase {
    @MainActor private func makeControl(_ service: PairingService) async -> MacMobileControl {
        let control = MacMobileControl(client: service, now: { service.now })
        await control.refresh()
        return control
    }

    @MainActor private func drain(_ control: MacMobileControl) async {
        for _ in 0..<1000 where control.busy { await Task.yield() }
        XCTAssertFalse(control.busy)
    }

    @MainActor func testAutomaticStopKeepsPollingUntilHostRespondsAndAllowsRestart() async throws {
        let service = PairingService()
        let control = await makeControl(service)
        defer { control.detach() }
        await control.beginPairing()?.value
        XCTAssertNotNil(control.pairing)
        service.running = false
        service.warning = .pending
        await control.refresh()
        XCTAssertEqual(control.warning, .pending)
        XCTAssertNil(control.pairing)
        XCTAssertNil(control.error)
        XCTAssertTrue(control.readyToDetach)
        XCTAssertNil(control.beginPairing())
        service.warning = .unconfirmed
        let deadline = ContinuousClock.now + .seconds(3)
        while control.warning == .pending, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(control.warning, .unconfirmed)
        XCTAssertFalse(control.statusUnavailable)
        service.allowRestart = true
        await control.start(address: "https://fixture.invalid", proxyPort: "8787", consent: .init(allProjects: true))
        XCTAssertTrue(control.running)
        XCTAssertNil(control.warning)
        XCTAssertNil(control.error)
        XCTAssertNil(control.pairing)
    }

    @MainActor func testCopyRequiresCurrentVisibleUnexpiredCodeAndUsesPrivateBoard() async throws {
        let service = PairingService()
        let control = await makeControl(service)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let clipboard = PrivateClipboard(board: board, notifications: NotificationCenter())
        await control.beginPairing()?.value
        let displayed = try XCTUnwrap(control.pairing)
        XCTAssertTrue(control.copyPairing(displayed, to: clipboard))
        XCTAssertEqual(board.string(forType: .string), displayed.code)
        XCTAssertTrue(board.types?.contains(.init("org.nspasteboard.ConcealedType")) == true)
        XCTAssertTrue(board.types?.contains(.init("org.nspasteboard.TransientType")) == true)
        board.clearContents()
        control.cancelPairing()
        XCTAssertFalse(control.copyPairing(displayed, to: clipboard))
        await drain(control)
        service.now.addTimeInterval(1)
        await control.beginPairing()?.value
        XCTAssertFalse(control.copyPairing(displayed, to: clipboard))
        let current = try XCTUnwrap(control.pairing)
        service.now.addTimeInterval(300)
        XCTAssertFalse(control.copyPairing(current, to: clipboard))
        XCTAssertNil(board.string(forType: .string))
    }

    @MainActor func testStatusLossHidesCodeAndCancellationRequiresConfirmation() async {
        let service = PairingService()
        let control = await makeControl(service)
        await control.beginPairing()?.value
        XCTAssertNotNil(control.pairing)
        service.loseStatus = true
        service.failCancel = true
        await control.refresh()
        XCTAssertNil(control.pairing)
        await drain(control)
        XCTAssertTrue(control.statusUnavailable)
        XCTAssertTrue(control.cancellationPending)
        XCTAssertFalse(control.readyToDetach)
        XCTAssertNil(control.beginPairing())
        service.failCancel = false
        control.cancelPairing()
        await drain(control)
        XCTAssertEqual(service.cancellations, 2)
        XCTAssertNil(service.challenge)
        XCTAssertTrue(control.cancellationPending)
        service.loseStatus = false
        await control.refresh()
        XCTAssertTrue(control.readyToDetach)
    }

    @MainActor func testLostIssuanceReplyCannotBeReplacedBeforeRetry() async {
        let service = PairingService()
        let control = await makeControl(service)
        service.loseIssueReply = true
        service.retainChallenge = true
        await control.beginPairing()?.value
        XCTAssertEqual(service.cancellations, 1)
        XCTAssertNil(control.pairing)
        XCTAssertNotNil(control.error)
        XCTAssertTrue(control.cancellationPending)
        XCTAssertFalse(control.readyToDetach)
        XCTAssertNil(control.beginPairing())
        service.retainChallenge = false
        control.cancelPairing()
        await drain(control)
        XCTAssertTrue(control.readyToDetach)
        XCTAssertNil(control.error)
    }

    @MainActor func testFailedStopAndFailedCancellationRetainRetry() async {
        let service = PairingService()
        let control = await makeControl(service)
        await control.beginPairing()?.value
        service.failStop = true
        service.failCancel = true
        await control.stop()
        XCTAssertTrue(control.running)
        XCTAssertNil(control.pairing)
        XCTAssertTrue(control.cancellationPending)
        XCTAssertEqual(service.cancellations, 1)
        XCTAssertNil(control.beginPairing())
        service.failStop = false
        await control.stop()
        XCTAssertFalse(control.running)
        XCTAssertTrue(control.readyToDetach)
    }

    @MainActor func testStatusTimeoutDuringIssuanceDiscardsLateCode() async {
        let service = PairingService()
        let control = await makeControl(service)
        service.nextIssue = { [weak control] in control?.markStatusUnavailable() }
        await control.beginPairing()?.value
        await drain(control)
        XCTAssertNil(control.pairing)
        XCTAssertEqual(service.cancellations, 1)
        XCTAssertTrue(control.readyToDetach)
    }

    @MainActor func testLateStatusCannotRedisplayCancelledCode() async {
        let service = PairingService()
        let control = await makeControl(service)
        service.nextStatus = { [weak control] in
            guard let control else { return }
            XCTAssertNil(control.pairing)
            control.cancelPairing()
            await self.drain(control)
        }
        await control.beginPairing()?.value
        XCTAssertNil(control.pairing)
        XCTAssertNil(service.challenge)
        XCTAssertEqual(service.cancellations, 1)
        XCTAssertTrue(control.readyToDetach)
    }

    @MainActor func testExpiredCodeAndOrphanedChallengeAreCancelled() async {
        let service = PairingService()
        let control = await makeControl(service)
        await control.beginPairing()?.value
        XCTAssertNil(control.beginPairing())
        service.now.addTimeInterval(300)
        await control.refresh()
        await drain(control)
        XCTAssertNil(control.pairing)
        XCTAssertEqual(service.cancellations, 1)
        service.challenge = service.now.addingTimeInterval(90)
        service.failCancel = true
        await control.refresh()
        await drain(control)
        XCTAssertTrue(control.cancellationPending)
        XCTAssertFalse(control.readyToDetach)
        XCTAssertEqual(service.cancellations, 2)
        service.challenge = nil
        await control.refresh()
        XCTAssertTrue(control.readyToDetach)
    }
}

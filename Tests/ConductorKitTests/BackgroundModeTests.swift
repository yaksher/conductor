import AppKit
import ServiceManagement
import XCTest
@testable import ConductorCore
@testable import ConductorKit

final class BackgroundModeTests: XCTestCase {
    // Never touch the machine's real LaunchAgents, preferences or daemon sockets.
    private final class Registration: BackgroundRegistration {
        var status: SMAppService.Status = .notRegistered
        var isPackaged = false
        var result: SMAppService.Status = .enabled
        var registerError: Error?
        var unregisterError: Error?
        var registrations = 0
        var removals = 0
        var fallbacks = 0
        func startFallback() { fallbacks += 1 }
        var starts = 0
        var restarts = 0
        func restartMenu() async throws { restarts += 1 }
        func startIfNeeded() { starts += 1 }

        func register() throws {
            registrations += 1
            if let registerError { throw registerError }
            status = result
        }

        func unregister() async throws {
            removals += 1
            if let unregisterError { throw unregisterError }
            status = .notRegistered
        }
    }

    @MainActor
    func testRestartRequiresForegroundAndConsentAndWaitsForMenu() async {
        let registration = Registration()
        registration.status = .enabled
        registration.isPackaged = true
        var foreground = false
        var menu = false
        let mode = BackgroundMode(service: registration, menuConnected: { menu },
                                  appConnected: { foreground }, timeout: .zero)
        await mode.restart()
        XCTAssertEqual(registration.restarts, 0)
        XCTAssertNotNil(mode.issue)
        foreground = true
        await mode.restart()
        XCTAssertFalse(mode.ready)
        XCTAssertEqual(registration.restarts, 1)
        menu = true
        await mode.restart()
        XCTAssertTrue(mode.ready)
        registration.status = .requiresApproval
        await mode.restart()
        XCTAssertEqual(registration.restarts, 2)
        XCTAssertEqual(registration.starts + registration.registrations + registration.removals, 0)
    }

    @MainActor
    func testMenuWaitsForRegistrationButNeverRunsWithoutApproval() async {
        var states = [SMAppService.Status.notFound, .notRegistered, .enabled].makeIterator()
        let enabled = await BackgroundAgent.waitForApproval { states.next() ?? .requiresApproval }
        XCTAssertTrue(enabled)
        let missing = await BackgroundAgent.waitForApproval(timeout: .zero) { .notRegistered }
        XCTAssertFalse(missing)
        var reads = 0
        let denied = await BackgroundAgent.waitForApproval {
            reads += 1
            return reads == 1 ? .requiresApproval : .enabled
        }
        XCTAssertFalse(denied)
        XCTAssertEqual(reads, 1)
    }

    @MainActor
    func testOneStartPerOutageNeverReRegistersOrStartsAfterRevocation() async {
        let registration = Registration()
        registration.status = .enabled
        var connected = false
        let mode = BackgroundMode(service: registration, menuConnected: { connected }, timeout: .zero)
        await mode.checkConnection()
        await mode.checkConnection()
        await mode.prepare(allowRegistration: false)
        XCTAssertEqual(registration.starts, 1)
        connected = true
        await mode.checkConnection()
        connected = false
        await mode.checkConnection()
        XCTAssertEqual(registration.starts, 2)
        registration.status = .requiresApproval
        await mode.checkConnection()
        XCTAssertEqual(registration.starts, 2)
        XCTAssertEqual(registration.registrations + registration.removals, 0)
    }

    @MainActor
    func testRepairRequiresBothForegroundLeasesAndCurrentConsent() async {
        let registration = Registration()
        registration.status = .enabled
        registration.isPackaged = true
        var foreground = false
        var revoke = false
        let mode = BackgroundMode(service: registration, menuConnected: { true }, appConnected: {
            if revoke { registration.status = .requiresApproval }
            return foreground
        })
        await mode.repair()
        XCTAssertNotNil(mode.issue)
        XCTAssertEqual(registration.removals, 0)
        foreground = true
        revoke = true
        await mode.repair()
        XCTAssertEqual(registration.removals + registration.registrations, 0)
        registration.status = .enabled
        revoke = false
        await mode.repair()
        XCTAssertEqual(registration.removals, 1)
        XCTAssertEqual(registration.registrations, 1)
        XCTAssertTrue(mode.ready)
    }

    @MainActor
    func testFirstRegistrationCanProceedWhenTheBundledAgentIsNotYetKnownToMacOS() async {
        let registration = Registration()
        registration.status = .notFound
        let mode = BackgroundMode(service: registration, menuConnected: { true })
        XCTAssertFalse(mode.canRegister)
        await mode.prepare(allowRegistration: true)
        XCTAssertEqual(registration.registrations, 0)
        registration.isPackaged = true
        XCTAssertTrue(mode.canRegister)
        await mode.prepare(allowRegistration: false)
        XCTAssertEqual(registration.registrations, 0)
        let result = await mode.handoff(allowRegistration: true) { true }
        XCTAssertEqual(result, .ready)
        XCTAssertEqual(registration.registrations, 1)
    }

    @MainActor
    func testNoAutomaticRegistrationOrHandoffWhenOffOrMissing() async {
        for status in [SMAppService.Status.notRegistered, .notFound, .requiresApproval] {
            let registration = Registration()
            registration.status = status
            let mode = BackgroundMode(service: registration, menuConnected: {
                XCTFail("No approved agent")
                return false
            })
            await mode.checkConnection()
            let result = await mode.handoff(allowRegistration: false) { XCTFail("No handoff"); return true }
            XCTAssertEqual(result, .unavailable)
            XCTAssertFalse(result.canQuitAnyway)
            XCTAssertFalse(mode.enabled)
            XCTAssertFalse(mode.ready)
            XCTAssertEqual(registration.registrations, 0)
        }
    }

    @MainActor
    func testExplicitOptInWaitsForMenuThenVerifiesLeasesAgainAfterDrain() async {
        let registration = Registration()
        var events = [String]()
        let mode = BackgroundMode(service: registration, menuConnected: {
            events.append("probe")
            return events.count > 1
        })
        let result = await mode.handoff(allowRegistration: true) {
            events.append("drain")
            return true
        }
        XCTAssertEqual(result, .ready)
        XCTAssertEqual(events, ["probe", "probe", "drain", "probe"])
        XCTAssertEqual(registration.registrations, 1)
        XCTAssertTrue(mode.ready)
        XCTAssertNil(mode.explanation)
        _ = await mode.prepare(allowRegistration: true)
        XCTAssertEqual(registration.registrations, 1)
    }

    @MainActor
    func testPendingApprovalAndLaterRevocationNeverAutoRegisterOrDetach() async {
        let registration = Registration()
        registration.result = .requiresApproval
        let mode = BackgroundMode(service: registration, menuConnected: { true })
        let pending = await mode.handoff(allowRegistration: true) { XCTFail("Pending approval"); return true }
        XCTAssertEqual(pending, .unavailable)
        XCTAssertFalse(mode.enabled)
        XCTAssertNotNil(mode.explanation)
        registration.status = .enabled
        await mode.checkConnection()
        XCTAssertTrue(mode.ready)
        let revoked = await mode.handoff(allowRegistration: false) {
            registration.status = .requiresApproval
            return true
        }
        XCTAssertEqual(revoked, .unavailable)
        XCTAssertFalse(revoked.canQuitAnyway)
        XCTAssertFalse(mode.enabled)
        XCTAssertFalse(mode.ready)
        _ = await mode.prepare(allowRegistration: true)
        XCTAssertEqual(registration.registrations, 1)
        await mode.disable()
        XCTAssertEqual(registration.removals, 1)
        XCTAssertEqual(mode.status, .notRegistered)
    }

    @MainActor
    func testDeniedRegistrationAndFailedUnregisterReflectActualStatus() async {
        let registration = Registration()
        registration.registerError = ConductorError("Denied")
        let mode = BackgroundMode(service: registration, menuConnected: { true }, appConnected: { true })
        let result = await mode.handoff(allowRegistration: true) { XCTFail("Denied"); return true }
        XCTAssertEqual(result, .unavailable)
        XCTAssertFalse(mode.enabled)
        XCTAssertEqual(mode.explanation, "Denied")
        registration.registerError = nil
        await mode.prepare(allowRegistration: true)
        registration.unregisterError = ConductorError("Busy")
        await mode.disable()
        XCTAssertEqual(mode.explanation, "Busy")
        XCTAssertTrue(mode.enabled)
        registration.unregisterError = nil
        await mode.disable()
        XCTAssertFalse(mode.enabled)
        XCTAssertFalse(mode.ready)
        XCTAssertNil(mode.explanation)
    }

    @MainActor
    func testUnreachableServicesRequireExplicitConsentToInterrupt() async {
        let registration = Registration()
        registration.status = .enabled
        let mode = BackgroundMode(service: registration, menuConnected: { false },
                                  appConnected: { false }, timeout: .zero)
        let result = await mode.handoff(allowRegistration: false) { XCTFail("No menu"); return true }
        XCTAssertEqual(result, .disconnected)
        XCTAssertTrue(result.canQuitAnyway)
        XCTAssertNotNil(mode.explanation)
        await mode.disable()
        XCTAssertTrue(mode.enabled)
        XCTAssertEqual(registration.removals, 0)
        await mode.disable { true }
        XCTAssertEqual(registration.removals, 1)
        XCTAssertFalse(mode.enabled)
    }

    @MainActor
    func testLostMenuConnectionOrUnfinishedMobileCommandPreventsAutomaticHandoff() async {
        let registration = Registration()
        registration.status = .enabled
        var connected = true
        let mode = BackgroundMode(service: registration, menuConnected: { connected })
        let disconnected = await mode.handoff(allowRegistration: false) {
            connected = false
            return true
        }
        XCTAssertEqual(disconnected, .disconnected)
        XCTAssertFalse(mode.ready)
        connected = true
        let busy = await mode.handoff(allowRegistration: false) { false }
        XCTAssertEqual(busy, .mobileBusy)
        XCTAssertTrue(busy.canQuitAnyway)
    }

    @MainActor
    private func project(_ initial: ProjectSnapshot = .init(),
                         dispatch: @escaping @Sendable (ProjectRPC) async throws -> ProjectReply) -> ProjectWindow {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let client = ProjectClient(location: ProjectLocation(root: root), initialSnapshot: initial,
                                   events: AsyncStream { $0.finish() }, dispatch: dispatch)
        return ProjectWindow(client: client)
    }

    @MainActor
    func testHostedWithoutGuestsAndReservedSideRepliesCountAcrossAllProjects() throws {
        var hosted = ProjectSnapshot()
        hosted.multiplayer.mode = .hosting
        var replies = ProjectSnapshot()
        replies.reservedSubagentCount = 1
        let studio = Studio()
        studio.projects["host"] = project(hosted) { _ in .ok }
        XCTAssertTrue(try XCTUnwrap(QuitReview(studio: studio).interruption).contains("hosting"))
        studio.projects["reply"] = project(replies) { _ in .ok }
        let review = QuitReview(studio: studio)
        XCTAssertTrue(review.hosting)
        XCTAssertEqual(review.active, 1)
        XCTAssertNotNil(QuitReview(mobile: true).interruption)
        XCTAssertNil(review.unsaved)
    }

    @MainActor
    func testDraftAndSettingsWarningsAreIndependentOfServiceContinuity() throws {
        let studio = Studio()
        let window = project { _ in .ok }
        studio.projects["draft"] = window
        window.draft.files = [URL(fileURLWithPath: "/sample.txt")]
        window.sheet = .settings(.project)
        window.settingsDraft?.settings.memory = "Unsaved change"
        let review = QuitReview(studio: studio)
        XCTAssertNil(review.interruption)
        let warning = try XCTUnwrap(review.unsaved)
        XCTAssertTrue(warning.contains("1 unsent draft"))
        XCTAssertTrue(warning.contains("project settings"))
        XCTAssertNotNil(QuitReview(sending: true).unsaved)
    }

    @MainActor
    func testQuitDuringAndJustAfterHostingRPCWithStaleSoloSnapshot() async throws {
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let window = project { request in
            switch request {
            case .hostMultiplayer:
                signal.finish()
                for await _ in gate {}
                return .ok
            case .snapshot:
                var snapshot = ProjectSnapshot()
                snapshot.multiplayer.mode = .hosting
                return .snapshot(snapshot)
            default: throw ConductorError("Unexpected request")
            }
        }
        let studio = Studio()
        studio.projects["host"] = window
        let hosting = Task { try await window.client.hostMultiplayer(name: "Test") }
        for await _ in started {}
        let pending = await QuitReview.checked(studio: studio)
        XCTAssertEqual(window.snapshot.multiplayer.mode, .solo)
        XCTAssertTrue(pending.pending)
        XCTAssertNotNil(pending.interruption)
        release.finish()
        try await hosting.value
        XCTAssertFalse(window.client.hasPendingActivity)
        let hosted = await QuitReview.checked(studio: studio)
        XCTAssertTrue(hosted.hosting)
        XCTAssertNotNil(hosted.interruption)
    }

    @MainActor
    func testEmptyStudioChecksSharedHostBeforeSilentQuit() async {
        let studio = Studio()
        let idle = await QuitReview.checked(studio: studio, pairedActivity: { false })
        XCTAssertNil(idle.interruption)
        let busy = await QuitReview.checked(studio: studio, pairedActivity: { true })
        XCTAssertNotNil(busy.interruption)
        let failed = await QuitReview.checked(studio: studio, pairedActivity: { throw ConductorError("Unavailable") })
        XCTAssertTrue(failed.uncertain)
        let late = await QuitReview.checked(studio: nil, timeout: .milliseconds(20)) {
            try await Task.sleep(for: .seconds(5))
            return false
        }
        XCTAssertNotNil(late.interruption)
    }

    @MainActor
    func testOnlyVerifiedIdleProjectsCanStopSilently() async {
        let studio = Studio()
        studio.projects["idle"] = project { _ in .snapshot(ProjectSnapshot()) }
        let idle = await QuitReview.checked(studio: studio)
        XCTAssertNil(idle.interruption)
        studio.projects["missing"] = project { _ in
            try await Task.sleep(for: .seconds(10))
            return .snapshot(ProjectSnapshot())
        }
        let timeout = await QuitReview.checked(studio: studio, timeout: .milliseconds(25))
        XCTAssertTrue(timeout.uncertain)
        XCTAssertNotNil(timeout.interruption)
    }

    func testOnlyManagementAccessoryCountsAsLegacyMenu() {
        let helper = ConductorInstallation.executable("ConductorManagement")
        XCTAssertTrue(BackgroundAgent.isMenu(executable: helper, policy: .accessory))
        XCTAssertFalse(BackgroundAgent.isMenu(executable: helper, policy: .prohibited))
        XCTAssertFalse(BackgroundAgent.isMenu(executable: helper, policy: .regular))
        XCTAssertFalse(BackgroundAgent.isMenu(executable: ConductorInstallation.executable("Conductor"), policy: .accessory))
    }

    func testLaunchdAndFallbackShareOneMenuLock() throws {
        let support = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let path = try DaemonEndpoint(.management, support: support).path + ".menu"
        defer {
            try? FileManager.default.removeItem(atPath: path)
            try? FileManager.default.removeItem(at: URL(filePath: path).deletingLastPathComponent())
        }
        var owner = MenuInstance(support: support)
        XCTAssertNotNil(owner)
        withExtendedLifetime(owner) { XCTAssertNil(MenuInstance(support: support)) }
        owner = nil
        XCTAssertNotNil(MenuInstance(support: support))
    }

    @MainActor
    func testStaleJobFallsBackOnceUnlessConnectedOrRevoked() async throws {
        let jobs = (0..<3).map { _ in Registration() }
        var connected = false
        let modes = jobs.enumerated().map { index, job in
            job.status = .enabled
            job.isPackaged = true
            return BackgroundMode(service: job, menuConnected: { index == 1 && connected })
        }
        for mode in modes { await mode.checkConnection(); await mode.checkConnection() }
        connected = true
        jobs[2].status = .requiresApproval
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertEqual(jobs.map(\.starts), [1, 1, 1])
        XCTAssertEqual(jobs.map(\.fallbacks), [1, 0, 0])
        XCTAssertTrue(modes[1].ready)
        XCTAssertFalse(modes[2].enabled)
        XCTAssertTrue(jobs.allSatisfy { $0.registrations + $0.removals + $0.restarts == 0 })
    }

    @MainActor
    func testUncooperativeHostCannotDelayQuitOrDiscardDrafts() async {
        let studio = Studio()
        studio.projects["slow"] = project { _ in
            await Task.detached { try? await Task.sleep(for: .seconds(2)) }.value
            return .snapshot(ProjectSnapshot())
        }
        studio.projects["slow"]?.draft.files = [URL(filePath: "/draft.txt")]
        let start = ContinuousClock.now
        let review = await QuitReview.checked(studio: studio, timeout: .milliseconds(30))
        XCTAssertLessThan(start.duration(to: .now), .seconds(1))
        XCTAssertTrue(review.uncertain)
        XCTAssertNotNil(review.interruption)
        XCTAssertNotNil(review.unsaved)
    }

    @MainActor
    func testStalledFinalMenuProbeCannotApproveHandoff() async {
        let job = Registration()
        job.status = .enabled
        var drained = false
        let mode = BackgroundMode(service: job, menuConnected: {
            if drained { await Task.detached { try? await Task.sleep(for: .seconds(3)) }.value }
            return true
        })
        let start = ContinuousClock.now
        let result = await mode.handoff(allowRegistration: false) { drained = true; return true }
        XCTAssertLessThan(start.duration(to: .now), .seconds(2))
        XCTAssertEqual(result, .disconnected)
        XCTAssertFalse(mode.ready)
    }
}

import SwiftUI
import XCTest
@testable import ConductorMobile

private actor AppFixture: PhoneAPI {
    let project = PhoneProject(id: UUID().uuidString, name: "Field Notes", ready: true)
    private var connection: PhoneConnection?
    private var revocationFailure: PhoneClientError?

    func failRevocation(_ error: PhoneClientError) { revocationFailure = error }
    func restore() -> String? { connection?.origin }
    func info() -> PhoneConnection? { connection }
    func pair(origin: String, code: String, name: String) {
        connection = PhoneConnection(origin: origin, deviceName: name,
                                     expiresAt: Date().addingTimeInterval(3600), deviceID: UUID())
    }
    func projects() -> [PhoneProject] {
        [project, PhoneProject(id: "60D41329-4D65-4899-8A60-E0D21D5F87D5", name: "Observatory", ready: false)]
    }
    func send(_ request: MobileRequest, projectID: String) throws -> MobileResponse {
        guard projectID == project.id else { throw PhoneClientError.rejected(403) }
        let threads = [
            MobileThread(id: "main", name: "Conductor", role: "conductor", status: "Running",
                         revision: "1", paused: false, running: true, queued: 0, actions: []),
            MobileThread(id: "maps", name: "Map annotations", role: "worker", status: "Idle",
                         revision: "1", paused: false, running: false, queued: 0, actions: [])
        ]
        var result = MobileResponse(id: request.id)
        switch request.action {
        case .snapshot:
            result.snapshot = MobileSnapshot(project: project.name, ready: true, paused: false,
                threads: threads, tickets: [], approvals: [], truncated: false,
                capacity: [.init(role: "worker", running: 1, limit: 4)],
                usage: [.init(name: "Weekly", usedPercent: 32, resetsAt: nil)])
        case .history: result.history = []
        case .board: result.board = []
        default: throw PhoneClientError.rejected(400)
        }
        return result
    }
    func logout() throws {
        if let revocationFailure { throw revocationFailure }
        disconnect()
    }
    func disconnect() { connection = nil }
    func reconnect() {}
    func setActive(_ active: Bool) {}
}

final class AppSessionTests: XCTestCase {
    @MainActor
    func testFailedRevocationClearsLocalStateAndPreservesWarning() async throws {
        for failure in [PhoneClientError.offline, .rateLimited(1), .unauthorized, .invalidResponse] {
            let api = AppFixture()
            let session = AppSession(client: api)
            await session.restore()
            try await session.pair(XCTUnwrap(URL(string: "https://studio.example")), "fixture", "Tablet")
            await session.store.refresh()
            session.store.selectProject(api.project.id)
            await session.store.refresh()
            XCTAssertEqual(session.store.snapshot?.project, api.project.name)
            await api.failRevocation(failure)
            do { try await session.revoke(); XCTFail("Expected failed revocation") }
            catch { XCTAssertEqual(error as? PhoneClientError, failure) }
            XCTAssertNil(session.connection)
            XCTAssertNil(session.store.snapshot)
            XCTAssertNil(session.store.projectID)
            XCTAssertTrue(session.store.projects.isEmpty)
            session.store.reset()
            XCTAssertEqual(session.pairingNotice, "Couldn’t confirm revocation. Revoke this device on the Mac.")
        }
    }

    @MainActor
    func testRestoredProjectScreens() async throws {
        let api = AppFixture()
        await api.pair(origin: "https://studio.example", code: "fixture", name: "Tablet")
        let session = AppSession(client: api)
        await session.restore()
        await session.store.refresh()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: SessionRoot(session: session))
        window.isHidden = false
        defer { window.isHidden = true }
        for name in ["Projects", "Overview", "Terminal"] {
            if name == "Terminal" {
                session.store.selectProject(nil)
                window.rootViewController = UIHostingController(
                    rootView: NavigationStack { TerminalView() }.environment(session)
                )
            }
            if name == "Overview" {
                session.store.selectProject(api.project.id)
                await session.store.refresh()
                XCTAssertEqual(session.store.snapshot?.project, api.project.name)
            }
            try await Task.sleep(for: .milliseconds(450))
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                XCTAssertTrue(window.drawHierarchy(in: window.bounds, afterScreenUpdates: true))
            }
            let attachment = XCTAttachment(image: image)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}

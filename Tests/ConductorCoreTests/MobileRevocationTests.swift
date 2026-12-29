import Foundation
import XCTest
@testable import ConductorCore

/// Hold the engine at the point where a worker checkout has yielded it.
/// Host revocation must still invalidate the very same control synchronously.
private final class CheckoutGate: @unchecked Sendable {
    private let lock = NSLock()
    private let resume = DispatchSemaphore(value: 0)
    private var control: MobileControlSession?

    var waiting: Bool { lock.withLock { control != nil } }
    var revoked: Bool { lock.withLock { control?.valid == false } }

    func block(_ session: MobileControlSession) {
        lock.withLock { control = session }
        if resume.wait(timeout: .now() + 8) == .timedOut { XCTFail("Checkout gate timed out") }
    }

    func release() { resume.signal() }
}

private extension ProjectEngine {
    func gatedDispatch(_ request: MobileRequest, _ session: MobileControlSession, gate: CheckoutGate) async {
        // Like MobileOperationTests, enqueue work on this occupied actor.
        // It can only enter after delegate has yielded to Git.
        let blocked = Task {
            _ = self.state.conductor.id
            gate.block(session)
        }
        do {
            _ = try await mobileOperation(request, session: session)
            XCTFail("Registered a worker after revocation")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Dispatch changed. Refresh and try again.")
        }
        await blocked.value
    }
}

private actor FaultyMobileLink {
    enum Fault { case dropFirst, loseReply, noRevoke, disconnected }
    let host: HostMobileRPC
    let fault: Fault
    var revokes = 0
    var stops = 0
    var pulses = 0

    init(host: HostMobileRPC, fault: Fault) {
        self.host = host
        self.fault = fault
    }

    func send(_ request: HostMobileRequest) async throws -> Data {
        switch request.action {
        case .revoke:
            revokes += 1
            if fault == .loseReply && revokes == 1 {
                _ = try await host.call(request)
                throw DaemonTransportError.disconnected
            }
            if fault == .noRevoke || fault == .disconnected || (fault == .dropFirst && revokes == 1) {
                throw DaemonTransportError.disconnected
            }
        case .stop:
            stops += 1
            if fault == .disconnected { throw DaemonTransportError.disconnected }
        case .heartbeat: pulses += 1
        default: break
        }
        return try await host.call(request)
    }
}

@MainActor
final class MobileRevocationTests: XCTestCase {
    func testDroppedRevokeRetriesBeforeSuspendedDispatchCommits() async throws {
        try await exercise(.dropFirst)
    }

    func testLostAcknowledgementRetriesIdempotently() async throws {
        try await exercise(.loseReply)
    }

    func testPersistentRevokeFailureStopsListener() async throws {
        try await exercise(.noRevoke)
    }

    func testLostRevocationAndStopExpireHostDespiteValidation() async throws {
        try await exercise(.disconnected)
    }

    private func exercise(_ fault: FaultyMobileLink.Fault) async throws {
        let fixture = try ProjectFixture()
        let provider = TestProvider()
        let engine = try ProjectEngine(location: fixture.location, provider: { provider })
        addTeardownBlock {
            await engine.shutdown()
            withExtendedLifetime(fixture) {}
        }
        await engine.connect()
        let gate = CheckoutGate()
        defer { gate.release() }
        let host = HostMobileRPC(engine: engine, lifetime: fault == .disconnected ? .seconds(1.5) : .seconds(9)) {
            session, data, images in
            if let request = try? JSONDecoder().decode(MobileRequest.self, from: data), request.action == .dispatch {
                await engine.gatedDispatch(request, session, gate: gate)
                return Data()
            }
            return await session.handle(data, imageSubmission: images)
        }
        let link = FaultyMobileLink(host: host, fault: fault)
        let send: ManagementMobile.Host = { try await link.send($0) }
        let service = ManagementMobile(support: fixture.folder, host: send)
        let listener = ManagementMobile.Listener(support: fixture.folder, origin: "https://fixture.invalid",
                                                 localPort: nil, approvals: false, host: send)
        // Exercise management and host without binding sockets or pairing any phone.
        try await service.begin(listener)
        let client = MobileClient(service: service)
        let session = ForwardedMobileSession(send: listener.send)
        listener.authorities.append(session)
        _ = try await listener.send(.issue(session.id))
        struct Directory: Decodable {
            struct Project: Decodable { let id: UUID }
            let projects: [Project]
        }
        let directory = try JSONDecoder().decode(Directory.self, from: await session.projects())
        let project = try XCTUnwrap(directory.projects.first?.id)
        let snapshot = await session.handle(Data(#"{"action":"snapshot","id":"read"}"#.utf8),
                                            project: project, imageSubmission: false)
        let revision = try XCTUnwrap(JSONDecoder().decode(MobileResponse.self, from: snapshot).snapshot?.revision)
        let data = try JSONEncoder().encode(MobileRequest(id: "delegate", action: .dispatch,
                                                        revision: revision, text: "task", name: "Task", role: "worker"))
        let operation = Task { await session.handle(data, project: project, imageSubmission: false) }
        try await eventually { gate.waiting }
        try await service.heartbeat(listener)
        do {
            let expired = HostMobileRequest.Action.heartbeat(sentAt: ProcessInfo.processInfo.systemUptime - 2)
            _ = try await host.call(.init(listener: listener.id, action: expired))
            XCTFail("An old heartbeat extended the lease")
        } catch {}

        // Local invalidation also occurs on automatic expiry, logout and replay.
        session.invalidate()
        session.invalidate()
        XCTAssertFalse(session.valid)
        let pulse = Task { try await service.heartbeat(listener) }
        switch fault {
        case .dropFirst, .loseReply:
            try await client.revoke(session.id)
            try await pulse.value
            XCTAssertTrue(listener.authorities.isEmpty)
            let attempts = await link.revokes
            XCTAssertEqual(attempts, 2)
            XCTAssertTrue(gate.revoked)
            try await client.stop()
        case .noRevoke, .disconnected:
            do {
                try await client.revoke(session.id)
                XCTFail("Returned success despite missing acknowledgement")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains(fault == .disconnected
                              ? "in-flight action" : "stopped for all devices"), error.localizedDescription)
            }
            do { try await pulse.value; XCTFail("Extended a lease with an unconfirmed revocation") } catch {}
            let attempts = await link.revokes, stops = await link.stops, pulses = await link.pulses
            XCTAssertEqual(attempts, 3)
            XCTAssertEqual(stops, fault == .disconnected ? 3 : 1)
            XCTAssertEqual(pulses, 1)
            if fault == .disconnected {
                XCTAssertFalse(listener.authorities.isEmpty)
                do { try await client.revoke(session.id); XCTFail("Forgot uncertain revocation") } catch {}
                // Status checks are read-only. They cannot extend this lease.
                try await eventually(.seconds(4)) {
                    _ = try? await listener.send(.validate)
                    return gate.revoked
                }
            }
            XCTAssertTrue(gate.revoked)
        }
        gate.release()
        let result = await operation.value
        XCTAssertTrue(result.isEmpty)
        let state = await engine.snapshot().state
        XCTAssertEqual(state.agents.count, 1)
        XCTAssertTrue(state.workspaces.isEmpty)
    }

    func testAutomaticShutdownReportsPendingThenClearsAfterAcknowledgement() async throws {
        try await automaticShutdown(acknowledge: true)
    }

    func testAutomaticShutdownRetainsLostAcknowledgementUntilNewLease() async throws {
        try await automaticShutdown(acknowledge: false)
    }

    private func automaticShutdown(acknowledge: Bool) async throws {
        let (release, gate) = AsyncStream<Void>.makeStream()
        defer { gate.finish() }
        let send: ManagementMobile.Host = { request in
            switch request.action {
            case .begin: return Data()
            case .stop:
                for await _ in release { break }
                guard acknowledge else { throw DaemonTransportError.disconnected }
                return try DaemonRPC.encode(request.listener)
            default: throw DaemonTransportError.disconnected
            }
        }
        let service = ManagementMobile(host: send)
        let client = MobileClient(service: service)
        func makeListener() -> ManagementMobile.Listener {
            ManagementMobile.Listener(support: .temporaryDirectory, origin: "https://fixture.invalid",
                                      localPort: nil, approvals: false, host: send)
        }
        let listener = makeListener()
        try await service.begin(listener)
        let expired = ForwardedMobileSession(send: listener.send)
        listener.authorities.append(expired)
        expired.invalidate()
        // No user-initiated stop or revoke. Only the monitor observes expiry.
        let pulse = Task { try await service.heartbeat(listener) }
        try await eventually { listener.closing != nil }
        let pending = try await client.status()
        XCTAssertEqual(pending.warning, .pending)
        XCTAssertFalse(pending.running)
        XCTAssertTrue(pending.devices.isEmpty)
        XCTAssertNil(pending.pairingExpiresAt)
        gate.finish()
        do { try await pulse.value; XCTFail("Expected automatic closure") } catch {}
        for _ in 0..<2 {
            let stopped = try await client.status()
            XCTAssertFalse(stopped.running)
            XCTAssertEqual(stopped.warning, acknowledge ? nil : .unconfirmed)
            XCTAssertNil(stopped.pairingExpiresAt)
        }
        try await service.begin(makeListener())
        let replacement = try await client.status()
        XCTAssertNil(replacement.warning)
        service.stop()
    }

    func testStalledIPCAndWrongAcknowledgementAreBounded() async throws {
        let id = UUID()
        let wrong = await ForwardedMobileSession.confirm(.revoke(id), expecting: id, attempts: 1) { _ in
            try DaemonRPC.encode(UUID())
        }
        XCTAssertFalse(wrong)
        let start = ContinuousClock.now
        let stalled = await ForwardedMobileSession.confirm(.revoke(id), expecting: id, attempts: 1) { _ in
            try await Task.sleep(for: .seconds(15))
            return try DaemonRPC.encode(id)
        }
        XCTAssertFalse(stalled)
        XCTAssertLessThan(start.duration(to: .now), .seconds(3))
    }
}

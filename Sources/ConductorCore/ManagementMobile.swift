import Foundation
import Security

public struct MobileStatus: Codable, Sendable {
    public enum ShutdownWarning: String, Codable, Sendable {
        case pending, unconfirmed

        public var message: String {
            switch self {
            case .pending: "Mobile access stopped locally. Waiting for the host to confirm revocation."
            case .unconfirmed: "Mobile access stopped locally. The host did not confirm revocation. An in-flight action may still complete."
            }
        }
    }

    public let running: Bool
    public let origin: String
    public let localPort: UInt16?
    public let allowsApprovals: Bool
    public let devices: [MobileDevice]
    public let pairingExpiresAt: Date?
    public internal(set) var warning: ShutdownWarning?

    static let stopped = Self(running: false, origin: "", localPort: nil, allowsApprovals: false,
                              devices: [], pairingExpiresAt: nil)
}

private struct MobileCommand: Codable, Sendable {
    // An older app only requested consent for its current project. Fail
    // decoding in either direction when a daemon and app disagree on scope.
    enum CodingKeys: String, CodingKey { case action = "allHostedProjects" }
    let action: Action

    enum Action: Codable, Sendable {
        case start(String, UInt16, certificate: Data?, approvals: Bool)
        case status
        case issuePairing(duration: MobileSessionDuration?)
        case cancelPairing
        case revoke(UUID)
        case setTerminal(Bool, deviceID: UUID)
        case stop
    }
}

private enum MobileResult: Codable, Sendable {
    case status(MobileStatus)
    case pairing(MobilePairing)
    case ok
}

@MainActor
public struct MobileClient: Sendable {
    private let send: @MainActor @Sendable (MobileCommand.Action) async throws -> MobileResult

    public init() {
        send = { action in
            try await DaemonRPC.call(.management, "mobile.control", MobileCommand(action: action))
        }
    }

    // Exercise the same protocol and authority boundaries in isolated fixtures.
    init(local engine: ProjectEngine, support: URL) {
        let host = HostMobileRPC(engine: engine)
        let service = ManagementMobile(support: support) { request in
            let data = try await host.handle("mobile.session", DaemonRPC.encode(request))
            return try DaemonRPC.decode(Data.self, from: data)
        }
        self.init(service: service)
    }

    init(service: ManagementMobile) {
        send = { action in
            let command = MobileCommand(action: action)
            let data = try await service.handle(DaemonRPC.encode(command))
            return try DaemonRPC.decode(MobileResult.self, from: data)
        }
    }

    public static func normalizedOrigin(_ origin: String) throws -> String {
        try MobileServer.normalizedOrigin(origin)
    }

    public func start(origin: String, port: UInt16, identity: SecIdentity?, approvals: Bool) async throws -> MobileStatus {
        // Only the public certificate crosses IPC. Management must locate the
        // matching private key in the user's Keychain and verify the TLS name.
        let certificate = try identity.map { identity -> Data in
            var value: SecCertificate?
            guard SecIdentityCopyCertificate(identity, &value) == errSecSuccess, let value else {
                throw ConductorError("The selected TLS certificate is unavailable.")
            }
            return SecCertificateCopyData(value) as Data
        }
        guard case .status(let status) = try await send(.start(origin, port, certificate: certificate, approvals: approvals))
        else { throw MobileHTTPError.unavailable }
        return status
    }

    public func status() async throws -> MobileStatus {
        guard case .status(let status) = try await send(.status) else { throw MobileHTTPError.unavailable }
        return status
    }

    public func issuePairing(duration: MobileSessionDuration = .sevenDays) async throws -> MobilePairing {
        guard case .pairing(let pairing) = try await send(.issuePairing(duration: duration)) else { throw MobileHTTPError.unavailable }
        return pairing
    }

    public func cancelPairing() async throws { _ = try await send(.cancelPairing) }
    public func revoke(_ id: UUID) async throws { _ = try await send(.revoke(id)) }
    public func setTerminal(_ enabled: Bool, for deviceID: UUID) async throws {
        _ = try await send(.setTerminal(enabled, deviceID: deviceID))
    }
    public func stop() async throws { _ = try await send(.stop) }
}

@MainActor
final class ManagementMobile {
    typealias Host = @Sendable (HostMobileRequest) async throws -> Data

    @MainActor final class Listener {
        let id = UUID()
        let server: MobileServer
        let origin: String
        let localPort: UInt16?
        let approvals: Bool
        let send: ForwardedMobileSession.Send
        var monitor: Task<Void, Never>?
        var authorities = [ForwardedMobileSession]()
        var issuing: UUID?
        var closing: Task<Bool, Never>?

        init(support: URL, origin: String, localPort: UInt16?, approvals: Bool, host: @escaping Host) {
            server = MobileServer(support: support)
            self.origin = origin
            self.localPort = localPort
            self.approvals = approvals
            send = { [id] in try await host(HostMobileRequest(listener: id, action: $0)) }
        }

        var status: MobileStatus {
            MobileStatus(running: server.isRunning, origin: origin, localPort: localPort, allowsApprovals: approvals,
                         devices: server.devices, pairingExpiresAt: server.pairingExpiresAt)
        }

        /// A concurrent flush must observe the same outstanding work. Keep
        /// each authority until the host has acknowledged its exact ID.
        func flushRevocations() async -> Bool {
            while let session = authorities.first(where: { !$0.valid }) {
                guard await session.waitForRevocation() else { return false }
                authorities.removeAll { $0 === session }
            }
            return true
        }
    }

    private var active: Listener?
    private let support: URL
    private let host: Host
    private var stopping = false
    private var unconfirmed: Listener?
    private let uncertain = ConductorError(MobileStatus.ShutdownWarning.unconfirmed.message)

    // Local shutdown removes every device and challenge immediately. The
    // host's acknowledgement may still be in flight, or may never arrive.
    private var stoppedStatus: MobileStatus {
        var status = MobileStatus.stopped
        if active?.closing != nil { status.warning = .pending }
        else if unconfirmed != nil { status.warning = .unconfirmed }
        return status
    }

    init(support: URL = .applicationSupportDirectory, host: @escaping Host = { try await DaemonRPC.call(.host, "mobile.session", $0) }) {
        self.support = support
        self.host = host
    }

    func handle(_ payload: Data) async throws -> Data {
        let command = try DaemonRPC.decode(MobileCommand.self, from: payload)
        return try await DaemonRPC.encode(perform(command))
    }

    private func perform(_ command: MobileCommand) async throws -> MobileResult {
        guard !stopping else { throw CancellationError() }
        switch command.action {
        case .start(let origin, let port, let certificate, let approvals):
            guard active == nil else { throw ConductorError("Mobile access is already starting or running.") }
            let identity = try certificate.map(Self.identity)
            let origin = try MobileServer.normalizedOrigin(origin)
            let listener = Listener(support: support, origin: origin, localPort: identity == nil ? port : nil,
                                    approvals: approvals, host: host)
            do {
                try await begin(listener)
                try await listener.server.listen(origin: origin, port: port, identity: identity)
                try await validate(listener)
                // Keep checking the host lease after the GUI detaches.
                listener.monitor = Task { [weak self, weak listener] in
                    while !Task.isCancelled {
                        do {
                            try await Task.sleep(for: .seconds(3))
                            guard let self, let listener else { return }
                            try await self.heartbeat(listener)
                        } catch { return }
                    }
                }
                return .status(listener.status)
            } catch {
                try await close(listener)
                throw error
            }
        case .status:
            guard let listener = active, listener.monitor != nil, listener.closing == nil else { return .status(stoppedStatus) }
            do { try await validate(listener) }
            catch { return .status(stoppedStatus) }
            return .status(listener.status)
        case .issuePairing(let duration):
            guard let listener = active, listener.server.isRunning, listener.issuing == nil else {
                throw ConductorError("Start mobile control before pairing a phone.")
            }
            let session = ForwardedMobileSession(send: listener.send)
            listener.issuing = session.id
            defer { if listener.issuing == session.id { listener.issuing = nil } }
            do {
                try await validate(listener)
                listener.authorities.append(session)
                _ = try await listener.send(.issue(session.id))
                guard active === listener, listener.issuing == session.id else { throw CancellationError() }
                let pairing = try listener.server.issuePairing(for: session, duration: duration ?? .sevenDays)
                try await flush(listener)
                return .pairing(pairing)
            } catch {
                session.invalidate()
                try await flush(listener)
                throw error
            }
        case .cancelPairing:
            if let listener = active {
                listener.issuing = nil
                listener.server.cancelPairing()
                try await flush(listener)
            }
        case .revoke(let id):
            if let listener = active {
                listener.server.revoke(id)
                try await flush(listener)
            } else if unconfirmed != nil { throw uncertain }
        case .setTerminal(let enabled, let id):
            // Apply in order on the management actor. In particular, never
            // suspend a grant across a later revocation, or wait for a
            // project host round trip before stopping a terminal.
            guard let listener = active else { throw MobileHTTPError.unavailable }
            try listener.server.setTerminal(enabled, for: id)
        case .stop:
            if let listener = active { try await close(listener) }
            else if unconfirmed != nil { throw uncertain }
        }
        return .ok
    }

    /// Establish the host lease before binding any network endpoint.
    func begin(_ listener: Listener) async throws {
        guard active == nil, !stopping else { throw MobileHTTPError.unavailable }
        active = listener
        _ = try await listener.send(.begin(approvals: listener.approvals))
        guard active === listener, listener.closing == nil else { throw CancellationError() }
        unconfirmed = nil
    }

    private func flush(_ listener: Listener) async throws {
        guard await listener.flushRevocations() else {
            try await close(listener)
            throw ConductorError("The host could not confirm this device’s revocation. Mobile access stopped for all devices.")
        }
        guard listener.closing == nil, active === listener else {
            try await close(listener)
            throw MobileHTTPError.unavailable
        }
    }

    /// Only this periodic pulse extends the lease. Status reads and pairing
    /// checks cannot keep an unconfirmed grant alive.
    func heartbeat(_ listener: Listener) async throws {
        try await flush(listener)
        let pulse = HostMobileRequest.Action.heartbeat(sentAt: ProcessInfo.processInfo.systemUptime)
        guard listener.closing == nil, active === listener,
              await ForwardedMobileSession.confirm(pulse, expecting: listener.id, attempts: 1, send: listener.send) else {
            try await close(listener)
            throw MobileHTTPError.unavailable
        }
    }

    private func validate(_ listener: Listener) async throws {
        do {
            _ = try await listener.send(.validate)
            guard active === listener, listener.server.isRunning else {
                throw ConductorError("The mobile listener stopped.")
            }
        } catch {
            try await close(listener)
            throw error
        }
    }

    private func close(_ listener: Listener) async throws {
        if listener.closing == nil {
            listener.monitor?.cancel()
            listener.server.stop()
            listener.issuing = nil
            for session in listener.authorities { session.invalidate() }
            listener.closing = Task { [send = listener.send, id = listener.id] in
                await ForwardedMobileSession.confirm(.stop, expecting: id, send: send)
            }
        }
        let confirmed = await listener.closing?.value == true
        if active === listener {
            active = nil
            if !confirmed { unconfirmed = listener }
        }
        guard confirmed else { throw uncertain }
        listener.authorities.removeAll()
    }

    func cancelPairings() async {
        guard let listener = active else { return }
        listener.issuing = nil
        listener.server.cancelPairing()
        // No app client remains. flush closes the listener on failure.
        try? await flush(listener)
    }

    func endAccess() async {
        if let listener = active { try? await close(listener) }
    }

    func stop() {
        stopping = true
        if let listener = active {
            listener.monitor?.cancel()
            // On host loss all sessions are already gone on the other end.
            for session in listener.authorities { session.abandon() }
            listener.server.stop()
        }
        active = nil
    }

    private static func identity(_ bytes: Data) throws -> SecIdentity {
        var identity: SecIdentity?
        guard let certificate = SecCertificateCreateWithData(nil, bytes as CFData),
              SecIdentityCreateWithCertificate(nil, certificate, &identity) == errSecSuccess, let identity else {
            throw ConductorError("The management service cannot access the selected TLS identity in Keychain.")
        }
        return identity
    }
}

import Foundation
import Security

public struct MobileStatus: Codable, Sendable {
    public let running: Bool
    public let origin: String
    public let localPort: UInt16?
    public let allowsApprovals: Bool
    public let devices: [MobileDevice]
    public let pairingExpiresAt: Date?

    static let stopped = Self(running: false, origin: "", localPort: nil, allowsApprovals: false,
                              devices: [], pairingExpiresAt: nil)
}

private struct MobileCommand: Codable, Sendable {
    let projectID: String
    let action: Action

    enum Action: Codable, Sendable {
        case start(String, UInt16, certificate: Data?, approvals: Bool)
        case status
        case issuePairing(duration: MobileSessionDuration?)
        case cancelPairing
        case revoke(UUID)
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

    public init(projectID: String) {
        send = { action in
            try await DaemonRPC.call(.management, "mobile.control", MobileCommand(projectID: projectID, action: action))
        }
    }

    // Exercise the same protocol and authority boundaries in isolated fixtures.
    init(local engine: ProjectEngine) {
        let host = HostMobileRPC(engine: engine)
        let service = ManagementMobile { request in
            let data = try await host.handle("mobile.session", DaemonRPC.encode(request))
            return try DaemonRPC.decode(Data.self, from: data)
        }
        self.init(projectID: engine.location.id, service: service)
    }

    init(projectID: String, service: ManagementMobile) {
        send = { action in
            let command = MobileCommand(projectID: projectID, action: action)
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

    public func issuePairing(duration: MobileSessionDuration = .twelveHours) async throws -> MobilePairing {
        guard case .pairing(let pairing) = try await send(.issuePairing(duration: duration)) else { throw MobileHTTPError.unavailable }
        return pairing
    }

    public func cancelPairing() async throws { _ = try await send(.cancelPairing) }
    public func revoke(_ id: UUID) async throws { _ = try await send(.revoke(id)) }
    public func stop() async throws { _ = try await send(.stop) }
}

@MainActor
final class ManagementMobile {
    typealias Host = @Sendable (HostMobileRequest) async throws -> Data

    @MainActor private final class Listener {
        let server = MobileServer()
        let origin: String
        let localPort: UInt16?
        let approvals: Bool
        let send: ForwardedMobileSession.Send
        var monitor: Task<Void, Never>?
        var authorities = [ForwardedMobileSession]()
        var issuing: UUID?

        init(project: String, origin: String, localPort: UInt16?, approvals: Bool, host: @escaping Host) {
            self.origin = origin
            self.localPort = localPort
            self.approvals = approvals
            let id = UUID()
            send = { try await host(HostMobileRequest(projectID: project, listener: id, action: $0)) }
        }

        var status: MobileStatus {
            MobileStatus(running: server.isRunning, origin: origin, localPort: localPort, allowsApprovals: approvals,
                         devices: server.devices, pairingExpiresAt: server.pairingExpiresAt)
        }

        func flushRevocations() async {
            let revoked = authorities.filter { !$0.valid }
            authorities.removeAll { !$0.valid }
            for session in revoked { await session.waitForRevocation() }
        }
    }

    private var listeners = [String: Listener]()
    private let host: Host
    private var stopping = false

    init(host: @escaping Host = { try await DaemonRPC.call(.host, "mobile.session", $0) }) {
        self.host = host
    }

    func handle(_ payload: Data) async throws -> Data {
        let command = try DaemonRPC.decode(MobileCommand.self, from: payload)
        return try await DaemonRPC.encode(perform(command))
    }

    private func perform(_ command: MobileCommand) async throws -> MobileResult {
        guard !stopping else { throw CancellationError() }
        let project = command.projectID
        switch command.action {
        case .start(let origin, let port, let certificate, let approvals):
            guard listeners[project] == nil else { throw ConductorError("Mobile access is already starting or running.") }
            let identity = try certificate.map(Self.identity)
            let origin = try MobileServer.normalizedOrigin(origin)
            let listener = Listener(project: project, origin: origin, localPort: identity == nil ? port : nil,
                                    approvals: approvals, host: host)
            listeners[project] = listener
            do {
                _ = try await listener.send(.begin(approvals: approvals))
                guard listeners[project] === listener else { throw CancellationError() }
                try await listener.server.listen(origin: origin, port: port, identity: identity)
                try await validate(listener, project: project)
                // Keep checking the project authority after the GUI detaches.
                listener.monitor = Task { [weak self, weak listener] in
                    while !Task.isCancelled {
                        do {
                            try await Task.sleep(for: .seconds(3))
                            guard let self, let listener else { return }
                            try await self.validate(listener, project: project)
                        } catch { return }
                    }
                }
                return .status(listener.status)
            } catch {
                await close(listener, project: project)
                throw error
            }
        case .status:
            guard let listener = listeners[project], listener.monitor != nil else { return .status(.stopped) }
            do { try await validate(listener, project: project) }
            catch { return .status(.stopped) }
            return .status(listener.status)
        case .issuePairing(let duration):
            guard let listener = listeners[project], listener.server.isRunning, listener.issuing == nil else {
                throw ConductorError("Start mobile control before pairing a phone.")
            }
            let session = ForwardedMobileSession(send: listener.send)
            listener.issuing = session.id
            defer { if listener.issuing == session.id { listener.issuing = nil } }
            do {
                try await validate(listener, project: project)
                _ = try await listener.send(.issue(session.id))
                guard listeners[project] === listener, listener.issuing == session.id else { throw CancellationError() }
                let pairing = try listener.server.issuePairing(for: session, duration: duration ?? .twelveHours)
                listener.authorities.append(session)
                await listener.flushRevocations()
                return .pairing(pairing)
            } catch {
                session.invalidate()
                await session.waitForRevocation()
                throw error
            }
        case .cancelPairing:
            if let listener = listeners[project] {
                listener.issuing = nil
                listener.server.cancelPairing()
                await listener.flushRevocations()
            }
        case .revoke(let id):
            if let listener = listeners[project] {
                listener.server.revoke(id)
                await listener.flushRevocations()
            }
        case .stop:
            if let listener = listeners[project] { await close(listener, project: project) }
        }
        return .ok
    }

    private func validate(_ listener: Listener, project: String) async throws {
        do {
            _ = try await listener.send(.validate)
            guard listeners[project] === listener, listener.server.isRunning else {
                throw ConductorError("The mobile listener stopped.")
            }
        } catch {
            await close(listener, project: project)
            throw error
        }
    }

    private func close(_ listener: Listener, project: String) async {
        if listeners[project] === listener { listeners[project] = nil }
        listener.monitor?.cancel()
        listener.server.stop()
        if !stopping { _ = try? await listener.send(.stop) }
    }

    func cancelPairings() async {
        let active = Array(listeners.values)
        for listener in active {
            listener.issuing = nil
            listener.server.cancelPairing()
        }
        for listener in active { await listener.flushRevocations() }
    }

    func stop() {
        stopping = true
        for listener in listeners.values {
            listener.monitor?.cancel()
            // On host loss all sessions are already gone on the other end.
            for session in listener.authorities { session.abandon() }
            listener.server.stop()
        }
        listeners.removeAll()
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

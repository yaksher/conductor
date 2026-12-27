import Foundation

/// Only management can call this endpoint. Browser cookies and pairing codes
/// never cross it. The host creates the authority before a code is displayed.
struct HostMobileRequest: Codable, Sendable {
    let projectID: String
    let listener: UUID
    let action: Action

    enum Action: Codable, Sendable {
        case begin(approvals: Bool)
        case validate
        case issue(UUID)
        case request(UUID, Data, images: Bool)
        case revoke(UUID)
        case stop
    }
}

actor HostMobileRPC {
    private final class Listener {
        let id: UUID
        let engine: ProjectEngine
        let scope: UUID
        let approvals: Bool
        var sessions = [UUID: MobileControlSession]()
        var checked = SuspendingClock.now
        var lease: Task<Void, Never>?

        init(id: UUID, engine: ProjectEngine, scope: UUID, approvals: Bool) {
            self.id = id
            self.engine = engine
            self.scope = scope
            self.approvals = approvals
        }

        func invalidate() {
            lease?.cancel()
            for session in sessions.values { session.invalidate() }
            sessions.removeAll()
        }
    }

    private let engine: @Sendable (String) async throws -> ProjectEngine
    private var listeners = [String: Listener]()

    init(registry: HostRegistry) { engine = { try await registry.engine($0) } }

    init(engine: ProjectEngine) {
        self.engine = { id in
            guard engine.location.id == id else { throw MobileHTTPError.unavailable }
            return engine
        }
    }

    func handle(_ method: String, _ payload: Data) async throws -> Data {
        guard method == "mobile.session" else { throw ConductorError("Unknown phone request.") }
        let request = try DaemonRPC.decode(HostMobileRequest.self, from: payload)
        return try await DaemonRPC.encode(call(request))
    }

    func call(_ request: HostMobileRequest) async throws -> Data {
        let project = request.projectID
        let changed = ConductorError("The project connection changed. Start mobile control again to pair a phone.")
        if case .begin(let approvals) = request.action {
            let engine = try await engine(project)
            guard let scope = engine.mobileScopeID else { throw changed }
            let listener = Listener(id: request.listener, engine: engine, scope: scope, approvals: approvals)
            listeners.updateValue(listener, forKey: project)?.invalidate()
            // Reap abandoned authorities if management exits without closing.
            listener.lease = Task { [weak self, id = request.listener] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(30), clock: .suspending) } catch { return }
                    guard let self, await self.alive(project, id) else { return }
                }
            }
            return Data()
        }
        guard let listener = listeners[project], listener.id == request.listener else { throw changed }
        guard listener.scope == listener.engine.mobileScopeID else {
            listeners.removeValue(forKey: project)?.invalidate()
            throw changed
        }
        switch request.action {
        case .begin: throw changed
        case .validate: listener.checked = .now
        case .issue(let id):
            guard listener.sessions.count < 10, listener.sessions[id] == nil else { throw changed }
            let session = MobileControlSession(engine: listener.engine, allowApprovals: listener.approvals)
            guard listener.engine.mobileScopeID == listener.scope, session.valid else { throw changed }
            listener.sessions[id] = session
        case .request(let id, let data, let images):
            guard let session = listener.sessions[id], session.valid else { throw changed }
            let reply = await session.handle(data, imageSubmission: images)
            guard session.valid, listener.sessions[id] === session else { throw changed }
            return reply
        case .revoke(let id): listener.sessions.removeValue(forKey: id)?.invalidate()
        case .stop: listeners.removeValue(forKey: project)?.invalidate()
        }
        return Data()
    }

    private func alive(_ project: String, _ id: UUID) -> Bool {
        guard let listener = listeners[project], listener.id == id else { return false }
        guard listener.checked.duration(to: .now) >= .seconds(60) else { return true }
        listeners.removeValue(forKey: project)?.invalidate()
        return false
    }
}

/// Each authenticated device gets a different host session, including an
/// independent revision ledger, approval capability and replay protection.
final class ForwardedMobileSession: MobileAuthority, @unchecked Sendable {
    typealias Send = @Sendable (HostMobileRequest.Action) async throws -> Data
    let id = UUID()
    private let send: Send
    private let lock = NSLock()
    private var revocation: Task<Void, Never>?

    init(send: @escaping Send) { self.send = send }
    var valid: Bool { lock.withLock { revocation == nil } }

    func invalidate() {
        lock.withLock {
            guard revocation == nil else { return }
            revocation = Task { [send, id] in _ = try? await send(.revoke(id)) }
        }
    }

    func abandon() {
        lock.withLock {
            revocation?.cancel()
            revocation = Task {}
        }
    }

    func waitForRevocation() async {
        let task = lock.withLock { revocation }
        await task?.value
    }

    func canPair() async -> Bool {
        guard valid else { return false }
        do { _ = try await send(.validate); return valid }
        catch { return false }
    }

    func handle(_ data: Data, imageSubmission: Bool) async -> Data {
        guard valid, !Task.isCancelled else { return Data() }
        do { return try await send(.request(id, data, images: imageSubmission)) }
        catch {
            // MobileSessions rechecks this capability before returning a body.
            invalidate()
            return Data()
        }
    }
}

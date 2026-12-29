import Foundation

/// Only management can call this endpoint. Browser cookies and pairing codes
/// never cross it. The host creates the authority before a code is displayed.
struct HostMobileRequest: Codable, Sendable {
    let listener: UUID
    let action: Action

    enum Action: Codable, Sendable {
        case begin(approvals: Bool)
        case validate
        case issue(UUID)
        case projects(UUID)
        case request(UUID, UUID, Data, images: Bool)
        case revoke(UUID)
        case stop
    }
}

private struct MobileDirectory: Codable {
    struct Entry: Codable {
        let id: UUID
        let name: String
        let ready: Bool
    }
    let projects: [Entry]
}

actor HostMobileRPC {
    /// A handle designates one device, one engine instance and one authority
    /// generation. An inactive project can be listed without granting access.
    private final class Grant {
        let id = UUID()
        let scope: UUID?
        let control: MobileControlSession

        init(engine: ProjectEngine, approvals: Bool) {
            scope = engine.mobileScopeID
            control = MobileControlSession(engine: engine, allowApprovals: approvals)
            if engine.mobileScopeID != scope { control.invalidate() }
        }
    }

    private final class Device {
        var grants = [ObjectIdentifier: Grant]()

        func invalidate() {
            for grant in grants.values { grant.control.invalidate() }
            grants.removeAll()
        }

        func grant(for engine: ProjectEngine, approvals: Bool) -> Grant {
            let key = ObjectIdentifier(engine)
            if let current = grants[key], current.scope == engine.mobileScopeID { return current }
            let next = Grant(engine: engine, approvals: approvals)
            grants.updateValue(next, forKey: key)?.control.invalidate()
            return next
        }
    }

    private final class Listener {
        let id: UUID
        let approvals: Bool
        var devices = [UUID: Device]()
        var checked = SuspendingClock.now
        var lease: Task<Void, Never>?

        init(id: UUID, approvals: Bool) {
            self.id = id
            self.approvals = approvals
        }

        func invalidate() {
            lease?.cancel()
            for device in devices.values { device.invalidate() }
            devices.removeAll()
        }
    }

    private let engines: @Sendable () async -> [ProjectEngine]
    private var active: Listener?

    init(registry: HostRegistry) { engines = { await registry.mobileEngines() } }
    init(engine: ProjectEngine) { engines = { [engine] } }

    func handle(_ method: String, _ payload: Data) async throws -> Data {
        guard method == "mobile.session" else { throw ConductorError("Unknown phone request.") }
        let request = try DaemonRPC.decode(HostMobileRequest.self, from: payload)
        return try await DaemonRPC.encode(call(request))
    }

    func call(_ request: HostMobileRequest) async throws -> Data {
        let changed = ConductorError("The mobile connection changed. Start mobile control again.")
        if case .begin(let approvals) = request.action {
            let listener = Listener(id: request.listener, approvals: approvals)
            active?.invalidate()
            active = listener
            // Reap abandoned authorities if management exits without closing.
            listener.lease = Task { [weak self, id = request.listener] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(30), clock: .suspending) } catch { return }
                    guard let self, await self.alive(id) else { return }
                }
            }
            return Data()
        }
        guard let listener = active, listener.id == request.listener else { throw changed }
        switch request.action {
        case .begin: throw changed
        case .validate: listener.checked = .now
        case .issue(let id):
            guard listener.devices.count < 10, listener.devices[id] == nil else { throw changed }
            listener.devices[id] = Device()
        case .projects(let id):
            guard let device = listener.devices[id] else { throw changed }
            let hosted = await engines()
            var readiness = [UUID: Bool]()
            for engine in hosted {
                guard let scope = engine.mobileScopeID else { continue }
                readiness[scope] = await engine.mobileReady
            }
            guard active === listener, listener.devices[id] === device, !Task.isCancelled else { throw changed }
            let entries = hosted.map { engine in
                let grant = device.grant(for: engine, approvals: listener.approvals)
                let ready = grant.control.valid && grant.scope.flatMap { readiness[$0] } == true
                return MobileDirectory.Entry(id: grant.id, name: engine.location.name.limited(160), ready: ready)
            }.sorted { ($0.name, $0.id.uuidString) < ($1.name, $1.id.uuidString) }
            return try DaemonRPC.encode(MobileDirectory(projects: entries))
        case .request(let id, let project, let data, let images):
            guard let device = listener.devices[id] else { throw changed }
            // Empty body means forbidden project. Do not revoke unrelated grants.
            guard let grant = device.grants.values.first(where: { $0.id == project }),
                  grant.control.valid else { return Data() }
            let reply = await grant.control.handle(data, imageSubmission: images)
            guard active === listener, listener.devices[id] === device else { throw changed }
            return grant.control.valid ? reply : Data()
        case .revoke(let id): listener.devices.removeValue(forKey: id)?.invalidate()
        case .stop:
            active = nil
            listener.invalidate()
        }
        return Data()
    }

    private func alive(_ id: UUID) -> Bool {
        guard let listener = active, listener.id == id else { return false }
        guard listener.checked.duration(to: .now) >= .seconds(60) else { return true }
        active = nil
        listener.invalidate()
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

    func projects() async -> Data { await forward(.projects(id)) }

    func handle(_ data: Data, project: UUID, imageSubmission: Bool) async -> Data {
        await forward(.request(id, project, data, images: imageSubmission))
    }

    private func forward(_ action: HostMobileRequest.Action) async -> Data {
        guard valid, !Task.isCancelled else { return Data() }
        do {
            let response = try await send(action)
            return valid && !Task.isCancelled ? response : Data()
        }
        catch {
            // MobileSessions rechecks this capability before returning a body.
            invalidate()
            return Data()
        }
    }
}

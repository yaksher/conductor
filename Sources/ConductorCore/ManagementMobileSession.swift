import Foundation

/// Only management can call this endpoint. Browser cookies and pairing codes
/// never cross it. The host creates the authority before a code is displayed.
struct HostMobileRequest: Codable, Sendable {
    let listener: UUID
    let action: Action

    enum Action: Codable, Sendable {
        case begin(approvals: Bool)
        case validate
        case heartbeat(sentAt: TimeInterval)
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
        var expires: SuspendingClock.Instant
        var lease: Task<Void, Never>?

        init(id: UUID, approvals: Bool, lifetime: Duration) {
            expires = .now.advanced(by: lifetime)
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
    private let lifetime: Duration
    typealias Operation = @Sendable (MobileControlSession, Data, Bool) async -> Data
    private let operation: Operation

    private static let perform: Operation = { await $0.handle($1, imageSubmission: $2) }

    init(registry: HostRegistry, family: ConductorInstallation.Family = ConductorInstallation.frontend) {
        engines = { await registry.mobileEngines(for: family) }
        lifetime = .seconds(9)
        operation = Self.perform
    }

    init(engine: ProjectEngine, lifetime: Duration = .seconds(9), operation: Operation? = nil) {
        engines = { [engine] }
        self.lifetime = lifetime
        self.operation = operation ?? Self.perform
    }

    func handle(_ method: String, _ payload: Data) async throws -> Data {
        guard method == "mobile.session" else { throw ConductorError("Unknown phone request.") }
        let request = try DaemonRPC.decode(HostMobileRequest.self, from: payload)
        return try await DaemonRPC.encode(call(request))
    }

    func call(_ request: HostMobileRequest) async throws -> Data {
        let changed = ConductorError("The mobile connection changed. Start mobile control again.")
        if case .begin(let approvals) = request.action {
            let listener = Listener(id: request.listener, approvals: approvals, lifetime: lifetime)
            active?.invalidate()
            active = listener
            // Reap abandoned authorities if management exits without closing.
            listener.lease = Task { [weak self, id = request.listener] in
                while let deadline = await self?.deadline(id) {
                    do { try await Task.sleep(until: deadline, clock: .suspending) } catch { return }
                }
            }
            return Data()
        }
        // A repeated stop only acknowledges the named generation. A delayed
        // retry must never tear down a newer listener.
        if case .stop = request.action {
            if let listener = active, listener.id == request.listener {
                active = nil
                listener.invalidate()
            }
            return try DaemonRPC.encode(request.listener)
        }
        guard deadline(request.listener) != nil, let listener = active else { throw changed }
        switch request.action {
        case .begin, .stop: throw changed
        case .validate: break
        case .heartbeat(let sentAt):
            // IPC can deliver a pulse after the sender timed out. Never give
            // such a pulse a fresh lease at receipt time. Both processes use
            // this Mac's monotonic uptime, independent of wall-clock changes.
            let age = ProcessInfo.processInfo.systemUptime - sentAt
            guard (0...0.5).contains(age) else { throw changed }
            listener.expires = .now.advanced(by: lifetime - .seconds(age))
            return try DaemonRPC.encode(listener.id)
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
            guard deadline(request.listener) != nil, active === listener, listener.devices[id] === device,
                  !Task.isCancelled else { throw changed }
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
            let reply = await operation(grant.control, data, images)
            guard deadline(request.listener) != nil, active === listener, listener.devices[id] === device else { throw changed }
            return grant.control.valid ? reply : Data()
        case .revoke(let id):
            listener.devices.removeValue(forKey: id)?.invalidate()
            return try DaemonRPC.encode(id)
        }
        return Data()
    }

    var hasLiveListener: Bool {
        guard let active else { return false }
        return active.expires > .now
    }

    private func deadline(_ id: UUID) -> SuspendingClock.Instant? {
        guard let listener = active, listener.id == id else { return nil }
        guard listener.expires <= .now else { return listener.expires }
        active = nil
        listener.invalidate()
        return nil
    }
}

/// Each authenticated device gets a different host session, including an
/// independent revision ledger, approval capability and replay protection.
final class ForwardedMobileSession: MobileAuthority, @unchecked Sendable {
    typealias Send = @Sendable (HostMobileRequest.Action) async throws -> Data
    let id = UUID()
    private let send: Send
    private let lock = NSLock()
    private var revocation: Task<Bool, Never>?

    init(send: @escaping Send) { self.send = send }
    var valid: Bool { lock.withLock { revocation == nil } }

    func invalidate() {
        lock.withLock {
            guard revocation == nil else { return }
            revocation = Task { [send, id] in
                await Self.confirm(.revoke(id), expecting: id, send: send)
            }
        }
    }

    func abandon() {
        lock.withLock {
            revocation?.cancel()
            revocation = Task { false }
        }
    }

    @discardableResult
    func waitForRevocation() async -> Bool {
        let task = lock.withLock { revocation }
        return await task?.value == true
    }

    /// Only idempotent control messages may be retried. The normal IPC
    /// timeout is much longer than the listener lease. Bound even a stalled
    /// transport and require the expected device or generation in the reply.
    static func confirm(_ action: HostMobileRequest.Action, expecting id: UUID,
                        attempts: Int = 3, send: @escaping Send) async -> Bool {
        for attempt in 0..<attempts {
            if attempt > 0 {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return false }
            }
            guard !Task.isCancelled else { return false }
            let (replies, result) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingOldest(1))
            let request = Task {
                do {
                    let data = try await send(action)
                    result.yield(try DaemonRPC.decode(UUID.self, from: data) == id)
                } catch { result.yield(false) }
            }
            let timer = Task {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                result.yield(false)
            }
            var iterator = replies.makeAsyncIterator()
            let acknowledged = await iterator.next()
            result.finish()
            request.cancel()
            timer.cancel()
            if acknowledged == true { return true }
        }
        return false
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

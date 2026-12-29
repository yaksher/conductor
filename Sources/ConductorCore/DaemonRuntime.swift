import Darwin
import Foundation

public struct DaemonStatus: Codable, Sendable {
    public let pid: Int32
    public let hasApp: Bool
    public let hasMenu: Bool
    public let embeddedCodex: Bool?
}

/// Each app or approved menu instance holds a separate open connection to
/// each service. Attaching a menu never replaces an engine or reparents work.
@MainActor public final class DaemonRuntime {
    public static let shared = DaemonRuntime()
    private var leases = [Task<Void, Never>]()

    private init() {}

    public func start() {
        guard leases.isEmpty else { return }
        leases = DaemonRole.allCases.map { role in
            Task.detached { await Self.maintainLease(role) }
        }
    }

    public func stop() {
        for lease in leases { lease.cancel() }
        leases.removeAll()
    }

    public nonisolated static func status(_ role: DaemonRole) async throws -> DaemonStatus {
        try await DaemonRPC.call(role, "runtime.status", DaemonEmpty())
    }

    public nonisolated static func openProjects() async throws -> [String] {
        try await DaemonRPC.call(.host, "runtime.projects", DaemonEmpty())
    }

    package nonisolated static func pairedHostActivity() async throws -> Bool {
        guard DaemonPair.current != nil else { return false }
        return try await DaemonRPC.call(.host, "runtime.activity", DaemonEmpty())
    }

    /// A registration preference alone cannot guarantee continuity. Confirm
    /// the menu has actually attached to both processes before app exit.
    public nonisolated static func menuConnected() async -> Bool {
        await connected(menu: true)
    }

    public nonisolated static func appConnected() async -> Bool {
        await connected(menu: false)
    }

    private nonisolated static func connected(menu: Bool) async -> Bool {
        async let host = probe(.host)
        async let management = probe(.management)
        guard let first = await host, let second = await management else { return false }
        return menu ? first.hasMenu && second.hasMenu : first.hasApp && second.hasApp
    }

    private nonisolated static func probe(_ role: DaemonRole) async -> DaemonStatus? {
        do {
            let channel = try DaemonEndpoint(role).connect()
            defer { channel.close() }
            let data = try await channel.request("runtime.status", Data(), timeout: 1)
            return try DaemonRPC.decode(DaemonStatus.self, from: data)
        } catch { return nil }
    }

    fileprivate nonisolated static func launch(_ role: DaemonRole) {
        let process = Process()
        process.executableURL = role.executable.url
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
    }

    private nonisolated static func maintainLease(_ role: DaemonRole) async {
        var nextLaunch = ContinuousClock.now
        while !Task.isCancelled {
            do {
                let channel = try DaemonEndpoint(role).connect()
                defer { channel.close() }
                _ = try await channel.request("runtime.lease", Data(), timeout: 5)
                await channel.waitForDisconnect()
            } catch DaemonTransportError.unavailable {
                // A login item and an app launch can arrive simultaneously.
                // Only the winner of the service lock may create a listener.
                if !Task.isCancelled, ContinuousClock.now >= nextLaunch {
                    nextLaunch = .now.advanced(by: .seconds(2))
                    launch(role)
                }
            } catch {
                // Never try to displace an unverified or incompatible helper.
                try? await Task.sleep(for: .seconds(1))
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }
}

/// Only authenticated UI/menu sockets extend lifetime. A lost GUI, a long
/// poll, or outstanding inter-service calls can't leave a headless daemon.
actor DaemonLeases {
    private let role: DaemonRole
    private let onAppDetach: @Sendable () async -> Void
    private let onHostDetach: @Sendable () async -> Void
    private let onIdle: @Sendable () async -> Void
    private var families = [UUID: ConductorInstallation.Family]()
    private var clients: [UUID: DaemonPeer] = [:]
    private var idleTimer: Task<Void, Never>?
    private var stopping = false
    private var managementReady = Set<ConductorInstallation.Family>()
    private var providerOwner = false
    private var owner: Data?
    private var retiringOwner = false
    private var requests: [UUID: Task<Data, Error>] = [:]
    private let exit: AsyncStream<Void>.Continuation
    nonisolated let stopped: AsyncStream<Void>

    init(_ role: DaemonRole, onAppDetach: @escaping @Sendable () async -> Void = {},
         onIdle: @escaping @Sendable () async -> Void = {},
         onHostDetach: @escaping @Sendable () async -> Void = {}) {
        self.role = role
        self.onIdle = onIdle
        self.onAppDetach = onAppDetach
        self.onHostDetach = onHostDetach
        (stopped, exit) = AsyncStream.makeStream()
    }

    func start() { scheduleExit(after: .seconds(5)) }

    func attach(_ peer: DaemonPeer, family: ConductorInstallation.Family = ConductorInstallation.frontend) throws -> UUID {
        guard !stopping, peer == .app || peer == .management else { throw DaemonTransportError.untrustedPeer }
        idleTimer?.cancel()
        let id = UUID()
        clients[id] = peer
        families[id] = family
        return id
    }

    func detach(_ id: UUID) async {
        guard let peer = clients.removeValue(forKey: id) else { return }
        families[id] = nil
        // Let the host close its providers before management shuts down.
        scheduleExit(after: role == .host ? .seconds(1) : .seconds(3))
        if peer == .app && !clients.values.contains(.app) { await onAppDetach() }
    }

    func status(for family: ConductorInstallation.Family = ConductorInstallation.frontend) throws -> DaemonStatus {
        guard !stopping else { throw DaemonTransportError.disconnected }
        let clients = self.clients.filter { families[$0.key] == family }
        return DaemonStatus(pid: getpid(), hasApp: clients.values.contains(.app),
                            hasMenu: clients.values.contains(.management),
                            embeddedCodex: (try? NativeCodexLibrary.bundled.get()) != nil)
    }

    /// Bind management's provider generation to the actual host process. This
    /// connection conveys ownership only, never consent to run in background.
    func followManagement(_ family: ConductorInstallation.Family) async {
        guard role == .host else { return }
        var nextLaunch = ContinuousClock.now
        while !Task.isCancelled && !stopping {
            do {
                let channel = try DaemonEndpoint(.management, target: family).connect()
                defer { channel.close() }
                _ = try await channel.request("runtime.owner", Data(), timeout: 5)
                managementReady.insert(family)
                await channel.waitForDisconnect()
                managementReady.remove(family)
            } catch DaemonTransportError.unavailable {
                // Only launch our own signed sibling. It serves providers even
                // when the remaining windows belong to the other edition.
                if family == ConductorInstallation.frontend, DaemonPair.current != nil,
                   !clients.isEmpty, ContinuousClock.now >= nextLaunch {
                    nextLaunch = .now.advanced(by: .seconds(2))
                    DaemonRuntime.launch(.management)
                }
            } catch {}
            try? await Task.sleep(for: .milliseconds(200), clock: .suspending)
        }
    }

    private func readyForOpen() throws -> Bool {
        let local = ConductorInstallation.frontend
        guard managementReady.contains(local) else { return false }
        // A previous host may have run providers in the opposite edition.
        // Wait for its owner handshake (retirement complete) or lock release.
        if DaemonPair.current != nil, !managementReady.contains(local.other) {
            return try !DaemonEndpoint(.management, target: local.other).isOwned()
        }
        return true
    }

    func attachHost(_ identity: DaemonIdentity) throws {
        guard role == .management, identity.peer == .host else { throw DaemonTransportError.untrustedPeer }
        guard !stopping, owner == nil, !retiringOwner else {
            throw ConductorError("Waiting for the previous host to shut down.")
        }
        owner = identity.audit
        providerOwner = DaemonPair.current != nil && identity.family == ConductorInstallation.frontend
    }

    func detachHost(_ identity: DaemonIdentity) async {
        guard identity.audit == owner else { return }
        owner = nil
        providerOwner = false
        retiringOwner = true
        let active = Array(requests.values)
        for request in active { request.cancel() }
        await onHostDetach()
        for request in active { _ = await request.result }
        retiringOwner = false
        scheduleExit(after: .seconds(3))
    }

    func perform(_ method: String, _ payload: Data, from identity: DaemonIdentity,
                 handle: @escaping DaemonService.Handler) async throws -> Data {
        guard identity.peer.permits(method, on: role) else { throw DaemonTransportError.untrustedPeer }
        if role == .host {
            // A replacement host must not let a project resume while the
            // previous host's managed turns are still touching its worktrees.
            if method == "project.open" {
                let deadline = SuspendingClock.now.advanced(by: .seconds(10))
                while try !stopping && !readyForOpen() {
                    guard SuspendingClock.now < deadline else { throw DaemonTransportError.unavailable }
                    try await Task.sleep(for: .milliseconds(50), clock: .suspending)
                }
            }
            guard !stopping else { throw DaemonTransportError.disconnected }
            if method == "side.read", identity.family != ConductorInstallation.frontend {
                throw DaemonTransportError.untrustedPeer
            }
            return try await DaemonIdentity.caller.withValue(identity.family) {
                try await handle(method, payload)
            }
        }
        // A cross-edition owner fences retirement only. Provider execution
        // and mobile control remain with the helper's own signed siblings.
        guard identity.family == ConductorInstallation.frontend else { throw DaemonTransportError.untrustedPeer }
        guard !stopping, let owner, identity.peer == .app || identity.audit == owner else {
            throw ConductorError("The host connection changed. Reconnect to Conductor.")
        }
        let id = UUID()
        let request = Task {
            try Task.checkCancellation()
            return try await handle(method, payload)
        }
        requests[id] = request
        defer { requests[id] = nil }
        return try await request.value
    }

    private func scheduleExit(after grace: Duration) {
        guard clients.isEmpty, !stopping else { return }
        idleTimer?.cancel()
        idleTimer = Task { [weak self] in
            do { try await Task.sleep(for: grace, clock: .suspending) } catch { return }
            await self?.stopIfIdle()
        }
    }

    private func stopIfIdle() async {
        guard clients.isEmpty, !Task.isCancelled else { return }
        if providerOwner || retiringOwner {
            await onIdle()
        } else {
            stop()
        }
    }

    func stop() {
        stopping = true
        idleTimer?.cancel()
        exit.finish()
    }
}

public enum DaemonService {
    public typealias Handler = @Sendable (String, Data) async throws -> Data

    /// Both helpers use the same singleton, dispatch and shutdown rules.
    /// Handle connections independently so a provider callback can enter the
    /// host while its initiating call is awaiting a management reply.
    public static func run(_ role: DaemonRole, onStart: @escaping @Sendable () async -> Void = {},
                           onStop: @escaping @Sendable () async -> Void = {},
                           onAppDetach: @escaping @Sendable () async -> Void = {},
                           onIdle: @escaping @Sendable () async -> Void = {},
                           onHostDetach: @escaping @Sendable () async -> Void = {},
                           handle: @escaping Handler) async {
        do {
            let endpoint = try DaemonEndpoint(role)
            let (fd, lock) = try endpoint.listen()
            defer { Darwin.close(lock) }
            let leases = DaemonLeases(role, onAppDetach: onAppDetach, onIdle: onIdle, onHostDetach: onHostDetach)
            let signals = [SIGTERM, SIGINT].map { number in
                signal(number, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
                source.setEventHandler { Task { await leases.stop() } }
                source.activate()
                return source
            }
            defer { for signal in signals { signal.cancel() } }
            let listener = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global())
            // A project supports 64 workers plus 64 helpers concurrently.
            // Leave room for leases, polls, callbacks, control and other projects.
            var limits = rlimit()
            if getrlimit(RLIMIT_NOFILE, &limits) == 0, limits.rlim_cur < 1024 {
                limits.rlim_cur = min(1024, limits.rlim_max)
                _ = setrlimit(RLIMIT_NOFILE, &limits)
            }
            let admission = DispatchSemaphore(value: 512)
            listener.setEventHandler {
                while true {
                    let client = Darwin.accept(fd, nil, nil)
                    guard client >= 0 else { break }
                    guard admission.wait(timeout: .now()) == .success else { Darwin.close(client); continue }
                    do { try DaemonEndpoint.configure(client) }
                    catch { Darwin.close(client); admission.signal(); continue }
                    Task {
                        defer { admission.signal() }
                        guard let peer = try? DaemonPeer.authenticate(client, on: role, accepting: true) else { Darwin.close(client); return }
                        let channel = DaemonChannel(client)
                        defer { channel.close() }
                        await serve(channel, identity: peer, leases: leases, handle: handle)
                    }
                }
            }
            listener.setCancelHandler { Darwin.close(fd) }
            await onStart()
            await leases.start()
            listener.activate()
            let local = ConductorInstallation.frontend
            let owners = (DaemonPair.current == nil ? [local] : [local, local.other]).map { family in
                Task { await leases.followManagement(family) }
            }
            for await _ in leases.stopped {}
            listener.cancel()
            unlink(endpoint.path)
            await onStop()
            for owner in owners { owner.cancel() }
        } catch DaemonTransportError.unavailable {
            // Another instance already owns this role.
        } catch {
            FileHandle.standardError.write(Data("Conductor service startup failed: \(error.localizedDescription)\n".utf8))
        }
    }

    private static func serve(_ channel: DaemonChannel, identity: DaemonIdentity,
                              leases: DaemonLeases, handle: @escaping Handler) async {
        let timer = channel.deadline(10)
        defer { timer.cancel() }
        do {
            let (method, request) = try await channel.receive()
            timer.cancel()
            let reply: Data
            switch method {
            case "runtime.lease":
                let id = try await leases.attach(identity.peer, family: identity.family)
                do {
                    try await channel.send("ok", Data())
                    await channel.waitForDisconnect()
                } catch {}
                await leases.detach(id)
                return
            case "runtime.owner":
                try await leases.attachHost(identity)
                do {
                    try await channel.send("ok", Data())
                    await channel.waitForDisconnect()
                } catch {}
                await leases.detachHost(identity)
                return
            case "runtime.status":
                reply = try await DaemonRPC.encode(leases.status(for: identity.family))
            default:
                reply = try await leases.perform(method, request, from: identity, handle: handle)
            }
            let writeTimer = channel.deadline(15)
            defer { writeTimer.cancel() }
            try await channel.send("ok", reply)
        } catch {
            let writeTimer = channel.deadline(2)
            defer { writeTimer.cancel() }
            try? await channel.send("error", Data(error.localizedDescription.utf8))
        }
    }
}

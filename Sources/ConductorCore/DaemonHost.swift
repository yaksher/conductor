import Foundation

/// One authoritative writer per canonical project root. A second attach can
/// arrive while Git validation or journal recovery is still in flight.
actor HostRegistry {
    typealias Factory = @Sendable (ProjectLocation, PromptLibrary, Int, Int, Int) async throws -> ProjectEngine

    private struct Opening {
        let id = UUID()
        let task: Task<ProjectEngine, Error>
    }

    private let factory: Factory
    private var engines = [String: ProjectEngine]()
    private var membership = [String: Set<ConductorInstallation.Family>]()
    private var opening = [String: Opening]()
    private var stopping = false

    init(factory: @escaping Factory = { location, prompts, workers, coordinators, subagents in
        try ProjectEngine(location: location, initialPrompts: prompts, initialMaxWorkers: workers, initialMaxCoordinators: coordinators,
                          initialMaxSubagents: subagents, sideChatReply: { try await HostSideChat.shared.reply($0) },
                          provider: { HostProviderRouter() })
    }) {
        self.factory = factory
    }

    func open(_ location: ProjectLocation, initialPrompts: PromptLibrary = .defaults,
              initialMaxWorkers: Int = ProjectSettings.defaultMaxWorkers,
              initialMaxCoordinators: Int = ProjectSettings.defaultMaxCoordinators,
              initialMaxSubagents: Int = ProjectSettings.defaultMaxSubagents) async throws -> ProjectEngine {
        guard !stopping else { throw ConductorError("The project host is closing.") }
        let canonical = ProjectLocation(root: location.root)
        guard location.root.isFileURL, location.root.host?.isEmpty != false, location == canonical else {
            throw ConductorError("Open a local project with its standard storage directory.")
        }
        let key = canonical.id
        if let existing = engines[key] {
            membership[key, default: []].insert(DaemonIdentity.caller.get())
            return existing
        }
        let pending: Opening
        if let existing = opening[key] {
            pending = existing
        } else {
            pending = Opening(task: Task.detached(priority: .userInitiated) { [factory] in
                try await factory(canonical, initialPrompts, initialMaxWorkers, initialMaxCoordinators, initialMaxSubagents)
            })
            opening[key] = pending
        }
        defer { if opening[key]?.id == pending.id { opening[key] = nil } }
        let engine = try await pending.task.value
        guard !stopping else { throw ConductorError("The project host is closing.") }
        membership[key, default: []].insert(DaemonIdentity.caller.get())
        engines[key] = engine
        return engine
    }

    func engine(_ projectID: String) throws -> ProjectEngine {
        guard !stopping, let engine = engines[projectID] else {
            throw ConductorError("The project is no longer open. Reconnect to the host.")
        }
        return engine
    }

    func projectIDs() -> [String] {
        engines.keys.filter { membership[$0]?.contains(DaemonIdentity.caller.get()) == true }.sorted()
    }

    /// Includes background projects. Never expose the dictionary's path keys to clients.
    func mobileEngines(for family: ConductorInstallation.Family = ConductorInstallation.frontend) -> [ProjectEngine] {
        stopping ? [] : engines.compactMap { membership[$0.key]?.contains(family) == true ? $0.value : nil }
    }

    // Inspect all writers without attaching the caller or changing family membership.
    func hasActivity() async -> Bool {
        guard !stopping, opening.isEmpty else { return true }
        let current = Array(engines.values)
        for engine in current {
            if await engine.hasQuitActivity { return true }
        }
        return stopping || !opening.isEmpty || engines.count != current.count
    }

    func shutdown() async {
        guard !stopping else { return }
        stopping = true
        let pending = Array(opening.values)
        opening.removeAll()
        await withTaskGroup(of: Void.self) { group in
            for engine in engines.values { group.addTask { await engine.shutdown() } }
            for entry in pending {
                group.addTask {
                    if let engine = try? await entry.task.value { await engine.shutdown() }
                }
            }
        }
        engines.removeAll()
        membership.removeAll()
    }
}

extension ProjectSnapshot {
    package var hasQuitActivity: Bool {
        activeCount > 0 || multiplayer.mode == .hosting || !approvals.isEmpty ||
            state.agents.values.contains { !$0.queue.isEmpty } || state.remoteJobs?.isEmpty == false
    }
}

private extension ProjectEngine {
    var hasQuitActivity: Bool { snapshot().hasQuitActivity }
}

public enum HostDaemon {
    public static func run() async {
        let registry = HostRegistry()
        let projects = HostProjectRPC(registry: registry)
        let desktop = HostMobileRPC(registry: registry, family: .desktop)
        let metal = HostMobileRPC(registry: registry, family: .metal)
        await DaemonService.run(.host, onStop: { await registry.shutdown() }) { method, payload in
            switch method {
            case "runtime.projects": return try await DaemonRPC.encode(registry.projectIDs())
            case "runtime.activity":
                if await desktop.hasLiveListener { return try DaemonRPC.encode(true) }
                if await metal.hasLiveListener { return try DaemonRPC.encode(true) }
                return try await DaemonRPC.encode(registry.hasActivity())
            case "mobile.session":
                let mobile = DaemonIdentity.caller.get() == .desktop ? desktop : metal
                return try await mobile.handle(method, payload)
            case "side.read": return try await HostSideChat.shared.handle(payload)
            default: return try await projects.handle(method, payload)
            }
        }
    }
}

import ConductorCore
import Foundation

/// Live subscriptions outlast selection. History readers and direct fixtures
/// instead belong to one presentation and are closed when it goes away.
@MainActor final class MetalProjects {
    private(set) var sessions = [String: Session]()
    private var opening = [String: Task<Session, Error>]()
    private var restoration: Task<Void, Never>?
    private var stopped = false
    private(set) var restoreIncomplete = false
    var restoring: Bool { restoration != nil }
    var hasPendingActivity: Bool {
        restoring || !opening.isEmpty || sessions.values.contains { $0.engine?.client?.hasPendingActivity == true }
    }

    private let attach: @MainActor (Desktop, ProjectLocation) async throws -> Session
    private let mobileRunning: @MainActor @Sendable () async throws -> Bool

    init(attach: @escaping @MainActor (Desktop, ProjectLocation) async throws -> Session = {
        try await Session($0, location: $1, history: false)
    }, mobileRunning: @escaping @MainActor @Sendable () async throws -> Bool = {
        try await MobileClient().status().running
    }) {
        self.attach = attach
        self.mobileRunning = mobileRunning
    }

    private var busy: Bool {
        hasPendingActivity || restoreIncomplete || sessions.values.contains {
            $0.reconnecting || $0.latest?.hasQuitActivity != false
        }
    }

    func hasActiveWork(timeout: Duration = .seconds(2),
                       pairedActivity: @escaping @Sendable () async throws -> Bool = {
                           try await DaemonRuntime.pairedHostActivity()
                       }) async -> Bool {
        if busy { return true }
        let clients = sessions.values.compactMap { $0.engine?.client }
        let activity = await beforeDeadline(timeout) { [mobileRunning] in
            await withTaskGroup(of: Bool.self) { group in
                group.addTask {
                    do { return try await pairedActivity() }
                    catch { return true }
                }
                // One listener per app family, including when no projects are open.
                group.addTask {
                    do { return try await mobileRunning() }
                    catch { return true }
                }
                for client in clients {
                    group.addTask {
                        do {
                            let state = try await client.snapshot()
                            return state.hasQuitActivity
                        } catch { return true }
                    }
                }
                for await active in group where active {
                    group.cancelAll()
                    return true
                }
                return false
            }
        }
        return busy || activity != false
    }

    func open(_ desktop: Desktop, location: ProjectLocation, history: Bool) async throws -> Session {
        guard !stopped else { throw CancellationError() }
        if history {
            return try await Session(desktop, location: location, history: history)
        }
        if let current = sessions[location.id] { return current }
        if let task = opening[location.id] { return try await task.value }
        let task = Task {
            defer { opening[location.id] = nil }
            let session = try await attach(desktop, location)
            guard !stopped, !Task.isCancelled else {
                await session.shutdown()
                throw CancellationError()
            }
            sessions[location.id] = session
            session.listen()
            return session
        }
        opening[location.id] = task
        return try await task.value
    }

    func park(_ session: Session?) async {
        guard let session else { return }
        if sessions[session.location.id] === session { session.park() }
        else { await session.shutdown() }
    }

    func restore(_ desktop: Desktop, selectRecent: Bool = true,
                 openProjects: @escaping @MainActor () async throws -> [String] = { try await DaemonRuntime.openProjects() }) {
        guard !stopped, !restoring else { return }
        restoreIncomplete = false
        restoration = Task {
            defer { restoration = nil }
            do {
                let paths = try await openProjects()
                // Only an explicit live selection may promote a history entry
                // to a subscription, even if Standard already hosts it.
                let history = Set(desktop.preferences.stringArray(forKey: "metal.history") ?? [])
                var failures = [String]()
                for path in paths where !history.contains(path) {
                    try Task.checkCancellation()
                    let url = URL(fileURLWithPath: path, isDirectory: true)
                    do {
                        let location = await Task.detached { ProjectLocation(root: url) }.value
                        guard location.id == path else { throw ConductorError("The folder points to a different project.") }
                        _ = try await open(desktop, location: location, history: false)
                    } catch { failures.append("\(url.lastPathComponent) — \(error.localizedDescription)") }
                }
                try Task.checkCancellation()
                if !failures.isEmpty {
                    restoreIncomplete = true
                    desktop.notify(failures.joined(separator: "\n"))
                }
                desktop.refreshProjectList()
                desktop.view.refresh()
                guard selectRecent, desktop.session == nil, !desktop.view.loading else { return }
                if let path = desktop.view.recent.first(where: { sessions[$0] != nil && !history.contains($0) }) {
                    desktop.openFolder(URL(fileURLWithPath: path), history: false)
                } else if paths.isEmpty, let path = desktop.view.recent.first,
                          FileManager.default.fileExists(atPath: path) {
                    desktop.openFolder(URL(fileURLWithPath: path), history: history.contains(path))
                }
            } catch {
                guard !Task.isCancelled else { return }
                restoreIncomplete = true
                desktop.notify("Couldn’t reconnect to background services. \(error.localizedDescription)")
            }
        }
    }

    func shutdown() async {
        stopped = true
        restoration?.cancel()
        let pending = Array(opening.values)
        for task in pending { task.cancel() }
        for task in pending { _ = await task.result }
        for session in sessions.values { await session.shutdown() }
        sessions.removeAll()
    }
}

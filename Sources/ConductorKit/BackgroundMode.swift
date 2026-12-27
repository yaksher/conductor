import ConductorCore
import Observation
import ServiceManagement
import SwiftUI

/// Reconcile with macOS instead of persisting a second, potentially stale,
/// copy of the user's choice in defaults.
protocol BackgroundRegistration {
    var status: SMAppService.Status { get }
    var isPackaged: Bool { get }
    @MainActor func startIfNeeded()
    @MainActor func startFallback()
    func restartMenu() async throws
    func register() throws
    func unregister() async throws
}

extension SMAppService: BackgroundRegistration {
    private var menuJob: String {
        let label = String(ConductorInstallation.menuPlistName.dropLast(".plist".count))
        return "gui/\(getuid())/\(label)"
    }

    func restartMenu() async throws {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/launchctl")
        process.arguments = ["kickstart", "-k", menuJob]
        process.standardError = FileHandle.nullDevice
        let result: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do { try process.run() }
            catch { continuation.resume(throwing: error) }
        }
        guard result == 0 else {
            throw NSError(domain: "Conductor.Menu", code: Int(result), userInfo: [
                NSLocalizedDescriptionKey: "macOS couldn’t restart the menu bar item (code \(result)). Try repairing its registration."
            ])
        }
    }

    @MainActor func startIfNeeded() {
        // Ask launchd to start the existing job once. No -k, bootstrap or
        // registration changes. A stale signature requires explicit repair.
        guard isPackaged, status == .enabled, !BackgroundAgent.hasMenuApplication else { return }
        let process = Process()
        process.executableURL = URL(filePath: "/bin/launchctl")
        process.arguments = ["kickstart", menuJob]
        process.standardError = FileHandle.nullDevice
        try? process.run()
    }

    @MainActor func startFallback() {
        guard isPackaged, status == .enabled, !BackgroundAgent.hasMenuApplication else { return }
        let process = Process()
        process.executableURL = ConductorInstallation.executable("ConductorManagement")
        process.arguments = ["--menu"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
    }

    var isPackaged: Bool {
        guard let app = ConductorInstallation.appURL else { return false }
        let plist = app.appending(path: "Contents/Library/LaunchAgents/\(ConductorInstallation.menuPlistName)")
        let helper = ConductorInstallation.executable("ConductorManagement")
        return FileManager.default.isReadableFile(atPath: plist.path)
            && FileManager.default.isExecutableFile(atPath: helper.path)
    }
}

enum BackgroundHandoff: Equatable {
    case ready, unavailable, disconnected, mobileBusy

    // A denied or revoked permission never turns an opt-in into a forced quit.
    var canQuitAnyway: Bool { self == .disconnected || self == .mobileBusy }
}

@Observable @MainActor
final class BackgroundMode {
    private let service: any BackgroundRegistration
    private let menuConnected: () async -> Bool
    private let appConnected: () async -> Bool
    private let timeout: Duration
    private(set) var status: SMAppService.Status
    private var recovery: Task<Void, Never>?
    private var attemptedStart = false {
        didSet { if !attemptedStart { recovery?.cancel(); recovery = nil } }
    }
    private(set) var ready = false
    private(set) var changing = false
    private(set) var issue: String?
    var enabled: Bool { status == .enabled }
    // A never-registered agent can report notFound even when its bundle is
    // complete. Only an explicit user action may try to register it.
    var canRegister: Bool { status == .notRegistered || (status == .notFound && service.isPackaged) }

    init(service: any BackgroundRegistration = BackgroundAgent.service,
         menuConnected: @escaping () async -> Bool = { await DaemonRuntime.menuConnected() },
         appConnected: @escaping () async -> Bool = { await DaemonRuntime.appConnected() },
         timeout: Duration = .seconds(2)) {
        self.service = service
        self.menuConnected = menuConnected
        self.appConnected = appConnected
        self.timeout = timeout
        status = service.status
    }

    func refresh() {
        let current = service.status
        if current != status {
            attemptedStart = false
            status = current
            ready = false
            issue = nil
        }
    }

    private func probeMenu(remaining: Duration = .milliseconds(750)) async -> Bool {
        await beforeDeadline(min(.milliseconds(750), remaining), read: menuConnected) ?? false
    }

    func checkConnection() async {
        refresh()
        guard enabled, !changing else { return }
        let connected = await probeMenu()
        refresh()
        if enabled, !changing, !Task.isCancelled { recordConnection(connected) }
    }

    private func recordConnection(_ connected: Bool) {
        ready = connected
        if connected { attemptedStart = false }
        else if !attemptedStart {
            attemptedStart = true
            service.startIfNeeded()
            guard service.isPackaged else { return }
            recovery = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
                await self?.recoverMenu()
            }
        }
    }

    private func recoverMenu() async {
        refresh()
        guard enabled, attemptedStart, !Task.isCancelled else { return }
        let connected = await probeMenu()
        refresh()
        guard enabled, attemptedStart, !Task.isCancelled else { return }
        if connected { recordConnection(true) }
        else { service.startFallback() }
    }

    func restart() async {
        refresh()
        guard enabled, !changing, service.isPackaged else { return }
        changing = true
        defer { changing = false }
        issue = nil
        let connected = await appConnected()
        refresh()
        guard enabled, !Task.isCancelled else { return }
        guard connected else {
            issue = "Wait for Conductor to connect to both services before restarting the menu bar item."
            return
        }
        ready = false
        do {
            try await service.restartMenu()
            attemptedStart = true
            refresh()
            _ = await waitForMenu()
        } catch {
            refresh()
            if enabled { issue = error.localizedDescription }
        }
    }

    /// A newly signed app may leave launchd pointing at an obsolete job.
    /// Only a user action may replace it, even when a manual menu is alive.
    func repair() async {
        refresh()
        guard enabled, !changing, service.isPackaged else { return }
        changing = true
        issue = nil
        let connected = await appConnected()
        refresh()
        guard enabled, !Task.isCancelled, connected else {
            changing = false
            if enabled { issue = "Wait for Conductor to connect to both services before repairing the menu bar item." }
            return
        }
        do { try await service.unregister() }
        catch {
            changing = false
            refresh()
            issue = error.localizedDescription
            return
        }
        changing = false
        refresh()
        guard canRegister else {
            if enabled { issue = "macOS hasn’t removed the previous menu bar item yet." }
            return
        }
        await prepare(allowRegistration: true)
    }

    /// Registration is allowed only after the user explicitly chooses it.
    /// An already enabled agent still needs to prove it holds *both* leases
    /// before the UI can release its own.
    @discardableResult
    func prepare(allowRegistration: Bool) async -> Bool {
        guard !changing else { return false }
        changing = true
        defer { changing = false }
        refresh()
        issue = nil
        if allowRegistration, canRegister {
            do { try service.register() }
            catch {
                refresh()
                if status != .requiresApproval { issue = error.localizedDescription }
                return false
            }
            refresh()
            if canRegister { issue = "macOS didn’t register the background item. Try again." }
        }
        return await waitForMenu()
    }

    private func waitForMenu() async -> Bool {
        let deadline = ContinuousClock.now + timeout
        repeat {
            guard enabled, !Task.isCancelled else { return false }
            // A zero retry budget still permits a single bounded probe.
            let remaining = timeout == .zero ? .milliseconds(750) : ContinuousClock.now.duration(to: deadline)
            let connected = await probeMenu(remaining: remaining)
            refresh()
            guard enabled, !Task.isCancelled else { return false }
            recordConnection(connected)
            if connected { return true }
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: min(.milliseconds(200), ContinuousClock.now.duration(to: deadline)))
            refresh()
        } while ContinuousClock.now < deadline
        return false
    }

    func handoff(allowRegistration: Bool, prepareToDetach: () async -> Bool) async -> BackgroundHandoff {
        guard await prepare(allowRegistration: allowRegistration) else {
            return enabled && issue == nil ? .disconnected : .unavailable
        }
        // A command or pairing cancellation can take time. Keep all clients
        // attached and usable until the last permission and lease check passes.
        let drained = await prepareToDetach()
        await checkConnection()
        guard enabled else { return .unavailable }
        guard ready else { return .disconnected }
        return drained ? .ready : .mobileBusy
    }

    func disable(confirmInterruption: () -> Bool = { false }) async {
        guard !changing else { return }
        refresh()
        guard enabled || status == .requiresApproval else { return }
        changing = true
        defer { changing = false }
        issue = nil
        // Unregistering kills the menu process. Make sure the foreground
        // leases are holding our projects before removing an active agent.
        if enabled, !(await appConnected()), !confirmInterruption() { return }
        do {
            try await service.unregister()
            refresh()
            if enabled || status == .requiresApproval { issue = "macOS hasn’t removed the background item yet." }
        } catch {
            refresh()
            issue = error.localizedDescription
        }
    }

    var explanation: String? {
        if let issue { return issue }
        switch status {
        case .enabled:
            return ready || changing ? nil : "The menu bar item hasn’t connected to both services. Keep Conductor open until it connects."
        case .requiresApproval:
            return "Background activity is off. Allow Conductor in System Settings under Login Items to turn it on."
        case .notRegistered: return nil
        case .notFound:
            return canRegister ? nil : "To use background activity, open a signed copy of Conductor.app that includes the menu bar item."
        @unknown default: return "macOS couldn’t verify background permission."
        }
    }
}

struct BackgroundSettings: View {
    let mode: BackgroundMode

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Toggle("Run Conductor in the background", isOn: Binding(get: { mode.enabled }, set: { enable in
                    Task {
                        if enable { await mode.prepare(allowRegistration: true) }
                        else { await mode.disable(confirmInterruption: confirmInterruption) }
                    }
                }))
                .toggleStyle(.switch)
                .disabled(mode.changing || (!mode.enabled && !mode.canRegister))
                if mode.changing { ProgressView().controlSize(.small) }
            }
            Text("Keep agents, multiplayer hosting and mobile control running after you quit. A menu bar item starts at login. Changes apply immediately.")
                .font(.callout).foregroundStyle(Color.mutedInk)
            if let explanation = mode.explanation {
                Text(explanation).font(.callout).foregroundStyle(Color.trouble)
            }
            if mode.enabled {
                HStack {
                    Button("Restart Menu Bar Item") { Task { await mode.restart() } }
                        .help("Restart the menu bar item without changing your login settings.")
                    Button("Repair Menu Bar Registration") { Task { await mode.repair() } }
                        .help("Remove and register the login item again if it stopped launching after an update.")
                }
                .disabled(mode.changing)
            }
            if mode.status == .requiresApproval {
                HStack {
                    Button("Open Login Items…") { SMAppService.openSystemSettingsLoginItems() }
                    Button("Remove Request") { Task { await mode.disable() } }
                }
                .disabled(mode.changing)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .task {
            while !Task.isCancelled {
                await mode.checkConnection()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func confirmInterruption() -> Bool {
        let alert = NSAlert()
        alert.messageText = "Turn off background activity anyway?"
        alert.informativeText = "Conductor hasn’t reconnected to both services. Turning off the menu bar item now may interrupt work, multiplayer hosting or mobile control."
        alert.addButton(withTitle: "Keep On")
        alert.addButton(withTitle: "Turn Off Anyway").hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }
}

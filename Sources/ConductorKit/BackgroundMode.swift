import ConductorCore
import Observation
import ServiceManagement
import SwiftUI

/// Reconcile with macOS instead of persisting a second, potentially stale,
/// copy of the user's choice in defaults.
protocol BackgroundRegistration {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister() async throws
}

extension SMAppService: BackgroundRegistration {}

@Observable @MainActor
final class BackgroundMode {
    private let service: any BackgroundRegistration
    private let menuConnected: () async -> Bool
    private let appConnected: () async -> Bool
    private let timeout: Duration
    private(set) var status: SMAppService.Status
    private(set) var ready = false
    private(set) var changing = false
    private(set) var issue: String?
    var enabled: Bool { status == .enabled }

    init(service: any BackgroundRegistration = BackgroundAgent.service,
         menuConnected: @escaping () async -> Bool = { await DaemonRuntime.menuConnected() },
         appConnected: @escaping () async -> Bool = { await DaemonRuntime.appConnected() },
         timeout: Duration = .seconds(5)) {
        self.service = service
        self.menuConnected = menuConnected
        self.appConnected = appConnected
        self.timeout = timeout
        status = service.status
    }

    func refresh() {
        let current = service.status
        if current != status {
            status = current
            ready = false
            issue = nil
        }
    }

    func checkConnection() async {
        refresh()
        guard enabled, !changing else { return }
        let connected = await menuConnected()
        refresh()
        if enabled, !changing { ready = connected }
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
        if allowRegistration, status == .notRegistered {
            do { try service.register() }
            catch {
                refresh()
                if status != .requiresApproval { issue = error.localizedDescription }
                return false
            }
            refresh()
            if status == .notRegistered { issue = "macOS didn’t register the background item. Try again." }
        }
        let deadline = ContinuousClock.now + timeout
        while enabled, !Task.isCancelled {
            let connected = await menuConnected()
            refresh()
            guard enabled, !Task.isCancelled else { return false }
            ready = connected
            if connected { return true }
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(200))
            refresh()
        }
        return false
    }

    func disable() async {
        guard !changing else { return }
        refresh()
        guard enabled || status == .requiresApproval else { return }
        changing = true
        defer { changing = false }
        issue = nil
        // Unregistering kills the menu process. Make sure the foreground
        // leases are holding our projects before removing an active agent.
        if enabled, !(await appConnected()) {
            issue = "Conductor hasn’t connected to both services. Try again after it reconnects."
            return
        }
        do {
            try await service.unregister()
            refresh()
            if status != .notRegistered { issue = "macOS hasn’t removed the background item yet." }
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
            return "To use background activity, open a signed copy of Conductor.app that includes the menu bar item."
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
                        else { await mode.disable() }
                    }
                }))
                .toggleStyle(.switch)
                .disabled(mode.changing || mode.status == .notFound || mode.status == .requiresApproval)
                if mode.changing { ProgressView().controlSize(.small) }
            }
            Text("Keep agents, multiplayer hosting and mobile control running after you quit. A menu bar item starts at login. Changes apply immediately.")
                .font(.callout).foregroundStyle(Color.mutedInk)
            if let explanation = mode.explanation {
                Text(explanation).font(.callout).foregroundStyle(Color.trouble)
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
}

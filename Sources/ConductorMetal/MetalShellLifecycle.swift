import AppKit
import ConductorCore
import ServiceManagement

struct MetalShellPosition: Codable, Equatable {
    let id: String
    let sequence: Int64

    static func scope(_ snapshot: ProjectSnapshot) -> String {
        guard snapshot.multiplayer.isRemote else { return snapshot.multiplayer.mode == .joining ? "joining" : "" }
        return "remote." + (snapshot.humanChat?.scope ?? snapshot.multiplayer.machineID)
    }

    static func key(project: String, scope: String, agent: String, filtered: Bool) -> String {
        let parts = [project, scope, agent, filtered ? "forYou" : "full"]
        return "metal.position." + parts.map { "\($0.utf8.count):" + $0 }.joined()
    }
}

extension Desktop {
    func startHosting() {
        guard !leasesStarted, ConductorInstallation.appURL != nil else { return }
        leasesStarted = true
        DaemonRuntime.shared.start()
        attachMobile()
        Task { await BackgroundMode.shared.checkConnection() }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard leasesStarted else { return }
        Task { await mobileControl?.refresh() }
        Task { await BackgroundMode.shared.checkConnection() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if leasesStarted { DaemonRuntime.shared.stop() }
    }

    @objc func backgroundSettings(_ notification: Notification?) {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        if window.attachedSheet == nil { showGlobalSettings() }
    }

    private func quitChoice(_ dialog: Dialog, _ actions: [String], close: String = "Cancel") async -> Int? {
        guard let window, window.attachedSheet == nil else { return nil }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        return await withCheckedContinuation { continuation in
            dialog.present(actions, close: close, cautious: true, parent: window) { choice in
                continuation.resume(returning: choice)
            }
        }
    }

    enum InterruptionChoice: String {
        case loginItems = "Open Login Items…"
        case register = "Run in Background"
        case quit = "Quit Anyway"
    }

    func reviewInterruption(needsApproval: Bool, canRegister: Bool, explanation: String?) async -> InterruptionChoice? {
        let warning = Dialog("Keep Conductor running in the background?",
            "Quitting may interrupt active work, multiplayer hosting or Metal mobile control.")
        warning.label("Shared work and hosting may continue if another Conductor app or menu bar item is running.")
        warning.label(explanation ?? "A menu bar item can keep working after you quit and start at login.")
        var options: [InterruptionChoice] = [.quit]
        if needsApproval { options.insert(.loginItems, at: 0) }
        else if canRegister { options.insert(.register, at: 0) }
        guard let choice = await quitChoice(warning, options.map(\.rawValue)) else { return nil }
        return options[choice]
    }

    func approveTermination() async -> Bool {
        let background = BackgroundMode.shared
        guard !background.changing else { notify("Wait for background settings to finish changing."); return false }
        background.refresh()
        var register = false
        if !background.enabled && leasesStarted {
            let active = await projects.hasActiveWork()
            background.refresh()
            if !background.enabled && (active || mobileControl?.running == true || mobileControl?.starting == true ||
                                       mobileControl?.busy == true || mobileControl?.statusUnavailable == true || projects.hasPendingActivity) {
                switch await reviewInterruption(needsApproval: background.status == .requiresApproval,
                                                canRegister: background.canRegister,
                                                explanation: background.explanation) {
                case .loginItems: SMAppService.openSystemSettingsLoginItems(); return false
                case .register: register = true
                case .quit: break
                case nil: return false
                }
            }
        }
        if unsavedCount > 0 {
            let detail = "\(unsavedCount) unsent draft\(unsavedCount == 1 ? "" : "s") will be lost."
            guard await quitChoice(Dialog("Discard unsent messages?", detail),
                                   ["Discard and Quit"], close: "Keep Editing") == 0 else { return false }
        }
        guard leasesStarted && (background.enabled || register) else {
            if await prepareMobileDetach() { return true }
            let warning = Dialog("Mobile access is still updating", "Quitting now may interrupt the change.")
            return await quitChoice(warning, ["Quit Anyway"]) == 0
        }
        let result = await background.handoff(allowRegistration: register) { await self.prepareMobileDetach() }
        if result == .ready { return true }
        if result.canQuitAnyway {
            let reason = result == .mobileBusy ? "Mobile access is still updating." :
                "The menu bar item hasn’t connected to both services. Quitting may interrupt active work."
            return await quitChoice(Dialog("Quit without waiting?", reason), ["Quit Anyway"]) == 0
        }
        let issue = Dialog("Conductor is staying open", background.explanation ?? "Check background activity in Global Settings.")
        if background.status == .requiresApproval {
            if await quitChoice(issue, ["Open Login Items…"]) == 0 { SMAppService.openSystemSettingsLoginItems() }
        } else { _ = await quitChoice(issue, [], close: "OK") }
        return false
    }
}

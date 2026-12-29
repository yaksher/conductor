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
                let warning = Dialog("Keep Conductor running in the background?",
                    "Quitting may interrupt active work, multiplayer hosting or Metal mobile control.")
                warning.label(background.explanation ?? "A menu bar item can keep working after you quit and start at login.")
                let approval = background.status == .requiresApproval
                let options = (approval || background.canRegister) ?
                    [approval ? "Open Login Items…" : "Run in Background", "Stop and Quit"] : ["Stop and Quit"]
                guard let choice = warning.show(options, cautious: true) else { return false }
                if options[choice] != "Stop and Quit" {
                    if approval { SMAppService.openSystemSettingsLoginItems(); return false }
                    register = true
                }
            }
        }
        if unsavedCount > 0 {
            let detail = "\(unsavedCount) unsent draft\(unsavedCount == 1 ? "" : "s") will be lost."
            guard Dialog("Discard unsent messages?", detail)
                .show(["Discard and Quit"], close: "Keep Editing", cautious: true) == 0 else { return false }
        }
        guard leasesStarted && (background.enabled || register) else {
            if await prepareMobileDetach() { return true }
            return Dialog("Mobile access is still updating", "Quitting now may interrupt the change.").confirm("Quit Anyway")
        }
        let result = await background.handoff(allowRegistration: register) { await self.prepareMobileDetach() }
        if result == .ready { return true }
        if result.canQuitAnyway {
            let reason = result == .mobileBusy ? "Mobile access is still updating." :
                "The menu bar item hasn’t connected to both services. Quitting may interrupt active work."
            return Dialog("Quit without waiting?", reason).confirm("Quit Anyway")
        }
        let issue = Dialog("Conductor is staying open", background.explanation ?? "Check background activity in Global Settings.")
        if background.status == .requiresApproval {
            if issue.show(["Open Login Items…"]) == 0 { SMAppService.openSystemSettingsLoginItems() }
        } else { _ = issue.show(close: "OK") }
        return false
    }
}

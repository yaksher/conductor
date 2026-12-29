import AppKit
import ConductorCore
import ServiceManagement

/// The --menu invocation is an accessory app, separate from the management
/// server. Unregistering it must never take a foreground project's server down.
@MainActor
final class DaemonMenu: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let service = BackgroundAgent.service
    private let name = ConductorInstallation.displayName
    private var openError: String?
    private var item: NSStatusItem?
    private let status = NSMenuItem(title: "Connecting…", action: nil, keyEquivalent: "")
    private var monitor: Task<Void, Never>?

    static func run() {
        guard ConductorInstallation.appURL != nil, let instance = MenuInstance(),
              !BackgroundAgent.hasMenuApplication else { return }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let menu = DaemonMenu()
        app.delegate = menu
        withExtendedLifetime((menu, instance)) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        monitor = Task {
            guard await BackgroundAgent.waitForApproval(), service.status == .enabled else {
                NSApp.terminate(nil)
                return
            }
            installMenu()
        }
    }

    private func installMenu() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.item = item
        item.button?.image = NSImage(systemSymbolName: "waveform.circle", accessibilityDescription: name)
        item.button?.toolTip = name
        let menu = NSMenu()
        menu.delegate = self
        menu.addItem(status)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Open " + name, action: #selector(openConductor), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Background Settings…", action: #selector(openSettings), keyEquivalent: "").target = self
        item.menu = menu

        DaemonRuntime.shared.start()
        monitor = Task {
            // A change in Login Items can happen with the GUI closed. Stop
            // renewing our leases even if macOS leaves the process running.
            while !Task.isCancelled {
                guard service.status == .enabled else {
                    NSApp.terminate(nil)
                    return
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        monitor?.cancel()
        DaemonRuntime.shared.stop()
    }

    func menuWillOpen(_ menu: NSMenu) {
        if let openError {
            status.title = openError
            self.openError = nil
            return
        }
        Task {
            status.title = await DaemonRuntime.menuConnected()
                ? "\(name) services are running" : "Reconnecting to \(name)…"
        }
    }

    @objc private func openConductor() { openApp(settings: false) }
    @objc private func openSettings() { openApp(settings: true) }

    private func openApp(settings: Bool) {
        guard let url = ConductorInstallation.appURL else { return }
        let executable = ConductorInstallation.appExecutable
        if let app = NSWorkspace.shared.runningApplications.first(where: {
            $0.executableURL?.resolvingSymlinksInPath() == executable && !$0.isTerminated
        }) {
            app.activate(options: [.activateAllWindows])
            if settings {
                DistributedNotificationCenter.default().postNotificationName(
                    BackgroundAgent.showSettings, object: String(app.processIdentifier),
                    userInfo: nil, deliverImmediately: true)
            }
            return
        }
        // This accessory process is inside the same bundle and can otherwise
        // be mistaken for the regular application by Launch Services.
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.createsNewApplicationInstance = true
        if settings { configuration.arguments = [BackgroundAgent.settingsArgument] }
        Task {
            do {
                _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
            } catch {
                openError = error.localizedDescription
            }
        }
    }
}

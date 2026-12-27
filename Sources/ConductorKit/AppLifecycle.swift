import AppKit
import ConductorCore
import ServiceManagement
import SwiftUI

@MainActor
final class AppLifecycle: NSObject, NSApplicationDelegate {
    weak var studio: Studio?
    let background = BackgroundMode()

    func applicationWillFinishLaunching(_ notification: Notification) {
        let saved = UserDefaults.standard.string(forKey: AppAppearance.preferenceKey)
        let appearance = saved.flatMap(AppAppearance.init(rawValue:)) ?? .system
        NSApplication.shared.appearance = appearance.nativeAppearance
        DaemonRuntime.shared.start()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
        NSWindow.allowsAutomaticWindowTabbing = false
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        background.refresh()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !background.changing else { return .terminateCancel }
        background.refresh()
        let review = QuitReview(studio: studio)
        var optIn = false
        if !background.enabled, let warning = review.interruption {
            let alert = NSAlert()
            alert.messageText = "Keep Conductor running in the background?"
            alert.informativeText = warning + "\n\n" + (background.explanation ??
                "Allow Conductor to keep working after you quit. A menu bar item will start at login. You can turn it off in Global Settings.")
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: background.status == .requiresApproval ? "Open Login Items…" : "Run in Background")
                .isEnabled = background.status != .notFound
            alert.addButton(withTitle: "Stop and Quit").hasDestructiveAction = true
            switch alert.runModal() {
            case .alertSecondButtonReturn:
                if background.status == .requiresApproval {
                    SMAppService.openSystemSettingsLoginItems()
                    return .terminateCancel
                }
                optIn = true
            case .alertThirdButtonReturn: break
            default: return .terminateCancel
            }
        }
        // Only the view owns this work. A successful handoff won't save it.
        if let warning = review.unsaved {
            let alert = NSAlert()
            alert.messageText = "Discard unsaved changes and quit?"
            alert.informativeText = warning
            alert.addButton(withTitle: "Keep Editing")
            alert.addButton(withTitle: "Discard and Quit").hasDestructiveAction = true
            guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        }
        guard background.enabled || optIn else { return .terminateNow }
        Task {
            guard await background.prepare(allowRegistration: optIn) else {
                sender.reply(toApplicationShouldTerminate: false)
                let alert = NSAlert()
                alert.messageText = "Conductor is staying open"
                alert.informativeText = background.explanation ??
                    "Background activity isn’t available. Check Global Settings before quitting."
                alert.addButton(withTitle: "OK")
                if background.status == .requiresApproval { alert.addButton(withTitle: "Open Login Items…") }
                if alert.runModal() == .alertSecondButtonReturn { SMAppService.openSystemSettingsLoginItems() }
                return
            }
            await studio?.detach()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Release only this process's leases. The services stop when the last
        // client leaves, including when macOS later revokes the menu agent.
        DaemonRuntime.shared.stop()
    }
}

struct QuitReview {
    var active = 0
    var hosting = false
    var mobile = false
    var uncertain = false
    var drafts = 0
    var sending = false
    var settings = false

    var interruption: String? {
        var reasons = [String]()
        if let turns = quitWarning(active: active, drafts: 0, settings: false) { reasons.append(turns) }
        if hosting { reasons.append("Quitting stops multiplayer hosting and disconnects guests.") }
        if mobile { reasons.append("Quitting stops mobile control.") }
        if uncertain { reasons.append("Conductor couldn’t check all projects. Quitting may interrupt work.") }
        return reasons.isEmpty ? nil : reasons.joined(separator: "\n")
    }

    var unsaved: String? {
        let warning = quitWarning(active: 0, drafts: drafts, settings: settings)
        guard sending else { return warning }
        return [warning, "Messages still being sent may be lost."].compactMap { $0 }.joined(separator: "\n\n")
    }
}

extension QuitReview {
    @MainActor init(studio: Studio?) {
        guard let studio else { return }
        uncertain = studio.restoring || studio.restoreIncomplete || studio.opening != nil
        for project in studio.projects.values {
            // activeCount includes reserved subagent slots, including side chat replies.
            active += project.snapshot.activeCount
            hosting = hosting || project.snapshot.multiplayer.mode == .hosting
            mobile = mobile || project.mobile.running || project.mobile.starting
            uncertain = uncertain || project.reconnecting || project.mobile.statusUnavailable || project.hasPendingSends
            drafts += project.unsentDraftCount
            sending = sending || project.hasPendingSends
            settings = settings || project.settingsDraft?.isProtected == true
        }
    }
}

func quitWarning(active: Int, drafts: Int, settings: Bool) -> String? {
    var reasons = [String]()
    if active > 0 { reasons.append("Quitting interrupts \(active) active turn\(active == 1 ? "" : "s").") }
    if drafts > 0 { reasons.append("\(drafts) unsent draft\(drafts == 1 ? "" : "s") will be lost.") }
    if settings { reasons.append("Unsaved project settings, including any role prompt edits, will be lost.") }
    return reasons.isEmpty ? nil : reasons.joined(separator: "\n\n")
}

struct StudioWindowLifecycle: View {
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        StudioCloseHandler()
            .onAppear {
                if CommandLine.arguments.contains(BackgroundAgent.settingsArgument) { openSettings() }
            }
            .onReceive(DistributedNotificationCenter.default().publisher(
                for: BackgroundAgent.showSettings, object: String(ProcessInfo.processInfo.processIdentifier) as NSString
            )) { _ in openSettings() }
    }
}

/// Route the red close button and Cmd-W on the single project window through
/// the same checks as Cmd-Q, before SwiftUI discards any editor state.
struct StudioCloseHandler: NSViewRepresentable {
    final class WindowDelegate: NSObject, NSWindowDelegate {
        weak var original: NSWindowDelegate?

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            NSApp.terminate(sender)
            return false
        }

        // Preserve SwiftUI's delegate for resizing, full screen, restoration, etc.
        override func responds(to selector: Selector!) -> Bool {
            super.responds(to: selector) || original?.responds(to: selector) == true
        }

        override func forwardingTarget(for selector: Selector!) -> Any? { original }
    }

    final class Attachment: NSView {
        let proxy = WindowDelegate()

        override func viewWillMove(toWindow next: NSWindow?) {
            if let window, window.delegate === proxy { window.delegate = proxy.original }
            super.viewWillMove(toWindow: next)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, window.delegate !== proxy else { return }
            proxy.original = window.delegate
            window.delegate = proxy
        }
    }

    func makeNSView(context: Context) -> Attachment { Attachment() }
    func updateNSView(_ view: Attachment, context: Context) {}
}

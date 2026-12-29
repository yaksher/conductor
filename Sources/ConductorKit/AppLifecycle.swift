import AppKit
import ConductorCore
import ServiceManagement
import SwiftUI

@MainActor
final class AppLifecycle: NSObject, NSApplicationDelegate {
    weak var studio: Studio?
    let background = BackgroundMode()
    private var reviewingQuit = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.regular)
        let saved = UserDefaults.standard.string(forKey: AppAppearance.preferenceKey)
        let appearance = saved.flatMap(AppAppearance.init(rawValue:)) ?? .system
        NSApplication.shared.appearance = appearance.nativeAppearance
        DaemonRuntime.shared.start()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.activate(ignoringOtherApps: true)
        NSWindow.allowsAutomaticWindowTabbing = false
        Task { await background.checkConnection() }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        Task { await background.checkConnection() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !reviewingQuit else { return .terminateCancel }
        guard !background.changing else {
            let alert = NSAlert()
            alert.messageText = "Background settings are changing"
            alert.informativeText = "Try quitting again when the change finishes."
            alert.runModal()
            return .terminateCancel
        }
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 310, height: 64),
                            styleMask: [.titled], backing: .buffered, defer: false)
        panel.title = "Quitting Conductor…"
        let label = NSTextField(labelWithString: "Checking projects and background activity…")
        label.sizeToFit()
        label.setFrameOrigin(NSPoint(x: 14, y: 23))
        panel.contentView?.addSubview(label)
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        panel.displayIfNeeded()
        reviewingQuit = true
        Task {
            let quit = await approveTermination()
            panel.orderOut(nil)
            if quit { studio?.detach() }
            reviewingQuit = false
            sender.reply(toApplicationShouldTerminate: quit)
        }
        return .terminateLater
    }

    private func approveTermination() async -> Bool {
        background.refresh()
        // The listener can outlive every project. Verify it even on the welcome screen.
        if !background.enabled, let studio {
            let checked = await beforeDeadline(.seconds(2)) {
                await studio.mobile.refresh()
                return true
            }
            if checked == nil { studio.mobile.markStatusUnavailable() }
        }
        let review = background.enabled ? QuitReview(studio: studio) : await QuitReview.checked(studio: studio)
        background.refresh()
        var optIn = false
        if !background.enabled, let warning = review.interruption {
            let alert = NSAlert()
            alert.messageText = "Keep Conductor running in the background?"
            alert.informativeText = warning + "\n\n" +
                "Shared work and hosting may continue if another Conductor app or menu bar item is running.\n\n" +
                (background.explanation ??
                "Allow Conductor to keep working after you quit. A menu bar item will start at login. You can turn it off in Global Settings.")
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: background.status == .requiresApproval ? "Open Login Items…" : "Run in Background")
                .isEnabled = background.canRegister || background.status == .requiresApproval
            alert.addButton(withTitle: "Quit Anyway").hasDestructiveAction = true
            switch alert.runModal() {
            case .alertSecondButtonReturn:
                if background.status == .requiresApproval {
                    SMAppService.openSystemSettingsLoginItems()
                    return false
                }
                optIn = true
            case .alertThirdButtonReturn: break
            default: return false
            }
        }
        // Only the view owns this work. A successful handoff won't save it.
        if let warning = review.unsaved {
            let alert = NSAlert()
            alert.messageText = "Discard unsaved changes and quit?"
            alert.informativeText = warning
            alert.addButton(withTitle: "Keep Editing")
            alert.addButton(withTitle: "Discard and Quit").hasDestructiveAction = true
            guard alert.runModal() == .alertSecondButtonReturn else { return false }
        }
        guard background.enabled || optIn else { return true }
        let handoff = await background.handoff(allowRegistration: optIn) {
            await self.studio?.prepareToDetach() != false
        }
        return handoff == .ready || confirmInterruptedHandoff(handoff)
    }

    private func confirmInterruptedHandoff(_ handoff: BackgroundHandoff) -> Bool {
        let alert = NSAlert()
        if handoff.canQuitAnyway {
            alert.messageText = "Quit without waiting for Conductor?"
            alert.informativeText = handoff == .mobileBusy
                ? "Conductor is still updating mobile access. Quit now and the change might not finish."
                : "The menu bar item hasn’t connected to both services. Quitting may interrupt work, multiplayer hosting or mobile control. Background activity will remain enabled."
            alert.addButton(withTitle: "Keep Open")
            alert.addButton(withTitle: "Quit Anyway").hasDestructiveAction = true
            return alert.runModal() == .alertSecondButtonReturn
        }
        alert.messageText = "Conductor is staying open"
        alert.informativeText = background.explanation ??
            "Background activity isn’t available. Check Global Settings before quitting."
        alert.addButton(withTitle: "OK")
        if background.status == .requiresApproval { alert.addButton(withTitle: "Open Login Items…") }
        if alert.runModal() == .alertSecondButtonReturn { SMAppService.openSystemSettingsLoginItems() }
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Release only this process's leases. The services stop when the last
        // client leaves, including when macOS later revokes the menu agent.
        DaemonRuntime.shared.stop()
    }
}

struct QuitReview {
    var active = 0
    var pairedActivity = false
    var hosting = false
    var mobile = false
    var pending = false
    var uncertain = false
    var drafts = 0
    var sending = false
    var settings = false

    var interruption: String? {
        var reasons = [String]()
        if let turns = quitWarning(active: active, drafts: 0, settings: false) { reasons.append(turns) }
        if pairedActivity { reasons.append("Quitting may interrupt shared projects, multiplayer hosting or mobile control.") }
        if hosting { reasons.append("Quitting may stop multiplayer hosting and disconnect guests.") }
        if mobile { reasons.append("Quitting may stop mobile control.") }
        if pending { reasons.append("Project changes are still in progress. Quitting may interrupt work.") }
        if uncertain { reasons.append("Conductor couldn’t verify all background activity. Quitting may interrupt work.") }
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
        mobile = studio.mobile.running || studio.mobile.starting || studio.mobile.busy
        uncertain = uncertain || studio.mobile.statusUnavailable
        for project in studio.projects.values {
            // activeCount includes reserved subagent slots, including side chat replies.
            active += project.snapshot.activeCount
            hosting = hosting || project.snapshot.multiplayer.mode == .hosting
            uncertain = uncertain || project.reconnecting
            pending = pending || project.client.hasPendingActivity || project.hasPendingSends
            drafts += project.unsentDraftCount
            sending = sending || project.hasPendingSends
            settings = settings || project.settingsDraft?.isProtected == true
        }
    }

    /// A completed mutation can precede the matching UI event. Before a
    /// silent shutdown, verify apparently idle projects directly with the host.
    @MainActor static func checked(studio: Studio?, timeout: Duration = .seconds(2),
                                   pairedActivity: @escaping @Sendable () async throws -> Bool = {
                                       try await DaemonRuntime.pairedHostActivity()
                                   }) async -> Self {
        let initial = Self(studio: studio)
        guard initial.interruption == nil else { return initial }
        let clients = studio?.projects.values.map(\.client) ?? []
        let activity = await beforeDeadline(timeout) {
            async let shared = try? pairedActivity()
            var review = await withTaskGroup(of: (Int, Bool)?.self) { group in
                for client in clients {
                    group.addTask {
                        guard let snapshot = try? await client.snapshot() else { return nil }
                        return (snapshot.activeCount, snapshot.multiplayer.mode == .hosting)
                    }
                }
                var result = Self()
                for await value in group {
                    guard let (turns, hosted) = value else { result.uncertain = true; continue }
                    result.active += turns
                    result.hosting = result.hosting || hosted
                }
                return result
            }
            if let active = await shared { review.pairedActivity = active }
            else { review.uncertain = true }
            return review
        }
        var review = Self(studio: studio)
        review.pairedActivity = activity?.pairedActivity == true
        review.active = max(review.active, activity?.active ?? 0)
        review.hosting = review.hosting || activity?.hosting == true
        review.uncertain = review.uncertain || activity?.uncertain != false
        return review
    }
}

func quitWarning(active: Int, drafts: Int, settings: Bool) -> String? {
    var reasons = [String]()
    if active > 0 { reasons.append("Quitting may interrupt \(active) active turn\(active == 1 ? "" : "s").") }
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

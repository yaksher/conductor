import AppKit
import ConductorCore
import SwiftUI
import Observation

@MainActor
public struct ConductorApplication: App {
    @NSApplicationDelegateAdaptor(AppLifecycle.self) private var lifecycle
    @State private var studio = Studio()
    public init() {}

    public var body: some Scene {
        Window("Conductor", id: "project") {
            StudioView(studio: studio)
                .frame(minWidth: 800, minHeight: 580)
                .task {
                    lifecycle.studio = studio
                    studio.restore()
                }
                .onOpenURL { url in if url.isFileURL { studio.open(url) } }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1240, height: 820)
        .commands { StudioCommands(studio: studio) }

        Settings {
            GlobalSettingsView()
        }
    }
}

@MainActor
private final class AppLifecycle: NSObject, NSApplicationDelegate {
    weak var studio: Studio?

    func applicationWillFinishLaunching(_ notification: Notification) {
        let saved = UserDefaults.standard.string(forKey: AppAppearance.preferenceKey)
        let appearance = saved.flatMap(AppAppearance.init(rawValue:)) ?? .system
        NSApplication.shared.appearance = appearance.nativeAppearance
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
        NSWindow.allowsAutomaticWindowTabbing = false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let studio, !studio.projects.isEmpty else { return .terminateNow }
        let projects = studio.projects.values
        if let summary = quitWarning(active: projects.reduce(0) { $0 + $1.snapshot.activeCount },
                                     drafts: projects.reduce(0) { $0 + $1.unsentDraftCount },
                                     settings: projects.contains { $0.settingsDraft?.isProtected == true }) {
            let warning = NSAlert()
            warning.messageText = "Quit with work in progress?"
            warning.informativeText = summary
            warning.addButton(withTitle: "Keep Running")
            warning.addButton(withTitle: "Quit")
            guard warning.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        }
        for project in projects { project.mobile.stop() }
        Task {
            for project in studio.projects.values { await project.engine.shutdown() }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

func quitWarning(active: Int, drafts: Int, settings: Bool) -> String? {
    var reasons = [String]()
    if active > 0 {
        reasons.append("Quitting interrupts \(active) active turn\(active == 1 ? "" : "s"). Close the window to keep working in the background.")
    }
    if drafts > 0 {
        reasons.append("\(drafts) unsent draft\(drafts == 1 ? "" : "s") will be lost.")
    }
    if settings { reasons.append("Unsaved project settings, including any role prompt edits, will be lost.") }
    return reasons.isEmpty ? nil : reasons.joined(separator: "\n\n")
}

@MainActor @Observable
final class Studio {
    var projects: [String: ProjectWindow] = [:]
    var selected: String?
    var recent = UserDefaults.standard.stringArray(forKey: "recentProjects") ?? []
    var opening: URL?
    var setup: ProjectSetup?
    var error: String?
    var sidebarVisible = true
    var sidebarFitsWithChat = true
    var showingSidebar: Bool { sidebarVisible && (sidebarFitsWithChat || current?.activeSideChat == nil) }

    func toggleSidebar() {
        sidebarVisible = !showingSidebar
        if sidebarVisible && !sidebarFitsWithChat { current?.sideChats.visible = false }
    }

    var current: ProjectWindow? { selected.flatMap { projects[$0] } }
    private var restored = false

    func restore() {
        guard !restored else { return }
        restored = true
        let args = CommandLine.arguments
        if let index = args.firstIndex(of: "--project"), args.indices.contains(index + 1) {
            open(URL(fileURLWithPath: args[index + 1]))
        } else if let path = recent.first, FileManager.default.fileExists(atPath: path) {
            open(URL(fileURLWithPath: path))
        }
    }

    func choose() {
        guard current?.sheet == nil, setup == nil, opening == nil else { return }
        let panel = NSOpenPanel()
        panel.title = "Open a project folder"
        panel.message = "Choose an existing folder. Conductor will ask before setting up Git if needed."
        panel.prompt = "Open Project"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        open(url)
    }

    func create() {
        guard current?.sheet == nil, setup == nil, opening == nil else { return }
        let panel = NSSavePanel()
        panel.title = "Create a local Git project"
        panel.prompt = "Create"
        panel.message = "Conductor creates a new folder, a Git repository, and an empty first commit."
        panel.nameFieldStringValue = "Untitled"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        open(url, create: true)
    }

    func open(_ url: URL, create: Bool = false) {
        guard opening == nil, setup == nil, current?.sheet == nil else { return }
        opening = url
        Task {
            defer { opening = nil }
            do {
                let location = try await Task.detached {
                    if create { return try ProjectLocation.create(at: url) }
                    return ProjectLocation(root: url)
                }.value
                if projects[location.id] == nil {
                    if !create, let plan = try await Task.detached(operation: { try location.requiredSetup() }).value {
                        if current?.sheet == nil { setup = plan }
                        return
                    }
                    let engine = try await ProjectEngine.open(location, initialPrompts: PromptDefaults.saved ?? .defaults,
                                                             initialMaxWorkers: SlotPreference.workers.value,
                                                             initialMaxSubagents: SlotPreference.subagents.value)
                    let project = ProjectWindow(engine: engine, initial: await engine.snapshot())
                    projects[location.id] = project
                    project.start()
                }
                // A modal editor may have opened while the project loaded.
                if current?.sheet == nil { selected = location.id }
                recent = [location.id] + recent.filter { $0 != location.id }.prefix(11)
                UserDefaults.standard.set(recent, forKey: "recentProjects")
            } catch {
                self.error = "Couldn’t open \(url.lastPathComponent).\n\(error.localizedDescription)"
            }
        }
    }

    func forget(_ path: String) {
        recent.removeAll { $0 == path }
        UserDefaults.standard.set(recent, forKey: "recentProjects")
    }
}

enum Destination: Hashable {
    case conversation(String), overview, tickets, board
}

enum Sheet: Identifiable {
    case dispatch(AgentRole, parent: String, workspace: String?, ticket: String?)
    case ticket(Ticket)
    case settings(SettingsPage)
    case mobile
    case search
    case schedule(ProjectSchedule?)
    case preview(URL, root: URL)
    case diff(workspace: String?)
    case message(to: String?)
    case multiplayer
    case freshSession(Agent)
    case remove(Workspace)
    var id: String {
        switch self {
        case .dispatch: "dispatch"
        case .ticket(let value): "ticket-\(value.id)"
        case .settings: "settings"
        case .mobile: "mobile"
        case .search: "search"
        case .schedule: "schedule"
        case .preview(let file, _): file.path
        case .diff: "changes"
        case .message: "message"
        case .multiplayer: "multiplayer"
        case .freshSession(let agent): "session-\(agent.id)"
        case .remove: "remove"
        }
    }
}

enum SettingsPage: String, CaseIterable {
    case project = "Project"
    case prompts = "Prompts"
    case context = "Context"
    case permissions = "Permissions"
    case schedules = "Schedules"
    case account = "Account"
}

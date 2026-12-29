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
                .background(StudioWindowLifecycle())
                .task {
                    lifecycle.studio = studio
                    studio.restore()
                    await studio.mobile.refresh()
                }
                .onOpenURL { url in if url.isFileURL { studio.open(url) } }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1240, height: 820)
        .commands { StudioCommands(studio: studio) }

        Settings {
            GlobalSettingsView(background: lifecycle.background)
        }
    }
}

@MainActor @Observable
final class Studio {
    let mobile: MacMobileControl
    var showingMobile = false
    var projects: [String: ProjectWindow] = [:]
    var selected: String? {
        didSet {
            guard oldValue != selected else { return }
            if let oldValue { projects[oldValue]?.setCurrent(false) }
            current?.setCurrent(true)
        }
    }
    var recent: [String]
    // The host can have more open projects than fit in the persisted recents.
    private var hiddenProjects: Set<String>
    var projectPaths: [String] {
        recent + projects.keys.filter { !recent.contains($0) && !hiddenProjects.contains($0) }.sorted()
    }
    var opening: URL?
    private(set) var restoring = false
    private(set) var restoreIncomplete = false
    var setup: ProjectSetup?
    var error: String?
    var sidebarVisible = true
    var sidebarFitsWithChat = true
    var showingSidebar: Bool { sidebarVisible && (sidebarFitsWithChat || (current?.activeSideChat == nil && current?.splitChannelID == nil)) }

    func toggleSidebar() {
        sidebarVisible = !showingSidebar
        if sidebarVisible && !sidebarFitsWithChat {
            current?.sideChats.visible = false
            current?.splitChannelID = nil
        }
    }

    var current: ProjectWindow? { selected.flatMap { projects[$0] } }
    private var restored = false
    private let preferences: UserDefaults
    private let openProjects: () async throws -> [String]
    private let makeWindow: @MainActor (ProjectLocation) async throws -> ProjectWindow
    @ObservationIgnored private var pendingOpen: (url: URL, create: Bool)?
    @ObservationIgnored private var openTask: Task<Void, Never>?

    init(mobileClient: MobileClient? = nil,
         preferences: UserDefaults = .standard,
         openProjects: @escaping () async throws -> [String] = { try await DaemonRuntime.openProjects() },
         makeWindow: @escaping @MainActor (ProjectLocation) async throws -> ProjectWindow = { location in
             let client = try await ProjectClient.open(location, initialPrompts: PromptDefaults.saved ?? .defaults,
                                                       initialMaxWorkers: SlotPreference.workers.value,
                                                       initialMaxCoordinators: SlotPreference.coordinators.value,
                                                       initialMaxSubagents: SlotPreference.subagents.value)
             return ProjectWindow(client: client)
         }) {
        mobile = MacMobileControl(client: mobileClient ?? MobileClient())
        self.preferences = preferences
        hiddenProjects = Set(preferences.stringArray(forKey: "hiddenProjects") ?? [])
        recent = preferences.stringArray(forKey: "recentProjects") ?? []
        self.openProjects = openProjects
        self.makeWindow = makeWindow
    }

    func restore(arguments: [String] = CommandLine.arguments) {
        guard !restoring, !restored || restoreIncomplete else { return }
        restored = true
        restoring = true
        restoreIncomplete = false
        if let index = arguments.firstIndex(of: "--project"), arguments.indices.contains(index + 1) {
            pendingOpen = (URL(fileURLWithPath: arguments[index + 1]), false)
        }
        Task {
            // Finder can deliver a URL before or during the window's first task.
            await openTask?.value
            do {
                let paths = try await openProjects()
                var failures = [String]()
                for path in paths {
                    let url = URL(fileURLWithPath: path, isDirectory: true)
                    do {
                        let location = await Task.detached { ProjectLocation(root: url) }.value
                        guard location.id == path else {
                            throw ConductorError("The folder now points to a different project.")
                        }
                        try await attach(location)
                    } catch { failures.append("\(url.lastPathComponent) — \(error.localizedDescription)") }
                }
                if !failures.isEmpty {
                    restoreIncomplete = true
                    error = "Couldn’t reconnect to some projects.\n" + failures.joined(separator: "\n")
                }
                if paths.isEmpty, selected == nil, pendingOpen == nil, let path = recent.first,
                   FileManager.default.fileExists(atPath: path) {
                    pendingOpen = (URL(fileURLWithPath: path), false)
                }
            } catch {
                restoreIncomplete = true
                self.error = "Couldn’t reconnect to Conductor’s background services.\n\(error.localizedDescription)"
            }
            restoring = false
            if let request = pendingOpen {
                pendingOpen = nil
                open(request.url, create: request.create)
            } else if selected == nil {
                selected = projectPaths.first { projects[$0] != nil }
            }
        }
    }

    private func attach(_ location: ProjectLocation) async throws {
        guard projects[location.id] == nil else { return }
        let project = try await makeWindow(location)
        await project.start()
        projects[location.id] = project
    }

    // Hold both GUI leases until outstanding mobile actions have completed.
    // A failed handoff leaves all subscriptions and controls available.
    func prepareToDetach(timeout: Duration = .seconds(3)) async -> Bool {
        mobile.cancelPairing()
        let deadline = ContinuousClock.now + timeout
        while mobile.starting || mobile.busy {
            guard ContinuousClock.now < deadline else { return false }
            do { try await Task.sleep(for: .milliseconds(25)) }
            catch { return false }
        }
        return mobile.readyToDetach
    }

    func detach() {
        mobile.detach()
        for project in projects.values { project.detach() }
    }

    func choose() {
        guard !showingMobile, current?.sheet == nil, setup == nil, opening == nil else { return }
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
        guard !showingMobile, current?.sheet == nil, setup == nil, opening == nil else { return }
        let panel = NSSavePanel()
        panel.title = "Create a local Git project"
        panel.prompt = "Create"
        panel.message = "Conductor creates a new folder, a Git repository, and an empty first commit."
        panel.nameFieldStringValue = "Untitled"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        open(url, create: true)
    }

    func open(_ url: URL, create: Bool = false) {
        guard !showingMobile, opening == nil, setup == nil, current?.sheet == nil else { return }
        if restoring {
            pendingOpen = (url, create)
            return
        }
        opening = url
        openTask = Task {
            defer {
                opening = nil
                openTask = nil
                if selected == nil { selected = projectPaths.first { projects[$0] != nil } }
            }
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
                    try await attach(location)
                }
                // A modal editor may have opened while the project loaded.
                if current?.sheet == nil { selected = location.id }
                if hiddenProjects.remove(location.id) != nil {
                    preferences.set(hiddenProjects.sorted(), forKey: "hiddenProjects")
                }
                recent = [location.id] + recent.filter { $0 != location.id }.prefix(11)
                preferences.set(recent, forKey: "recentProjects")
            } catch {
                self.error = "Couldn’t open \(url.lastPathComponent).\n\(error.localizedDescription)"
            }
        }
    }

    func forget(_ path: String) {
        // Keep live windows attached for ongoing work and unsaved drafts.
        if projects[path] != nil {
            hiddenProjects.insert(path)
            preferences.set(hiddenProjects.sorted(), forKey: "hiddenProjects")
        }
        recent.removeAll { $0 == path }
        preferences.set(recent, forKey: "recentProjects")
    }
}

enum Destination: Hashable {
    case conversation(String), humanChat(String), overview, tickets, board
}

enum Sheet: Identifiable {
    case dispatch(AgentRole, parent: String, workspace: String?, ticket: String?)
    case ticket(Ticket)
    case settings(SettingsPage)
    case search
    case schedule(ProjectSchedule?)
    case preview(URL, root: URL)
    case widget(ProjectWidget, URL?, review: Bool)
    case localCommand(LocalCommand)
    case diff(workspace: String?)
    case message(to: String?)
    case multiplayer
    case deleteMessage(TranscriptItem, queued: Bool)
    case editMessage(TranscriptItem, queued: Bool)
    case freshSession(Agent)
    case remove(Workspace)
    var id: String {
        switch self {
        case .dispatch: "dispatch"
        case .ticket(let value): "ticket-\(value.id)"
        case .settings: "settings"
        case .search: "search"
        case .schedule: "schedule"
        case .preview(let file, _): file.path
        case .widget(let item, _, _): "widget-" + item.id
        case .localCommand(let command): command.id.uuidString
        case .diff: "changes"
        case .message: "message"
        case .multiplayer: "multiplayer"
        case .deleteMessage(let row, _): "delete-\(row.id)"
        case .editMessage(let row, _): "edit-\(row.id)"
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

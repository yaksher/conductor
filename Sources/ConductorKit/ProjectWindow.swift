import AppKit
import ConductorCore
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// Text-editor state is deliberately separate from the streaming transcript and
/// the project snapshot. Typing should not invalidate the agent or ticket lists.
@MainActor @Observable
final class Draft {
    var text = "" {
        didSet {
            let hasContent = text.unicodeScalars.contains { !$0.properties.isWhitespace }
            if hasContent != hasText { hasText = hasContent }
        }
    }
    private var hasText = false
    var files = [URL]()
    var focusRequest = 0
    var canSend: Bool { hasText || !files.isEmpty }
    func focus() { focusRequest &+= 1 }
    func insert(_ suggestion: String) { text = suggestion; focus() }
    func attach() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.prompt = "Attach"
        if panel.runModal() == .OK {
            addAttachments(panel.urls)
        }
        focus()
    }
}

@MainActor @Observable
final class Conversation {
    private(set) var rows: [TranscriptItem] = []
    private(set) var isEmpty = true
    var hasEarlier = false
    var isLoading = false
    var revision = 0
    var historyTarget: String?
    @ObservationIgnored private var index: [String: Int] = [:]
    private var request = UUID()

    func reset(to target: String? = nil) {
        request = UUID()
        rows.removeAll()
        isEmpty = true
        index.removeAll()
        historyTarget = target
        hasEarlier = false
        isLoading = false
    }

    func load(_ id: String, engine: ProjectEngine, endingAt sequence: Int64? = nil, more: Bool = false) async throws {
        guard !isLoading else { return }
        let token = request
        isLoading = true
        defer { if request == token { isLoading = false } }
        let before = more ? (rows.first?.sequence ?? .max) : sequence.map { $0 + 1 } ?? .max
        let page = try await engine.history(id, before: before, limit: 61)
        guard request == token else { return }
        hasEarlier = page.count > 60
        let newRows = page.suffix(60).filter { index[$0.id] == nil }
        rows.insert(contentsOf: newRows, at: 0)
        isEmpty = rows.isEmpty
        index = Dictionary(uniqueKeysWithValues: rows.enumerated().map { ($1.id, $0) })
        if !more { revision &+= 1 }
    }

    func receive(_ items: [TranscriptItem], for id: String) {
        guard historyTarget == nil else { return }
        var changed = false
        for item in items where item.agentID == id {
            if let position = index[item.id] {
                rows[position] = item
            } else {
                index[item.id] = rows.count
                rows.append(item)
                if isEmpty { isEmpty = false }
            }
            changed = true
        }
        if changed { revision &+= 1 }
    }
}

@MainActor @Observable
final class ProjectWindow {
    let engine: ProjectEngine
    let location: ProjectLocation
    let artifacts: ProjectArtifacts
    let conversation = Conversation()
    let mobile: ProjectMobileControl
    private(set) var snapshot: ProjectSnapshot
    private(set) var branch = ""
    private(set) var page: Destination = .conversation(Agent.mainID)
    var lastConversation = Agent.mainID
    // A modal editor belongs to the project so menu shortcuts or a window
    // rebuild cannot silently replace the user's working copy.
    private var presentedSheet: Sheet?
    private(set) var settingsDraft: SettingsDraft?
    var sheet: Sheet? {
        get { presentedSheet }
        set {
            if case .multiplayer = presentedSheet, snapshot.multiplayer.mode == .joining { return }
            if let settingsDraft, newValue != nil || settingsDraft.isProtected { return }
            if case .settings = newValue { settingsDraft = SettingsDraft(state.settings) }
            else { settingsDraft = nil }
            presentedSheet = newValue
        }
    }

    func finishSettings(_ draft: SettingsDraft) {
        guard draft === settingsDraft else { return }
        settingsDraft = nil
        presentedSheet = nil
    }
    let sideChats = SideChatSessions()
    var inspectorVisible = false {
        didSet { if inspectorVisible { sideChats.visible = false } }
    }
    var board = [BoardPost]()
    var boardHasEarlier = false
    var boardQuery = ""
    var error: String?
    var ticketFilter: TicketStatus?
    var collapsedTrees = Set<String>()
    var draft = Draft()
    var announcement: String?
    @ObservationIgnored private var drafts: [String: Draft] = [:]
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var boardToken = UUID()
    @ObservationIgnored private var initialized = false
    @ObservationIgnored private var creating = false

    init(engine: ProjectEngine, initial: ProjectSnapshot) {
        self.engine = engine
        self.mobile = ProjectMobileControl(engine: engine)
        self.location = engine.location
        self.artifacts = ProjectArtifacts(location: engine.location)
        self.snapshot = initial
        if initial.multiplayer.isRemote { page = .overview }
        drafts[Agent.mainID] = draft
    }

    deinit { eventTask?.cancel(); toastTask?.cancel() }

    var state: ProjectState { snapshot.state }
    var tickets: [Ticket] { snapshot.tickets }
    var agent: Agent { state.agents[lastConversation] ?? state.conductor }
    var workspace: Workspace? { state.workspace(for: agent) }
    var directory: URL { workspace?.git.path ?? location.root }
    var selectedID: String? { if case .conversation(let id) = page { return id }; return nil }
    var model: ModelOption? {
        if let selected = snapshot.models.first(where: { $0.id == agent.model.model }) { return selected }
        return ModelOption.automatic(in: snapshot.models)
    }
    var modelEffort: String? {
        guard let model else { return nil }
        let selection = agent.model
        if selection.model == nil || selection.model == model.id,
           let effort = selection.effort, model.supports(effort) {
            return effort
        }
        return model.validDefaultEffort
    }
    var pending: [PendingApproval] { snapshot.approvals.filter { $0.agentID == selectedID } }
    var remoteMode: Bool { snapshot.multiplayer.isRemote || snapshot.multiplayer.mode == .joining }
    var canUseAgentControls: Bool { !remoteMode || snapshot.multiplayer.mode == .joined }
    var visibleAgents: [Agent] {
        if snapshot.multiplayer.mode == .joining && !snapshot.multiplayer.isRemote { return [] }
        return state.orderedAgents.filter(state.isCurrentMember)
    }
    var children: [Agent] { visibleAgents.filter { $0.parentID == agent.id } }
    var myTickets: [Ticket] { tickets.filter { $0.assignee == lastConversation } }
    var connected: Bool { snapshot.connection == .ready }
    var unsentDraftCount: Int {
        drafts.values.lazy.filter(\.canSend).count + sideChats.drafts.values.lazy.filter(\.canSend).count
    }

    func start() {
        guard !initialized else { return }
        initialized = true
        do { try artifacts.restore() }
        catch { self.error = error.localizedDescription }
        loadEarlierArtifacts()
        eventTask = Task { [weak self, engine] in
            for await event in engine.events {
                guard let self, !Task.isCancelled else { return }
                switch event {
                case .snapshot(let snapshot):
                    self.sideChats.reconcile(self.snapshot.sideChats, with: snapshot.sideChats)
                    let wasMarkedRemote = self.snapshot.multiplayer.isRemote
                    self.snapshot = snapshot
                    if let id = self.selectedID, !self.canOpenConversation(id) { self.select(.overview) }
                    if wasMarkedRemote != snapshot.multiplayer.isRemote, self.page == .board {
                        self.board = []
                        self.loadBoard()
                    }
                case .items(let items):
                    self.artifacts.receive(items, state: self.state)
                    if let id = self.selectedID { self.conversation.receive(items, for: id) }
                    if self.selectedID != Agent.mainID,
                       let report = items.last(where: { $0.kind == .report }),
                       let sender = report.linkedAgent.flatMap({ self.state.agents[$0] }) {
                        self.toast("\(sender.name) sent a message to the main chat")
                    }
                case .post(let post):
                    if self.page == .board {
                        if self.boardQuery.isEmpty {
                            if self.board.last?.id != post.id { self.board.append(post) }
                        } else { self.loadBoard() }
                    }
                case .issue(let text): self.error = text
                }
            }
        }
        select(remoteMode ? .overview : .conversation(Agent.mainID))
        refreshBranch()
        Task { [engine] in await engine.connect() }
    }

    func refreshBranch() {
        Task {
            let name = await Task.detached(priority: .utility) { [location] in try? location.branch() }.value
            branch = name ?? ""
        }
    }

    func select(_ destination: Destination, target: TranscriptItem? = nil) {
        select(destination, messageID: target?.id, endingAt: target?.sequence)
    }

    func select(_ destination: Destination, messageID: String?, endingAt sequence: Int64?) {
        if case .conversation(let id) = destination, !canOpenConversation(id) { return }
        page = destination
        switch destination {
        case .conversation(let id):
            lastConversation = id
            let input = drafts[id] ?? Draft()
            drafts[id] = input
            draft = input
            if let tree = state.agents[id]?.workspaceID { collapsedTrees.remove(tree) }
            conversation.reset(to: messageID)
            run { [engine, conversation] in
                guard self.selectedID == id else { return }
                try await conversation.load(id, engine: engine, endingAt: sequence)
                await engine.markRead(id)
            }
            input.focus()
        case .board: loadBoard()
        case .overview, .tickets:
            if !remoteMode { run { try await self.engine.refreshTickets() } }
        }
    }

    func canOpenConversation(_ id: String) -> Bool {
        if id == Agent.mainID { return !remoteMode }
        if snapshot.multiplayer.mode == .joining && !snapshot.multiplayer.isRemote { return false }
        return state.agents[id].map(state.isCurrentMember) ?? !remoteMode
    }

    func show(_ id: String) { select(.conversation(id)) }
    func earlier() {
        run { try await self.conversation.load(self.lastConversation, engine: self.engine, more: true) }
    }
    func loadBoard(more: Bool = false) {
        let token = UUID()
        boardToken = token
        let before = more ? board.first?.sequence ?? .max : .max
        let query = boardQuery
        run {
            guard token == self.boardToken else { return }
            let posts = try await self.engine.posts(before: before, limit: 101, query: query)
            guard token == self.boardToken else { return }
            self.boardHasEarlier = posts.count > 100
            let retained = more ? self.board : self.board.filter { query.isEmpty && $0.sequence > (posts.last?.sequence ?? .max) }
            self.board = Array(posts.suffix(100)) + retained
        }
    }

    func run(_ job: @escaping @MainActor () async throws -> Void) {
        Task {
            do { try await job() }
            catch is CancellationError { }
            catch { self.error = error.localizedDescription }
        }
    }

    func submit(steer: Bool = true) {
        let id = lastConversation
        let input = draft
        guard input.canSend else { return }
        let text = input.text, files = input.files
        if conversation.historyTarget != nil { show(id) }
        input.text = ""
        input.files = []
        input.focus()
        run {
            do { try await self.engine.submit(text, to: id, files: files, steer: steer) }
            catch {
                input.text = text + input.text
                input.addAttachments(files)
                throw error
            }
        }
    }

    func signIn() {
        run {
            let url = try await self.engine.beginLogin()
            if !NSWorkspace.shared.open(url) {
                try await self.engine.cancelLogin()
                throw ConductorError("Unable to open the ChatGPT sign-in page.")
            }
        }
    }

    func toast(_ text: String) {
        announcement = text
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)); self?.announcement = nil } catch {}
        }
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        toast("Copied")
    }

    func follow(_ path: String, in root: URL) {
        let file = URL(fileURLWithPath: path, relativeTo: root).standardizedFileURL
        guard file.resolvingSymlinksInPath().path.hasPrefix(root.resolvingSymlinksInPath().path + "/"),
              FileManager.default.fileExists(atPath: file.path) else {
            error = "This link is missing or points outside the current checkout."
            return
        }
        if ["html", "htm"].contains(file.pathExtension.lowercased()) {
            sheet = .preview(file, root: root)
        } else { NSWorkspace.shared.activateFileViewerSelecting([file]) }
    }

    func chooseDemo() {
        let panel = NSOpenPanel()
        panel.title = "Preview HTML in this checkout"
        panel.directoryURL = directory
        panel.allowedContentTypes = [.html]
        panel.prompt = "Preview"
        if panel.runModal() == .OK, let file = panel.url { follow(file.path, in: directory) }
    }

    func addWorker(workspace: String? = nil, ticket: String? = nil) {
        guard !remoteMode else { return }
        sheet = .dispatch(.worker, parent: agent.role.isCoordinator ? agent.id : Agent.mainID,
                          workspace: workspace, ticket: ticket)
    }

    func modelChanged(_ selection: ModelSelection) {
        let id = lastConversation
        run { try await self.engine.selectModel(selection, for: id) }
    }

    func permissions(_ permission: PermissionSettings) {
        let initial = state.settings
        var settings = initial
        settings.permissions = permission
        run { try await self.engine.configure(settings, replacing: initial) }
    }

    func control(_ id: String, _ action: AgentControl) { run { try await self.engine.control(id, action) } }

    func togglePause() {
        let value = !state.paused
        run { await self.engine.setProjectPaused(value) }
    }
}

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
    var reply: ReplyReference?
    var focusRequest = 0
    var canSend: Bool { hasText || !files.isEmpty }
    func setReply(_ reference: ReplyReference?) { reply = reference; focus() }
    func focus() { focusRequest &+= 1 }
    func insert(_ suggestion: String) { text = suggestion; focus() }
    func attach() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.prompt = "Attach"
        if panel.runModal() == .OK {
            for url in panel.urls where !files.contains(url) { files.append(url) }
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
    private(set) var request = UUID()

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
    let conversation = Conversation()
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
    var inspectorVisible = false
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
        self.location = engine.location
        self.snapshot = initial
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
        if let selected = agent.model.model { return snapshot.models.first { $0.id == selected } }
        return snapshot.models.first(where: \.isDefault) ??
            snapshot.models.first { $0.id == agent.actualModel }
    }
    var pending: [PendingApproval] { snapshot.approvals.filter { $0.agentID == selectedID } }
    var children: [Agent] { state.orderedAgents.filter { $0.parentID == agent.id } }
    var myTickets: [Ticket] { tickets.filter { $0.assignee == lastConversation } }
    var connected: Bool { snapshot.connection == .ready }
    var unsentDraftCount: Int { drafts.values.lazy.filter { $0.canSend || $0.reply != nil }.count }

    func start() {
        guard !initialized else { return }
        initialized = true
        eventTask = Task { [weak self, engine] in
            for await event in engine.events {
                guard let self, !Task.isCancelled else { return }
                switch event {
                case .snapshot(let snapshot): self.snapshot = snapshot
                case .items(let items):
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
        select(.conversation(Agent.mainID))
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
        page = destination
        switch destination {
        case .conversation(let id):
            lastConversation = id
            let input = drafts[id] ?? Draft()
            drafts[id] = input
            draft = input
            if let tree = state.agents[id]?.workspaceID { collapsedTrees.remove(tree) }
            conversation.reset(to: target?.id)
            let request = conversation.request
            run { [engine, conversation] in
                guard self.selectedID == id, conversation.request == request else { return }
                try await conversation.load(id, engine: engine, endingAt: target?.sequence)
                await engine.markRead(id)
            }
            input.focus()
        case .board: loadBoard()
        case .overview, .tickets: run { try await self.engine.refreshTickets() }
        }
    }

    func show(_ id: String) { select(.conversation(id)) }

    func reply(to row: TranscriptItem) {
        guard selectedID == row.agentID, !agent.retired, row.canReply else { return }
        draft.setReply(ReplyReference(row, in: agent))
    }

    func showOriginal(_ reply: ReplyReference) {
        guard let id = selectedID else { return }
        let request = conversation.request
        run {
            let source = try await self.engine.replySource(reply.itemID, in: id)
            guard self.selectedID == id, self.conversation.request == request else { return }
            self.select(.conversation(id), target: source)
        }
    }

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
        let text = input.text, files = input.files, reply = input.reply
        if conversation.historyTarget != nil { show(id) }
        input.text = ""
        input.files = []
        input.setReply(nil)
        run {
            do { try await self.engine.submit(text, to: id, files: files, steer: steer, replyingTo: reply?.itemID) }
            catch {
                input.text = text + input.text
                input.files.append(contentsOf: files)
                if input.reply == nil { input.reply = reply }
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

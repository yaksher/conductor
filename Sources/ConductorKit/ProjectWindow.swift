import AppKit
import ConductorCore
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// Text-editor state is deliberately separate from the streaming transcript and
/// the project snapshot. Typing should not invalidate the agent or ticket lists.
@MainActor @Observable
final class Draft {
    let mentions = MentionPicker()
    @ObservationIgnored weak var mentionEditor: NSTextView?
    func beginMention() {
        guard let editor = mentionEditor, !editor.hasMarkedText() else { return }
        editor.window?.makeFirstResponder(editor)
        let selection = editor.selectedRange()
        let before = (editor.string as NSString).substring(to: selection.location)
        editor.insertText(before.isEmpty || before.last?.isWhitespace == true ? "@" : " @", replacementRange: selection)
    }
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
    var pendingAttachments = 0
    var isEmpty: Bool { text.isEmpty && files.isEmpty && reply == nil && pendingAttachments == 0 }
    var canSend: Bool { pendingAttachments == 0 && (hasText || !files.isEmpty) }
    func setReply(_ reference: ReplyReference?) { reply = reference; focus() }
    func focus() { focusRequest &+= 1 }
    func insert(_ suggestion: String) { text = suggestion; focus() }
    func attach(in project: ProjectWindow) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.prompt = "Attach"
        if panel.runModal() == .OK {
            receiveAttachments(panel.urls, in: project)
        }
        focus()
    }
}

enum StreamMode: String {
    case forYou, fullStream

    func filters(_ id: String) -> Bool { self == .forYou && id == Agent.mainID }
}

@MainActor @Observable
final class ProjectWindow {
    let client: ProjectClient
    let location: ProjectLocation
    let artifacts: ProjectArtifacts
    let mobile: ProjectMobileControl
    private(set) var conversation: Conversation
    private(set) var streamMode: StreamMode
    private let preferences: UserDefaults
    private let streamKey: String
    private(set) var snapshot: ProjectSnapshot
    private(set) var reconnecting = false
    private var pendingSends = 0
    var hasPendingSends: Bool { pendingSends > 0 }
    private(set) var branch = ""
    private(set) var page: Destination = .conversation(Agent.mainID)
    var splitChannelID: String?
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
    let humanChat: HumanChatSessions
    var inspectorVisible = true {
        didSet { if inspectorVisible { sideChats.visible = false; splitChannelID = nil } }
    }
    var board = [BoardPost]()
    var boardHasEarlier = false
    var boardQuery = ""
    var error: String?
    var ticketStatuses = TaskOutline.defaultStatuses
    var collapsedTrees = Set<String>()
    var draft = Draft()
    var announcement: String?
    @ObservationIgnored private var drafts: [String: Draft] = [:]
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private var historyTask: Task<Void, Never>?
    @ObservationIgnored private var replyLookup: Task<Void, Never>?
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var boardToken = UUID()
    @ObservationIgnored private var initialized = false
    @ObservationIgnored private var isCurrent = true
    @ObservationIgnored private var hasPresented = false

    init(client: ProjectClient, mobileClient: MobileClient? = nil, preferences: UserDefaults = .standard) {
        let initial = client.initialSnapshot
        self.client = client
        self.mobile = ProjectMobileControl(client: mobileClient ?? MobileClient(projectID: client.location.id))
        self.location = client.location
        self.artifacts = ProjectArtifacts(location: client.location)
        self.snapshot = initial
        self.humanChat = HumanChatSessions(client: client, preferences: preferences)
        self.preferences = preferences
        streamKey = "conductorStream." + client.location.id
        let mode = preferences.string(forKey: streamKey).flatMap(StreamMode.init(rawValue:)) ?? .forYou
        streamMode = mode
        conversation = Conversation(forUserOnly: mode == .forYou)
        if initial.multiplayer.isRemote { page = .overview }
        artifacts.setAudience(forUserOnly: mode == .forYou)
        drafts[Agent.mainID] = draft
        humanChat.update(initial)
    }

    deinit {
        eventTask?.cancel()
        historyTask?.cancel()
        replyLookup?.cancel()
        toastTask?.cancel()
        client.detach()
    }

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
    var connected: Bool { !reconnecting && snapshot.connection == .ready }
    var unsentDraftCount: Int {
        drafts.values.lazy.filter { $0.canSend || $0.pendingAttachments > 0 || $0.reply != nil }.count
            + sideChats.drafts.values.lazy.filter(\.canSend).count + humanChat.unsentDraftCount
    }

    // Leave the actual dispatcher state intact for controls such as Stop and Resume.
    var visibleConductor: Agent {
        var conductor = state.conductor
        if streamMode == .forYou {
            conductor.queue.removeAll { !$0.isForUser }
            if conductor.run?.isForUser == false { conductor.run = nil }
        }
        return conductor
    }

    var visibleQueueCount: Int {
        visibleAgents.reduce(0) { $0 + ($1.id == Agent.mainID ? visibleConductor.queue.count : $1.queue.count) }
    }

    func preview(for agent: Agent) -> String? {
        guard let message = agent.run?.message, !streamMode.filters(agent.id) || message.isForUser else { return nil }
        return message.text
    }

    func searchMessages(_ query: String) async throws -> [TranscriptItem] {
        try await client.search(query, forUserOnly: streamMode == .forYou)
    }

    func start() async {
        guard !initialized else { return }
        initialized = true
        isCurrent = false
        eventTask = Task { [weak self, client] in
            for await event in client.events {
                guard let self, !Task.isCancelled else { return }
                switch event {
                case .snapshot(let snapshot): self.update(snapshot)
                case .reconnecting: self.reconnecting = true
                case .resync(let snapshot):
                    self.reconnecting = false
                    self.update(snapshot, resync: true)
                case .items(let items):
                    guard self.hasPresented else { continue }
                    self.artifacts.receive(items, state: self.state)
                    if let main = self.drafts[Agent.mainID], let reply = main.reply,
                       items.contains(where: { $0.agentID == Agent.mainID && $0.id == reply.itemID && !$0.isForUser }) {
                        main.reply = nil
                    }
                    if let id = self.selectedID { self.conversation.receive(items, for: id) }
                    if self.selectedID != Agent.mainID,
                       let report = items.last(where: { $0.kind == .report && $0.isForUser }),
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
        run { try await self.client.connect() }
        await mobile.refresh()
    }

    // Restoring the list of open projects must not mark their unseen messages as read.
    func setCurrent(_ current: Bool) {
        isCurrent = current
        guard current, initialized else { return }
        if !hasPresented {
            hasPresented = true
            do { try artifacts.restore() }
            catch { self.error = error.localizedDescription }
            loadEarlierArtifacts()
            select(remoteMode ? .overview : .conversation(Agent.mainID))
            refreshBranch()
        } else if let id = selectedID, conversation.following, agent.hasUnread {
            rememberLatest(in: conversation)
            run { try await self.client.markRead(id) }
        }
    }

    private func update(_ next: ProjectSnapshot, resync: Bool = false) {
        sideChats.reconcile(snapshot.sideChats, with: next.sideChats)
        let changedScope = snapshot.multiplayer.isRemote != next.multiplayer.isRemote
        if snapshot.humanChat?.scope != next.humanChat?.scope {
            splitChannelID = nil
            if case .humanChat = page { page = .overview }
        }
        snapshot = next
        humanChat.update(next, resync: resync)
        if resync {
            Task { await mobile.refresh() }
            // A gap in the event stream may include edits to already displayed rows.
            // Rebuild from the host, keeping the selected thread, draft and history target.
            artifacts.resetHistory()
            if hasPresented { loadEarlierArtifacts() }
            if let main = drafts[Agent.mainID], let reply = main.reply {
                Task { [client] in
                    let source = try? await client.replySource(reply.itemID, in: Agent.mainID)
                    if main.reply == reply, source == nil { main.reply = nil }
                }
            }
        }
        guard hasPresented else { return }
        if let id = selectedID, !canOpenConversation(id) {
            select(.overview)
        } else if page == .board, changedScope || resync {
            board = []
            loadBoard()
        } else if resync, let id = selectedID {
            select(.conversation(id), jump: conversation.target, position: conversation.position)
        }
    }

    func detach() {
        eventTask?.cancel()
        historyTask?.cancel()
        replyLookup?.cancel()
        client.detach()
        mobile.detach()
    }

    func refreshBranch() {
        Task {
            let name = await Task.detached(priority: .utility) { [location] in try? location.branch() }.value
            branch = name ?? ""
        }
    }

    func setStreamMode(_ mode: StreamMode) {
        guard mode != streamMode else { return }
        streamMode = mode
        preferences.set(mode.rawValue, forKey: streamKey)
        artifacts.setAudience(forUserOnly: mode == .forYou)
        if initialized { loadEarlierArtifacts() }
        if selectedID == Agent.mainID {
            if let target = conversation.target { select(.conversation(Agent.mainID), jump: target) }
            else { select(.conversation(Agent.mainID)) }
        }
    }

    func select(_ destination: Destination, target: TranscriptItem? = nil) {
        var restored: TranscriptPosition?
        if case .conversation(let id) = destination, target == nil,
           let data = preferences.data(forKey: readingKey(id)) ??
                (state.agents[id]?.hasUnread == true ? preferences.data(forKey: readingKey(id) + ".latest") : nil),
           let saved = try? JSONDecoder().decode(TranscriptPosition.self, from: data),
           !streamMode.filters(id) || saved.message.isForUser {
            restored = saved
        }
        select(destination, jump: target.map(ConversationTarget.init), position: restored)
    }

    private func readingKey(_ id: String) -> String {
        "readPosition.\(streamMode.filters(id)).\(id).\(location.id)"
    }

    func rememberLatest(in viewport: Conversation) {
        guard isCurrent, let id = selectedID, viewport === conversation, viewport.loaded,
              viewport.following, !viewport.hasLater else { return }
        let key = readingKey(id) + ".latest"
        guard let row = viewport.rows.last else {
            preferences.removeObject(forKey: key)
            return
        }
        guard !row.streaming, row.sequence > 0 else { return }
        let position = TranscriptPosition(message: ConversationTarget(row), offset: 0)
        if let data = try? JSONEncoder().encode(position) { preferences.set(data, forKey: key) }
    }

    func showLatest(_ id: String) {
        preferences.removeObject(forKey: readingKey(id))
        select(.conversation(id), jump: nil)
    }

    func select(_ destination: Destination, jump target: ConversationTarget?, position: TranscriptPosition? = nil) {
        if case .conversation(let id) = destination, !canOpenConversation(id) { return }
        historyTask?.cancel()
        historyTask = nil
        replyLookup?.cancel()
        replyLookup = nil
        switch destination {
        case .humanChat(let id):
            if splitChannelID == id { splitChannelID = nil }
        case .conversation: break
        case .overview, .tickets, .board: splitChannelID = nil
        }
        page = destination
        switch destination {
        case .conversation(let id):
            lastConversation = id
            let input = drafts[id] ?? Draft()
            drafts[id] = input
            draft = input
            if let tree = state.agents[id]?.workspaceID { collapsedTrees.remove(tree) }
            let filtered = streamMode.filters(id)
            let target = target.flatMap { filtered && !$0.isForUser ? nil : $0 }
            // Bind each request to one viewport so rapid switches cannot mix audiences.
            conversation = Conversation(forUserOnly: filtered, target: target, position: position)
            let key = readingKey(id)
            conversation.onReadPosition = { [preferences] position in
                if let position, let data = try? JSONEncoder().encode(position) {
                    preferences.set(data, forKey: key)
                } else {
                    preferences.removeObject(forKey: key)
                }
            }
            loadHistory(.initial, in: conversation)
            input.focus()
        case .humanChat: break
        case .board: loadBoard()
        case .overview, .tickets:
            if !remoteMode { run { try await self.client.refreshTickets() } }
        }
    }

    func canOpenConversation(_ id: String) -> Bool {
        if id == Agent.mainID { return !remoteMode }
        if snapshot.multiplayer.mode == .joining && !snapshot.multiplayer.isRemote { return false }
        return state.agents[id].map(state.isCurrentMember) ?? !remoteMode
    }

    func show(_ id: String) {
        if selectedID == id && conversation.loaded { showLatest(id) }
        else { select(.conversation(id)) }
    }

    func didDelete(_ row: TranscriptItem) {
        if let data = preferences.data(forKey: readingKey(row.agentID)),
           let saved = try? JSONDecoder().decode(TranscriptPosition.self, from: data), saved.message.id == row.id {
            preferences.removeObject(forKey: readingKey(row.agentID))
        }
        if drafts[row.agentID]?.reply?.itemID == row.id { drafts[row.agentID]?.setReply(nil) }
    }

    func editLastMessage() {
        guard let id = selectedID, sheet == nil, !agent.retired, canUseAgentControls, draft.isEmpty else { return }
        let input = draft
        run {
            let row = try await self.client.lastUserMessage(in: id)
            guard self.selectedID == id, self.sheet == nil, self.draft === input, input.isEmpty else { return }
            guard let row, self.canReply(to: row) else {
                self.toast("No message to edit")
                return
            }
            self.sheet = .editMessage(row, queued: self.agent.queue.contains { $0.id == row.id })
        }
    }

    func canReply(to row: TranscriptItem) -> Bool {
        selectedID == row.agentID && canOpenConversation(row.agentID) && canUseAgentControls && !agent.retired && row.canReply
    }

    func reply(to row: TranscriptItem) {
        guard canReply(to: row) else { return }
        draft.setReply(ReplyReference(row, in: agent))
    }

    func showOriginal(_ reply: ReplyReference) {
        guard let id = selectedID, reply.canDisplay(in: id), canOpenConversation(id) else { return }
        replyLookup?.cancel()
        replyLookup = Task { [weak self, client] in
            do {
                try Task.checkCancellation()
                let source = try await client.replySource(reply.itemID, in: id)
                guard !Task.isCancelled, let self, self.selectedID == id, self.canOpenConversation(id) else { return }
                self.select(.conversation(id), target: source)
            } catch {
                if !Task.isCancelled && !(error is CancellationError) { self?.error = error.localizedDescription }
            }
        }
    }

    func loadHistory(_ direction: Conversation.Direction, in viewport: Conversation) {
        guard let id = selectedID, conversation === viewport, historyTask == nil else { return }
        historyTask = Task { [weak self, client] in
            do {
                try await viewport.load(id, client: client, direction: direction)
                guard !Task.isCancelled, let self, self.conversation === viewport else { return }
                self.historyTask = nil
                if direction == .initial, self.isCurrent, self.selectedID == id, viewport.following {
                    self.rememberLatest(in: viewport)
                    try? await client.markRead(id)
                }
            } catch {
                guard !Task.isCancelled, let self, self.conversation === viewport else { return }
                self.historyTask = nil
                if !(error is CancellationError) { self.error = error.localizedDescription }
            }
        }
    }

    func loadBoard(more: Bool = false) {
        let token = UUID()
        boardToken = token
        let before = more ? board.first?.sequence ?? .max : .max
        let query = boardQuery
        run {
            guard token == self.boardToken else { return }
            let posts = try await self.client.posts(before: before, limit: 101, query: query)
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

    // Once the editor clears, quit review must still account for a message
    // until the service acknowledges it or the draft is restored.
    func sendDraft(_ job: @escaping @MainActor () async throws -> Void) {
        pendingSends += 1
        run {
            defer { self.pendingSends -= 1 }
            try await job()
        }
    }

    func submit(steer: Bool = true) {
        let id = lastConversation
        let input = draft
        guard !reconnecting, input.canSend else { return }
        let text = input.text, files = input.files, reply = input.reply
        if !conversation.following { showLatest(id) }
        input.text = ""
        input.files = []
        input.setReply(nil)
        sendDraft {
            do { try await self.client.submit(text, to: id, files: files, steer: steer, replyingTo: reply?.itemID) }
            catch {
                input.text = text + input.text
                input.addAttachments(files)
                if input.reply == nil { input.reply = reply }
                throw error
            }
        }
    }

    func signIn() {
        run {
            let url = try await self.client.beginLogin()
            if !NSWorkspace.shared.open(url) {
                try await self.client.cancelLogin()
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

    func chooseDemo() {
        let panel = NSOpenPanel()
        panel.title = "Preview HTML in this checkout"
        panel.directoryURL = directory
        panel.allowedContentTypes = [.html]
        panel.prompt = "Preview"
        if panel.runModal() == .OK, let file = panel.url {
            guard let artifact = ProjectArtifact(selectedFile: file), artifact.isInside(directory) else {
                error = PreviewFiles.Failure.outsideProject.localizedDescription
                return
            }
            openFile(artifact)
        }
    }

    func addWorker(workspace: String? = nil, ticket: String? = nil) {
        guard !remoteMode else { return }
        sheet = .dispatch(.worker, parent: agent.role.isCoordinator ? agent.id : Agent.mainID,
                          workspace: workspace, ticket: ticket)
    }

    func modelChanged(_ selection: ModelSelection) {
        let id = lastConversation
        run { try await self.client.selectModel(selection, for: id) }
    }

    func permissions(_ permission: PermissionSettings) {
        let initial = state.settings
        var settings = initial
        settings.permissions = permission
        run { try await self.client.configure(settings, replacing: initial) }
    }

    func control(_ id: String, _ action: AgentControl) { run { try await self.client.control(id, action) } }

    func togglePause() {
        let value = !state.paused
        run { try await self.client.setProjectPaused(value) }
    }
}

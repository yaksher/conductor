import Foundation

public struct PendingApproval: Codable, Identifiable, Hashable, Sendable {
    /// RPC IDs can be reused after resolution or reconnection.
    public private(set) var lifetimeID = UUID()
    public var agentID: String
    public var request: Approval
    public var id: JSONValue { request.id }
}

public struct ProjectSnapshot: Codable, Sendable {
    public var state: ProjectState
    public var tickets: [Ticket]
    public var connection: Connection
    public var account: AccountSummary?
    public var models: [ModelOption]
    public var allModels: [ModelOption]
    public var multiplayer = MultiplayerStatus()
    public var humanChat: HumanChatStatus?
    public var approvals: [PendingApproval]
    public var sideChats: [SideChat] = []
    // Helpers with their own connection have no durable agent or run.
    var reservedSubagentCount = 0
    public var liveSubagents: Int { state.liveSubagents + reservedSubagentCount }
    public var activeCount: Int { state.activeCount + reservedSubagentCount }

    public init(state: ProjectState = .init(), tickets: [Ticket] = [], connection: Connection = .offline,
                account: AccountSummary? = nil, models: [ModelOption] = [], allModels: [ModelOption]? = nil,
                approvals: [PendingApproval] = []) {
        self.state = state
        self.tickets = tickets
        self.connection = connection
        self.account = account
        self.models = models
        self.allModels = allModels ?? models
        self.approvals = approvals
    }
}

public enum ProjectEvent: Codable, Sendable {
    case snapshot(ProjectSnapshot)
    /// The host connection is unavailable until the next resync.
    case reconnecting
    /// The client missed events. Re-read any open transcript and board pages.
    case resync(ProjectSnapshot)
    case items([TranscriptItem])
    case post(BoardPost)
    case issue(String)
}

public enum AgentControl: String, Codable, Sendable { case pause, resume, stop }

/// One serialized dispatcher owns a project's durable state. Every provider wait
/// may be interleaved with pause, message delivery, turn completion and shutdown.
public actor ProjectEngine {
    nonisolated let mobileAccess = MobileAccess()
    public nonisolated let location: ProjectLocation
    public nonisolated let events: AsyncStream<ProjectEvent>
    private let output: AsyncStream<ProjectEvent>.Continuation
    private(set) var eventSequence: Int64 = 0
    let providerFactory: @Sendable () -> any InferenceProvider
    let journal: ProjectJournal
    let ticketStore: TicketStore
    let worktrees: GitWorktrees
    let mailbox: ShellMailbox
    var state: ProjectState
    var tickets: [Ticket] { didSet { capacity.open = nil } }
    var widgetRuns = [UUID: WidgetGrant]()
    var capacity = CapacityMonitor()
    var ticketByID: [String: Ticket]
    var connection: Connection = .offline
    var account: AccountSummary?
    var accountGeneration = 0
    var lastLimitRead: Date?
    var pendingLimits: [AccountSummary.UsageWindow] = []
    var catalog: ModelCatalog
    var approvals = [PendingApproval]() {
        didSet { discardResolvedChats() }
    }
    var sideChats = [SideChat]()
    var sideChatTasks = [UUID: Task<Void, Never>]()
    // A cancelled reply or a detached read can outlive its visible chat.
    var sideWorkspaceUsers = [UUID: String]()
    let sideChatReply: @Sendable (SideChat) async throws -> String
    var provider: (any InferenceProvider)?
    private var retiringProvider: Task<Void, Never>?
    var listener: Task<Void, Never>?
    var clock: Task<Void, Never>?
    var mailboxSource: DispatchSourceFileSystemObject?
    var streamFlush: Task<Void, Never>?
    var streams: [String: TranscriptItem] = [:]
    var changed = Set<String>()
    var pendingEnds: [String: TurnOutcome] = [:]
    var responsesInFlight = Set<JSONValue>()
    var threadMap: [String: String] = [:]
    var suspendingCoordinatorThreads = Set<String>()
    var blockedWorkspaces = Set<String>()
    var reservedSubagentSlots = Set<UUID>()
    var turnAnswers: [String: String] = [:]
    var pendingUserAnswers: [String: TranscriptItem] = [:]
    var lastReports: [String: String] = [:]
    var starting = [String: DeliveredContext]()
    var completedTurns = [String: [String]]()
    var storageFailure: String?
    var closing = false
    var multiplayer = MultiplayerRuntime()
    var humanChatRevision: Int64 = 0

    public static func open(_ location: ProjectLocation, initialPrompts: PromptLibrary = .defaults,
                            initialMaxWorkers: Int = ProjectSettings.defaultMaxWorkers,
                            initialMaxCoordinators: Int = ProjectSettings.defaultMaxCoordinators,
                            initialMaxSubagents: Int = ProjectSettings.defaultMaxSubagents) async throws -> ProjectEngine {
        try await Task.detached(priority: .userInitiated) {
            try ProjectEngine(location: location, initialPrompts: initialPrompts, initialMaxWorkers: initialMaxWorkers, initialMaxCoordinators: initialMaxCoordinators,
                              initialMaxSubagents: initialMaxSubagents, provider: { CodexProvider() })
        }.value
    }

    init(location: ProjectLocation, initialPrompts: PromptLibrary = .defaults,
         initialMaxWorkers: Int = ProjectSettings.defaultMaxWorkers,
         initialMaxCoordinators: Int = ProjectSettings.defaultMaxCoordinators,
         initialMaxSubagents: Int = ProjectSettings.defaultMaxSubagents,
         sideChatReply: @Sendable @escaping (SideChat) async throws -> String = { try await CodexProvider.sideChatReply($0) },
         provider: @Sendable @escaping () -> any InferenceProvider) throws {
        self.sideChatReply = sideChatReply
        let trees = GitWorktrees(root: location.root, storage: location.worktrees)
        try trees.validate()
        self.location = location
        worktrees = trees
        providerFactory = provider
        (events, output) = AsyncStream.makeStream()
        journal = try ProjectJournal(storage: location.storage)
        ticketStore = TicketStore(root: location.root)
        mailbox = try ShellMailbox()
        var recovered = try journal.load(initialPrompts: initialPrompts, initialMaxWorkers: initialMaxWorkers, initialMaxCoordinators: initialMaxCoordinators,
                                         initialMaxSubagents: initialMaxSubagents)
        if let session = recovered.participation {
            tickets = try journal.cached([Ticket].self, name: session.key) ?? []
        } else {
            tickets = try ticketStore.load()
        }
        ticketByID = Dictionary(uniqueKeysWithValues: tickets.map { ($0.id, $0) })
        for var agent in recovered.agents.values {
            if let run = agent.run {
                // An unacknowledged start may have been accepted. Never silently
                // repeat an interrupted command after the process restarts.
                agent.paused = true
                agent.failure = "The previous session stopped mid-turn. Review the worktree before resuming."
                if let steering = run.steering, steering.origin != .reportContext { agent.queue.insert(steering, at: 0) }
                if run.message.origin != .capacity { agent.queue.insert(Self.continuation(run), at: 0) }
                agent.run = nil
                recovered.agents[agent.id] = agent
            }
            // Discard legacy durable IDs without changing the user's Codex history.
            agent.clearEphemeralSession()
            recovered.agents[agent.id] = agent
        }
        guard recovered.agents[Agent.mainID]?.role == .conductor else {
            throw ConductorError("The saved project is missing its conductor.")
        }
        try journal.cache([MultiplayerAgent](), as: "agents")
        if let session = recovered.participation {
            multiplayer.status.mode = .disconnected
            multiplayer.status.isRemote = true
            multiplayer.status.name = session.name
            multiplayer.status.machineID = session.machineID
            multiplayer.status.error = "Rejoin the host or leave to use this project locally."
        }
        state = recovered
        catalog = ModelCatalog(nil, settings: recovered.settings)
        try journal.save(recovered)
        mobileAccess.update(ready: false, generation: multiplayer.generation, mode: multiplayer.status.mode,
                            participation: state.participation?.key, accountGeneration: accountGeneration)
    }

    deinit {
        capacity.timer?.cancel()
        for task in sideChatTasks.values { task.cancel() }
        listener?.cancel()
        clock?.cancel()
        mailboxSource?.cancel()
        streamFlush?.cancel()
        multiplayer.accept?.cancel()
        multiplayer.listener?.close()
        output.finish()
    }

    public func snapshot() -> ProjectSnapshot {
        var result = ProjectSnapshot(state: state, tickets: tickets, connection: connection, account: account,
                                     models: catalog.enabled, allModels: catalog.all, approvals: approvals)
        result.reservedSubagentCount = reservedSubagentSlots.count
        result.sideChats = sideChatSnapshot()
        result.multiplayer = multiplayer.status
        result.humanChat = humanChatStatus
        return result
    }

    // Count at the source. An attachment can read the snapshot and its exact
    // cursor in one actor turn even when the host is still draining the stream.
    func emit(_ event: ProjectEvent) {
        eventSequence += 1
        output.yield(event)
    }

    func publish() {
        refreshMobileAccess()
        publishMultiplayer()
        monitorCapacity()
        emit(.snapshot(snapshot()))
    }
    func issue(_ message: String) { emit(.issue(message)) }

    /// If durability fails, stop dispatching. Recovery requires reopening the
    /// project rather than continuing to edit behind an out-of-date journal.
    @discardableResult func checkpoint() -> Bool {
        guard storageFailure == nil else { return false }
        do { try journal.save(state); publish(); return true }
        catch { failStorage(error); return false }
    }

    func failStorage(_ error: Error) {
        if storageFailure == nil { issue(error.localizedDescription) }
        storageFailure = error.localizedDescription
        state.paused = true
        publish()
    }

    func writable() throws {
        if let storageFailure { throw ConductorError(storageFailure) }
        if closing { throw ConductorError("The project is closing.") }
    }


    public func connect() async {
        // Failure is visible immediately. Reconnect must still join the old
        // provider, including failures while loading the initial account.
        while let retirement = retiringProvider {
            await retirement.value
            if retiringProvider == retirement { retiringProvider = nil }
        }
        guard !closing, connection != .connecting, provider == nil else { return }
        reconcileTicketQueues()
        if mailboxSource == nil { startLocalServices() }
        let client = providerFactory()
        provider = client
        connection = .connecting
        publish()
        do {
            try await client.connect()
            guard provider === client else { await client.stop(); return }
            listener = Task { [weak self] in
                for await event in client.events {
                    guard !Task.isCancelled else { break }
                    await self?.handle(event, from: client)
                }
            }
            try await refreshAccount()
        } catch {
            guard provider === client else { return }
            await disconnect(error.localizedDescription)
        }
    }

    public func refreshAccount() async throws {
        guard let provider else { throw ConductorError("Connect Codex first.") }
        accountGeneration += 1
        let generation = accountGeneration
        account = nil
        pendingLimits = []
        lastLimitRead = nil
        publish()
        let summary = try await provider.account()
        guard self.provider === provider, accountGeneration == generation else { return }
        guard let summary else {
            account = nil
            catalog = ModelCatalog(nil, settings: state.settings)
            if connection != .signingIn { connection = .signedOut }
            publish()
            return
        }
        let available = try await provider.models()
        guard self.provider === provider, accountGeneration == generation else { return }
        account = summary
        connection = .ready
        catalog = ModelCatalog(available, settings: state.settings)
        state.reconcileModels(catalog)
        guard checkpoint() else { return }
        pump()
        await refreshUsage()
    }

    public func beginLogin() async throws -> URL {
        guard let provider, connection == .signedOut else { throw ConductorError("Connect Codex first.") }
        connection = .signingIn
        publish()
        do { return try await provider.login() }
        catch {
            connection = .signedOut
            publish()
            throw error
        }
    }

    public func cancelLogin() async throws {
        guard connection == .signingIn else { return }
        defer { connection = .signedOut; publish() }
        try await provider?.cancelLogin()
    }

    func disconnect(_ reason: String) async {
        for task in sideChatTasks.values { task.cancel() }
        let client = provider
        provider = nil
        listener?.cancel()
        listener = nil
        connection = .failed(reason)
        account = nil
        approvals.removeAll()
        responsesInFlight.removeAll()
        for agent in state.agents.values {
            forgetEphemeralSession(agent.id)
        }
        for id in state.agents.keys where state.agents[id]?.run != nil {
            failRun(id, error: "Codex disconnected. Inspect the thread before resuming.")
        }
        publish()
        if let client {
            let retirement = Task { await client.stop() }
            retiringProvider = retirement
            await retirement.value
        }
    }

    public func shutdown() async {
        guard !closing else { return }
        connection = .offline
        mailboxSource?.cancel()
        clock?.cancel()
        streamFlush?.cancel()
        consumeShell()
        closing = true
        mobileAccess.invalidate()
        let review = capacity.timer
        capacity.cancel()
        let replies = Array(sideChatTasks.values)
        sideChats.removeAll()
        for task in replies { task.cancel() }
        closeMultiplayer()
        flushStreams()
        for agent in state.agents.values where agent.run != nil { finishStreams(agent.id, turn: agent.run?.turnID) }
        // Leave active runs marked in storage. On the next launch they require
        // explicit review and resume, including unconfirmed in-flight starts.
        listener?.cancel()
        let client = provider
        provider = nil
        let unanswered = approvals.filter { !responsesInFlight.contains($0.id) }
        approvals.removeAll()
        for approval in unanswered {
            try? await client?.respond(approval.id, result: approval.request.denial)
        }
        await client?.stop()
        await retiringProvider?.value
        await review?.value
        for task in replies { await task.value }
        output.finish()
    }

    /// A new provider session is opt-in. Old Codex rollouts and local transcripts
    /// remain intact, and no user messages or actions are automatically replayed.
    public func startFreshSession(_ id: String, replacing thread: String) throws {
        try writable()
        guard var agent = state.agents[id], agent.threadID == thread, agent.canStartFreshSession else {
            throw ConductorError("Wait for the thread to become idle and clear its queue before starting a session.")
        }
        agent.threadID = nil
        agent.toolsetVersion = nil
        agent.actualModel = nil
        agent.lastTokenCount = nil
        var next = state
        next.agents[id] = agent
        do {
            let row = try journal.transaction {
                let row = try journal.put(TranscriptItem(agentID: id, kind: .notice, text: "New Codex context on next message",
                                                         detail: "Previous Codex thread ID · \(thread)"))
                next.agents[id]?.contextStartSequence = row.sequence
                next.agents[id]?.confirmedUserInputs = nil
                try journal.save(next)
                return row
            }
            state = next
            threadMap.removeValue(forKey: thread)
            completedTurns[id] = nil
            emit(.items([row]))
            publish()
            Task { [provider] in await provider?.release(thread: thread) }
        } catch {
            failStorage(error)
            throw error
        }
    }

    public func history(_ agentID: String, before: Int64 = .max, limit: Int = 60,
                        forUserOnly: Bool = false) throws -> [TranscriptItem] {
        let rows = try journal.history(agentID, before: before, limit: limit, forUserOnly: forUserOnly)
        return resolveHistory(rows, in: agentID)
    }

    public func history(_ agentID: String, after: Int64, limit: Int = 60,
                        forUserOnly: Bool = false) throws -> [TranscriptItem] {
        let rows = try journal.history(agentID, after: after, limit: limit, forUserOnly: forUserOnly)
        return resolveHistory(rows, in: agentID)
    }

    private func resolveHistory(_ rows: [TranscriptItem], in agentID: String) -> [TranscriptItem] {
        // Reuse the journal's page unchanged when all its rows are complete.
        var result = rows
        for index in rows.indices where rows[index].streaming {
            if var live = streams[streamKey(agentID, rows[index].id)] {
                // The journal rechecks the quote's current visibility on read.
                live.reply = rows[index].reply
                result[index] = live
            } else {
                result[index].streaming = false
                result[index].failed = true
                if result[index].text.isEmpty { result[index].text = "Output was interrupted." }
            }
        }
        return result
    }

    public func search(_ text: String, agentID: String? = nil, forUserOnly: Bool = false) throws -> [TranscriptItem] {
        try Task.checkCancellation()
        return try journal.search(text, agentID: agentID, forUserOnly: forUserOnly)
    }

    public func posts(before: Int64 = .max, limit: Int = 100, query: String = "") throws -> [BoardPost] {
        try journal.posts(before: before, limit: limit, query: query, session: state.participation?.key)
    }

    public func inspect(workspaceID: String?, includeUntrackedContents: Bool = false) async throws -> GitInspection {
        let workspace = state.workspaces.first(where: { $0.id == workspaceID })
        guard workspaceID == nil || workspace != nil else { throw ConductorError("This worktree no longer exists.") }
        let path = workspace?.git.path ?? location.root
        return try await Task.detached(priority: .utility) { [worktrees] in
            try worktrees.inspect(path: path, includeUntrackedContents: includeUntrackedContents)
        }.value
    }

    public func markRead(_ id: String) {
        if state.agents[id]?.hasUnread == true {
            state.agents[id]?.hasUnread = false
            checkpoint()
        }
    }
}

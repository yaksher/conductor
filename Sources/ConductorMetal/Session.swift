import AppKit
import ConductorCore

/// One event consumer and at most one pending history page per open project.
@MainActor final class Session {
    let location: ProjectLocation
    private enum Source {
        case live(ProjectEngine)
        case history(HistoryReader)
    }
    private let source: Source
    var engine: ProjectEngine? {
        if case .live(let engine) = source { return engine }
        return nil
    }
    var reader: HistoryReader? {
        if case .history(let reader) = source { return reader }
        return nil
    }
    private unowned let desktop: Desktop
    private var view: Surface { desktop.view }
    private var listener: Task<Void, Never>?
    private var flush: Task<Void, Never>?
    private(set) var page: Task<Void, Never>?
    private var connection: Task<Void, Never>?
    private var pendingSnapshot: ProjectSnapshot?
    private var invalidated = false
    private var changes = [String: TranscriptItem]()
    private var loaded = false
    private var markingRead: String?
    private var closed = false
    private var visible = false
    private(set) var latest: ProjectSnapshot?
    private(set) var reconnecting = false
    private var backgroundIssue: String?
    var pendingSelection: String?
    private static let pageSize = 100

    init(_ desktop: Desktop, location: ProjectLocation, history: Bool) async throws {
        self.desktop = desktop
        self.location = location
        if history {
            let reader = try await Task.detached(priority: .userInitiated) { try HistoryReader(location) }.value
            source = .history(reader)
        } else {
            let limits = MetalSettingsDefaults.limits
            let client = try await ProjectClient.open(location, initialPrompts: MetalPromptDefaults.saved ?? .defaults,
                                                      initialMaxWorkers: limits.workers,
                                                      initialMaxCoordinators: limits.coordinators,
                                                      initialMaxSubagents: limits.subagents)
            source = .live(Self.hosted(client, desktop))
            latest = client.initialSnapshot
        }
    }

    init(_ desktop: Desktop, direct: ConductorCore.ProjectEngine) {
        self.desktop = desktop
        location = direct.location
        source = .live(MetalProject(direct: direct))
    }

    init(_ desktop: Desktop, client: ProjectClient) {
        self.desktop = desktop
        location = client.location
        source = .live(Self.hosted(client, desktop))
        latest = client.initialSnapshot
    }

    private static func hosted(_ client: ProjectClient, _ desktop: Desktop) -> ProjectEngine {
        MetalProject(client: client) { [weak desktop, name = client.location.name] text in
            desktop?.notify("\(name) — \(text)")
        }
    }

    func snapshot() async throws -> ProjectSnapshot {
        switch source {
        case .live(let engine):
            if let latest { return latest }
            return await engine.snapshot()
        case .history(let reader):
            let state = try await reader.state()
            let tickets = await Task.detached(priority: .userInitiated) { [location] in
                (try? TicketStore(root: location.root).load()) ?? []
            }.value
            return ProjectSnapshot(state: state, tickets: tickets)
        }
    }

    func start(_ snapshot: ProjectSnapshot) {
        guard !closed else { return }
        visible = true
        view.reconnecting = reconnecting
        apply(latest ?? snapshot)
        invalidated = false
        if !remoteMode { view.inspectorState.start(view, location: location) }
        reload()
        if let backgroundIssue {
            desktop.notify(backgroundIssue)
            self.backgroundIssue = nil
        }
        listen()
    }

    func listen() {
        guard !closed, listener == nil, let engine else { return }
        listener = Task { [weak self] in
            for await event in engine.events {
                guard !Task.isCancelled else { return }
                self?.receive(event)
            }
        }
        connection = Task { await engine.connect() }
    }

    func park() {
        visible = false
        flush?.cancel()
        flush = nil
        page?.cancel()
        page = nil
        pendingSnapshot = nil
        pendingSelection = nil
        invalidated = false
        loaded = false
        changes.removeAll()
    }

    func shutdown() async {
        guard !closed else { return }
        park()
        closed = true
        listener?.cancel()
        connection?.cancel()
        await engine?.shutdown()
    }

    private func receive(_ event: ProjectEvent) {
        guard !closed else { return }
        switch event {
        case .reconnecting: reconnecting = true
        case .resync(let next):
            reconnecting = false
            latest = next
        case .snapshot(let next):
            latest = next
        case .issue(let text) where !visible: backgroundIssue = text
        default: break
        }
        guard visible else { return }
        switch event {
        case .issue(let text): desktop.notify(text); return
        case .snapshot(let next): pendingSnapshot = next
        case .resync(let next):
            // A following snapshot must not cancel the reload after a deletion.
            desktop.refreshMobile()
            invalidated = true
            pendingSnapshot = next
        case .items(let rows):
            if !remoteMode { view.inspectorState.receive(rows, view: view) }
            for row in rows where row.agentID == view.selected { changes[row.id] = row }
            if changes.isEmpty { return }
        case .post(let post): desktop.boardChanged(post); return
        case .reconnecting:
            view.reconnecting = true
            view.refresh()
            return
        }
        guard flush == nil else { return }
        flush = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
            self?.commitEvents()
        }
    }

    private func commitEvents() {
        flush = nil
        if let snapshot = pendingSnapshot {
            pendingSnapshot = nil
            apply(snapshot)
        }
        if invalidated {
            invalidated = false
            if !remoteMode { view.inspectorState.reload(view) }
            if view.page == .board { desktop.pageOpened() }
            reload()
        } else if page == nil {
            applyChanges()
        }
        view.refresh()
    }

    private var remoteMode: Bool {
        guard let status = latest?.multiplayer else { return false }
        return status.isRemote || status.mode == .joining
    }

    func canOpenConversation(_ id: String) -> Bool {
        guard let latest else { return false }
        if id == Agent.mainID { return !remoteMode }
        if remoteMode && !latest.multiplayer.isRemote { return false }
        return latest.state.agents[id].map(latest.state.isCurrentMember) ?? !remoteMode
    }

    func apply(_ snapshot: ProjectSnapshot) {
        guard visible, !closed else { return }
        let previous = view.snapshot
        let changedScope = previous.multiplayer.isRemote != snapshot.multiplayer.isRemote ||
            (snapshot.multiplayer.isRemote && previous.humanChat?.scope != snapshot.humanChat?.scope) ||
            (previous.multiplayer.mode == .joining) != (snapshot.multiplayer.mode == .joining)
        latest = snapshot
        view.reconnecting = reconnecting
        view.snapshot = snapshot
        if changedScope {
            invalidated = true
            pendingSelection = nil
            desktop.scopeChanged(from: previous)
            view.inspectorState = MetalInspector()
            if !remoteMode { view.inspectorState.start(view, location: location) }
        }
        view.sideChat.reconcile(previous.sideChats, with: snapshot.sideChats, in: view)
        view.human.update(view, client: engine?.client, resync: invalidated)
        view.threads = snapshot.state.orderedAgents.filter {
            snapshot.state.isCurrentMember($0) && canOpenConversation($0.id)
        }
        if let pendingSelection, snapshot.state.agents[pendingSelection] != nil, canOpenConversation(pendingSelection) {
            desktop.showThread(pendingSelection)
        } else if !canOpenConversation(view.selected) {
            if view.page == .thread { desktop.showPage(.overview) }
        } else if !remoteMode && !view.threads.contains(where: { $0.id == view.selected }) {
            desktop.showThread(Agent.mainID, reveal: false)
        }
        desktop.updateMultiplayer()
    }

    private var filtered: Bool { view.selected == Agent.mainID && view.filtered }

    private func applyChanges() {
        guard !changes.isEmpty else { return }
        for row in changes.values.sorted(by: { $0.sequence < $1.sequence }) {
            let visible = !filtered || row.isForUser
            if visible && !view.items.hasEarlier && row.sequence < view.items.firstSequence {
                // A hidden first row can become visible upon finalization.
                view.items.prepend([row])
            } else {
                view.items.receive(row, visible: visible)
            }
        }
        changes.removeAll(keepingCapacity: true)
    }

    func reload() {
        guard visible, !closed else { return }
        page?.cancel()
        page = nil
        changes.removeAll()
        loaded = false
        view.items.reset([])
        loadPage(earlier: false)
        view.refresh()
    }

    func loadPage(earlier: Bool) {
        guard visible, canOpenConversation(view.selected), !closed, page == nil, !earlier || view.items.hasEarlier else { return }
        let id = view.selected
        let before = earlier ? view.items.firstSequence : Int64.max
        let filtered = filtered
        page = Task { [weak self, source] in
            do {
                try Task.checkCancellation()
                let rows: [TranscriptItem]
                switch source {
                case .live(let engine):
                    rows = try await engine.history(id, before: before, limit: Self.pageSize, forUserOnly: filtered)
                case .history(let reader):
                    rows = try await reader.history(id, before: before, filtered: filtered)
                }
                // Switching threads, filters or projects cancels this task even
                // if the journal had already begun its synchronous database read.
                guard let self, !Task.isCancelled else { return }
                if earlier { self.view.items.prepend(rows) }
                else { self.view.items.reset(rows, earlier: rows.count == Self.pageSize) }
                self.loaded = true
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.view.items.hasEarlier = false
                self.desktop.notify(error.localizedDescription)
            }
            guard let self else { return }
            self.page = nil
            if self.loaded { self.desktop.restoreReadingPosition() }
            // Changes received during either page read take precedence over
            // the page, including stream completions now hidden from For You.
            self.applyChanges()
            self.view.refresh()
        }
    }

    func markReadIfVisible() {
        guard visible, !reconnecting, !closed, let engine, loaded, !invalidated, canOpenConversation(view.selected), view.canMarkRead,
              desktop.window.isKeyWindow, markingRead != view.selected else { return }
        let id = view.selected
        markingRead = id
        Task { [weak self] in
            await engine.markRead(id)
            if self?.markingRead == id { self?.markingRead = nil }
        }
    }
}

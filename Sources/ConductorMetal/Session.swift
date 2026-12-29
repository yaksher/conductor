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
    private var page: Task<Void, Never>?
    private var connection: Task<Void, Never>?
    private var pendingSnapshot: ProjectSnapshot?
    private var invalidated = false
    private var changes = [String: TranscriptItem]()
    private var loaded = false
    private var markingRead: String?
    private var closed = false
    var pendingSelection: String?
    private static let pageSize = 100

    init(_ desktop: Desktop, location: ProjectLocation, history: Bool) async throws {
        self.desktop = desktop
        self.location = location
        if history {
            let reader = try await Task.detached(priority: .userInitiated) { try HistoryReader(location) }.value
            source = .history(reader)
        } else {
            source = .live(try await ProjectEngine.open(location))
        }
    }

    func snapshot() async throws -> ProjectSnapshot {
        switch source {
        case .live(let engine): return await engine.snapshot()
        case .history(let reader): return try await ProjectSnapshot(state: reader.state())
        }
    }

    func start(_ snapshot: ProjectSnapshot) {
        apply(snapshot)
        reload()
        guard let engine else { return }
        listener = Task { [weak self] in
            for await event in engine.events {
                guard !Task.isCancelled else { return }
                self?.receive(event)
            }
        }
        connection = Task { await engine.connect() }
    }

    func shutdown() async {
        closed = true
        listener?.cancel()
        flush?.cancel()
        page?.cancel()
        connection?.cancel()
        await engine?.shutdown()
    }

    private func receive(_ event: ProjectEvent) {
        switch event {
        case .issue(let text): desktop.notify(text); return
        case .snapshot(let next): pendingSnapshot = next
        case .resync(let next):
            // A following snapshot must not cancel the reload after a deletion.
            invalidated = true
            pendingSnapshot = next
        case .items(let rows):
            for row in rows where row.agentID == view.selected { changes[row.id] = row }
            if changes.isEmpty { return }
        case .reconnecting, .post: return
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
            reload()
        } else if page == nil {
            applyChanges()
        }
        view.refresh()
    }

    func apply(_ snapshot: ProjectSnapshot) {
        guard !closed else { return }
        view.snapshot = snapshot
        view.threads = snapshot.state.orderedAgents.filter(snapshot.state.isCurrentMember)
        if let pendingSelection, snapshot.state.agents[pendingSelection] != nil {
            desktop.showThread(pendingSelection)
        } else if !view.threads.contains(where: { $0.id == view.selected }) {
            desktop.showThread(Agent.mainID)
        }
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
        guard !closed else { return }
        page?.cancel()
        page = nil
        changes.removeAll()
        loaded = false
        view.items.reset([])
        loadPage(earlier: false)
        view.refresh()
    }

    func loadPage(earlier: Bool) {
        guard !closed, page == nil, !earlier || view.items.hasEarlier else { return }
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
            // Changes received during either page read take precedence over
            // the page, including stream completions now hidden from For You.
            self.applyChanges()
            self.view.refresh()
        }
    }

    func markReadIfVisible() {
        guard !closed, let engine, loaded, !invalidated, !view.loading, desktop.window.isKeyWindow,
              view.items.following, view.current.hasUnread, markingRead != view.selected else { return }
        let id = view.selected
        markingRead = id
        Task { [weak self] in
            await engine.markRead(id)
            if self?.markingRead == id { self?.markingRead = nil }
        }
    }
}

import Foundation
import Observation

@MainActor @Observable
final class MobileStore {
    private let client: any PhoneAPI
    private(set) var projects = [PhoneProject]()
    private(set) var projectID: String?
    private(set) var snapshot: MobileSnapshot?
    private(set) var scopeID = UUID()
    private(set) var chatID = UUID()
    private(set) var threadID: String?
    private(set) var audience = MobileRequest.Audience.forYou
    private(set) var isOffline = false
    private(set) var unauthorized = false
    private(set) var errorMessage: String?
    private(set) var isWriting = false
    private(set) var isLoadingOlder = false
    private(set) var isRefreshing = false
    private var history = Feed<MobileMessage>()
    private var board = Feed<MobilePost>()
    private var lastSnapshot: ContinuousClock.Instant?
    private var lastDirectory: ContinuousClock.Instant?
    @ObservationIgnored private var drafts = [String: [String: ComposerDraft]]()
    @ObservationIgnored private var reader: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()
    private(set) var sessionID = UUID()
    @ObservationIgnored private var ticketRevisions = [String: String]()
    @ObservationIgnored private var queueRevisions = [String: (revision: String, editable: Set<String>)]()
    @ObservationIgnored private var pendingDetail = [String: String]()

    init(client: any PhoneAPI) { self.client = client }

    var thread: MobileThread? { snapshot?.threads.first { $0.id == threadID } }
    var messages: [MobileMessage] { history.rows }
    var posts: [MobilePost] { board.rows }
    var hasOlderMessages: Bool { history.before != nil }
    var hasOlderPosts: Bool { board.before != nil }
    var canWrite: Bool {
        !isWriting && !unauthorized && !isOffline && snapshot?.ready == true &&
        lastSnapshot.map { $0.duration(to: .now) < .seconds(30) } == true
    }

    func clearError() { errorMessage = nil }

    func draft(for id: String) -> ComposerDraft {
        guard let projectID else { return ComposerDraft() }
        if let draft = drafts[projectID]?[id] { return draft }
        let draft = ComposerDraft()
        drafts[projectID, default: [:]][id] = draft
        return draft
    }

    func reset() {
        sessionID = UUID()
        projects = []
        drafts.removeAll()
        lastDirectory = nil
        unauthorized = false
        isOffline = false
        changeProject(nil)
    }

    // The terminal belongs to a pairing, independent of project selection.
    // Its permission may be revoked while the project remains accessible.
    func terminal(_ request: MobileTerminalRequest, sessionID: UUID) async throws -> MobileTerminalResponse {
        guard sessionID == self.sessionID, !unauthorized else { throw CancellationError() }
        guard let transport = client as? any PhoneTerminalAPI else { throw PhoneClientError.invalidResponse }
        try Task.checkCancellation()
        do {
            let result = try await transport.terminal(request)
            guard sessionID == self.sessionID else { throw CancellationError() }
            return result
        } catch {
            guard sessionID == self.sessionID else { throw CancellationError() }
            if (error as? PhoneClientError) == .unauthorized { failed(error) }
            throw error
        }
    }

    func selectProject(_ id: String?) {
        guard id != projectID, id == nil || projects.contains(where: { $0.id == id }) else { return }
        changeProject(id)
        if id != nil { startRefresh(directory: false) }
    }

    private func changeProject(_ id: String?) {
        scopeID = UUID()
        projectID = id
        snapshot = nil
        lastSnapshot = nil
        board = Feed()
        ticketRevisions.removeAll()
        queueRevisions.removeAll()
        pendingDetail.removeAll()
        isWriting = false
        errorMessage = nil
        changeChat(nil, .forYou)
    }

    func selectThread(_ id: String?) {
        guard id != threadID, id == nil || snapshot?.threads.contains(where: { $0.id == id }) == true else { return }
        changeChat(id, .forYou)
        if id != nil { startRefresh(directory: false) }
    }

    func selectAudience(_ value: MobileRequest.Audience) {
        guard threadID == "main", value != audience else { return }
        changeChat(threadID, value)
        startRefresh(directory: false)
    }

    private func changeChat(_ id: String?, _ view: MobileRequest.Audience) {
        cancelRefresh()
        chatID = UUID()
        threadID = id
        audience = view
        history = Feed()
        isLoadingOlder = false
    }

    func run() async {
        let current = sessionID
        while current == sessionID && !Task.isCancelled && !unauthorized {
            let directory = lastDirectory.map { $0.duration(to: .now) >= .seconds(30) } ?? true
            await refresh(directory: directory || projectID == nil)
            do { try await Task.sleep(for: .seconds(isOffline ? 10 : 5)) }
            catch { return }
        }
    }

    func refresh() async { await refresh(directory: true) }

    private func refresh(directory: Bool) async {
        guard !Task.isCancelled, !unauthorized else { return }
        if reader == nil { startRefresh(directory: directory) }
        guard let task = reader else { return }
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func cancelRefresh() {
        reader?.cancel()
        reader = nil
        generation = UUID()
        isRefreshing = false
    }

    private func startRefresh(directory: Bool) {
        guard !isWriting, !unauthorized else { return }
        cancelRefresh()
        isRefreshing = true
        reader = Task { [generation] in
            defer {
                if self.generation == generation {
                    reader = nil
                    isRefreshing = false
                }
            }
            do {
                try Task.checkCancellation()
                if directory {
                    let available = try await client.projects()
                    try Task.checkCancellation()
                    projects = available
                    lastDirectory = .now
                    drafts = drafts.filter { key, _ in available.contains { $0.id == key } }
                    isOffline = false
                    if let projectID, !available.contains(where: { $0.id == projectID }) {
                        changeProject(nil)
                        errorMessage = "This project is no longer available."
                        return
                    }
                }
                guard let projectID else { return }
                let response = try await fetch(request(.snapshot), projectID)
                guard let value = response.snapshot else { throw PhoneClientError.invalidResponse }
                snapshot = value
                lastSnapshot = .now
                isOffline = false
                if let threadID, thread == nil {
                    changeChat(nil, .forYou)
                    drafts[projectID]?[threadID] = nil
                    return
                }
                if threadID != nil {
                    let page = try await fetch(historyRequest(), projectID)
                    guard let rows = page.history else { throw PhoneClientError.invalidResponse }
                    history.update(rows, before: page.before, id: \.id)
                }
                let page = try await fetch(request(.board), projectID)
                guard let rows = page.board else { throw PhoneClientError.invalidResponse }
                board.update(rows, before: page.before, id: \.id)
            } catch {
                if self.generation == generation && !Task.isCancelled { failed(error) }
            }
        }
    }

    private func request(_ action: MobileRequest.Action) -> MobileRequest {
        MobileRequest(id: UUID().uuidString, action: action)
    }

    private func historyRequest(before: String? = nil) -> MobileRequest {
        var query = request(.history)
        query.agentID = threadID
        query.before = before
        if threadID == "main" { query.audience = audience }
        return query
    }

    private func fetch(_ query: MobileRequest, _ project: String) async throws -> MobileResponse {
        try Task.checkCancellation()
        let response = try await client.send(query, projectID: project)
        try Task.checkCancellation()
        guard response.id == query.id else { throw PhoneClientError.invalidResponse }
        guard response.ok else { throw Refusal(message: response.error ?? "Request rejected by the Mac.") }
        return response
    }

    private struct Refusal: Error { let message: String }

    private func failed(_ error: Error, write: Bool = false) {
        if let rejection = error as? Refusal {
            errorMessage = rejection.message
        } else if let failure = error as? PhoneClientError, failure == .unauthorized {
            reset()
            unauthorized = true
        } else if let failure = error as? PhoneClientError, failure == .rejected(403), let projectID {
            projects.removeAll { $0.id == projectID }
            drafts[projectID] = nil
            changeProject(nil)
            errorMessage = "This project is no longer available."
        } else {
            isOffline = true
            errorMessage = write ? "Couldn’t confirm the change. Check the project before trying again." : error.localizedDescription
        }
    }

    func loadOlderMessages() async { await loadOlder(chat: true) }
    func loadOlderPosts() async { await loadOlder(chat: false) }

    private func loadOlder(chat: Bool) async {
        guard !isLoadingOlder, let cursor = chat ? history.before : board.before else { return }
        let context = chatID
        isLoadingOlder = true
        defer { if chatID == context { isLoadingOlder = false } }
        var query = chat ? historyRequest() : request(.board)
        query.before = cursor
        guard let page = await read(query, scopeID: scopeID, chat: context) else { return }
        if chat, cursor == history.before, let rows = page.history {
            history.prepend(rows, before: page.before, id: \.id)
        } else if !chat, cursor == board.before, let rows = page.board {
            board.prepend(rows, before: page.before, id: \.id)
        }
    }

    func quoteSource(_ reply: MobileReply, scopeID: UUID? = nil) async -> MobileMessage? {
        guard threadID != nil else { return nil }
        let page = await read(historyRequest(before: reply.before), scopeID: scopeID, chat: chatID)
        return page?.history?.first { $0.itemID == reply.itemID }
    }

    func queue(for id: String, scopeID: UUID? = nil) async -> MobileResponse? {
        var query = request(.queue)
        query.agentID = id
        guard let page = await read(query, scopeID: scopeID, chat: chatID) else { return nil }
        queueRevisions[id] = page.revision.map { revision in
            (revision, Set((page.queue ?? []).filter(\.editable).map(\.id)))
        }
        return page
    }

    func ticket(_ id: String, scopeID: UUID? = nil) async -> MobileResponse? {
        var query = request(.ticket)
        query.ticketID = id
        guard let page = await read(query, scopeID: scopeID), page.ticket?.id == id else { return nil }
        ticketRevisions[id] = page.ticket?.truncated == false ? page.revision : nil
        return page
    }

    private func read(_ query: MobileRequest, scopeID: UUID?, chat: UUID? = nil) async -> MobileResponse? {
        let context = self.scopeID
        guard let projectID, scopeID == nil || scopeID == context else { return nil }
        let key = query.ticketID.map { "ticket:" + $0 } ?? query.agentID.map { "queue:" + $0 }
        let detail = query.action == .ticket || query.action == .queue ? key : nil
        if let detail { pendingDetail[detail] = query.id }
        defer {
            if let detail, pendingDetail[detail] == query.id { pendingDetail[detail] = nil }
        }
        do {
            let result = try await fetch(query, projectID)
            if let detail, pendingDetail[detail] != query.id { return nil }
            guard context == self.scopeID, chat == nil || chat == chatID else { return nil }
            return result
        } catch {
            if let detail, pendingDetail[detail] != query.id { return nil }
            if context == self.scopeID, chat == nil || chat == chatID, !Task.isCancelled { failed(error) }
            return nil
        }
    }

    @discardableResult
    func perform(_ action: MobileRequest.Action, thread: MobileThread, text: String? = nil,
                 replyingTo: String? = nil, images: [String] = [], approvalID: String? = nil,
                 scopeID: UUID? = nil) async -> Bool {
        var command = request(action)
        command.agentID = thread.id
        command.revision = thread.revision
        command.text = text
        command.replyingTo = replyingTo
        command.images = images.isEmpty ? nil : images
        command.approvalID = approvalID
        return await perform(command, scopeID: scopeID ?? self.scopeID)
    }

    private func accepts(_ command: MobileRequest) -> Bool {
        guard let revision = command.revision, !revision.isEmpty, let snapshot else { return false }
        switch command.action {
        case .snapshot, .history, .board, .ticket, .queue:
            return false
        case .editTicket:
            guard let id = command.ticketID else { return false }
            return snapshot.actions.contains(.editTicket) && ticketRevisions[id] == revision
        case .editQueued, .removeQueued:
            guard let id = command.agentID, let row = command.queueID,
                  let grant = queueRevisions[id], grant.revision == revision,
                  snapshot.threads.first(where: { $0.id == id })?.actions.contains(command.action) == true
            else { return false }
            return grant.editable.contains(row)
        case .pauseProject, .resumeProject, .post, .dm, .dispatch, .createTicket:
            return snapshot.revision == revision && snapshot.actions.contains(command.action)
        default:
            guard let target = snapshot.threads.first(where: { $0.id == command.agentID }),
                  target.revision == revision, target.actions.contains(command.action) else { return false }
            if command.action == .approve || command.action == .decline {
                return snapshot.approvals.contains { $0.id == command.approvalID && $0.agentID == target.id }
            }
            return true
        }
    }

    @discardableResult
    func perform(_ command: MobileRequest, scopeID: UUID) async -> Bool {
        guard !Task.isCancelled, self.scopeID == scopeID, let projectID, !isWriting else { return false }
        guard canWrite, accepts(command) else {
            errorMessage = "This action is no longer available. Refresh and review the latest changes."
            return false
        }
        cancelRefresh()
        isWriting = true
        lastSnapshot = nil
        errorMessage = nil
        if let id = command.ticketID {
            ticketRevisions[id] = nil
            pendingDetail["ticket:" + id] = nil
        }
        if let id = command.agentID {
            queueRevisions[id] = nil
            pendingDetail["queue:" + id] = nil
        }

        // Never replay a mutation after an ambiguous response. Only the
        // subsequent read can re-enable controls with a fresh revision.
        defer {
            if self.scopeID == scopeID {
                isWriting = false
                startRefresh(directory: false)
            }
        }
        do {
            _ = try await fetch(command, projectID)
            return self.scopeID == scopeID
        } catch {
            if self.scopeID == scopeID { failed(error, write: true) }
            return false
        }
    }
}

/// Pages are chronological. Retain older pages only across a known overlap,
/// so a long suspension never presents two disjoint windows as contiguous.
private struct Feed<Row> {
    var rows = [Row]()
    var before: String?
    // An empty filtered head has no row IDs to overlap. Remember its
    // boundary separately as paging moves 'before' toward older rows.
    private var emptyHeadCursor: String?

    mutating func update(_ page: [Row], before cursor: String?, id: KeyPath<Row, String>) {
        if page.isEmpty, let cursor, cursor == emptyHeadCursor { return }
        emptyHeadCursor = page.isEmpty ? cursor : nil
        if cursor != nil, let first = page.first,
           let overlap = rows.firstIndex(where: { $0[keyPath: id] == first[keyPath: id] }) {
            rows.replaceSubrange(overlap..., with: page)
        } else {
            rows = page
            before = cursor
        }
    }

    mutating func prepend(_ page: [Row], before cursor: String?, id: KeyPath<Row, String>) {
        var seen = Set(rows.map { $0[keyPath: id] })
        rows.insert(contentsOf: page.filter { seen.insert($0[keyPath: id]).inserted }, at: 0)
        before = cursor == before ? nil : cursor
    }
}

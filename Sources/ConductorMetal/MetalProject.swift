import ConductorCore
import Foundation

typealias ProjectEngine = MetalProject

/// Keep identity stable for in-flight UI actions. Never acquire a second writer
/// if a daemon attachment fails. The direct path is for isolated fixtures.
final class MetalProject: WidgetHost {
    private enum Backend: Sendable {
        case hosted(ProjectClient)
        case direct(ConductorCore.ProjectEngine)
    }

    private let backend: Backend
    let location: ProjectLocation
    let events: AsyncStream<ProjectEvent>
    private let issue: @MainActor @Sendable (String) -> Void

    var client: ProjectClient? {
        if case .hosted(let client) = backend { return client }
        return nil
    }

    init(client: ProjectClient, issue: @escaping @MainActor @Sendable (String) -> Void) {
        backend = .hosted(client)
        location = client.location
        events = client.events
        self.issue = issue
    }

    init(direct: ConductorCore.ProjectEngine) {
        backend = .direct(direct)
        location = direct.location
        events = direct.events
        issue = { _ in }
    }

    func shutdown() async {
        switch backend {
        case .hosted(let client): client.detach()
        case .direct(let engine): await engine.shutdown()
        }
    }

    func snapshot() async -> ProjectSnapshot {
        switch backend {
        case .hosted(let client):
            do { return try await client.snapshot() }
            catch {
                await issue(error.localizedDescription)
                return ProjectSnapshot(connection: .failed(error.localizedDescription))
            }
        case .direct(let engine): return await engine.snapshot()
        }
    }

    func deleteMessage(_ item: String, in id: String, sequence: Int64, queued: Bool) async throws {
        switch backend {
        case .hosted(let client):
            // The RPC identifies the row by this tuple, ignoring display fields.
            var row = TranscriptItem(id: item, agentID: id, kind: .user, text: "")
            row.sequence = sequence
            try await client.deleteMessage(row, queued: queued)
        case .direct(let engine):
            try await engine.deleteMessage(item, in: id, sequence: sequence, queued: queued)
        }
    }

    func connect() async {
        switch backend {
        case .hosted(let client):
            do { try await client.connect() }
            catch is CancellationError {}
            catch { await issue(error.localizedDescription) }
        case .direct(let engine): await engine.connect()
        }
    }

    func refreshAccount() async throws {
        switch backend {
        case .hosted(let client): try await client.refreshAccount()
        case .direct(let engine): try await engine.refreshAccount()
        }
    }

    func cancelLogin() async throws {
        switch backend {
        case .hosted(let client): try await client.cancelLogin()
        case .direct(let engine): try await engine.cancelLogin()
        }
    }

    func refreshUsage(force: Bool = false) async {
        switch backend {
        case .hosted(let client):
            do { try await client.refreshUsage(force: force) }
            catch is CancellationError {}
            catch { await issue(error.localizedDescription) }
        case .direct(let engine): await engine.refreshUsage(force: force)
        }
    }

    func refreshDailyUsage() async {
        switch backend {
        case .hosted(let client):
            do { try await client.refreshDailyUsage() }
            catch is CancellationError {}
            catch { await issue(error.localizedDescription) }
        case .direct(let engine): await engine.refreshDailyUsage()
        }
    }

    func beginLogin() async throws -> URL {
        switch backend {
        case .hosted(let client): try await client.beginLogin()
        case .direct(let engine): try await engine.beginLogin()
        }
    }

    func startFreshSession(_ id: String, replacing thread: String) async throws {
        switch backend {
        case .hosted(let client): try await client.startFreshSession(id, replacing: thread)
        case .direct(let engine): try await engine.startFreshSession(id, replacing: thread)
        }
    }

    func history(_ agentID: String, before: Int64 = .max, limit: Int = 60,
                        forUserOnly: Bool = false) async throws -> [TranscriptItem] {
        switch backend {
        case .hosted(let client): try await client.history(agentID, before: before, limit: limit, forUserOnly: forUserOnly)
        case .direct(let engine): try await engine.history(agentID, before: before, limit: limit, forUserOnly: forUserOnly)
        }
    }

    func history(_ agentID: String, after: Int64, limit: Int = 60,
                        forUserOnly: Bool = false) async throws -> [TranscriptItem] {
        switch backend {
        case .hosted(let client): try await client.history(agentID, after: after, limit: limit, forUserOnly: forUserOnly)
        case .direct(let engine): try await engine.history(agentID, after: after, limit: limit, forUserOnly: forUserOnly)
        }
    }

    func search(_ text: String, agentID: String? = nil, forUserOnly: Bool = false) async throws -> [TranscriptItem] {
        switch backend {
        case .hosted(let client): try await client.search(text, agentID: agentID, forUserOnly: forUserOnly)
        case .direct(let engine): try await engine.search(text, agentID: agentID, forUserOnly: forUserOnly)
        }
    }

    func installAppWidget() async throws {
        switch backend {
        case .hosted(let client): try await client.installAppWidget()
        case .direct(let engine): try await engine.installAppWidget()
        }
    }

    func beginWidget(_ widget: ProjectWidget) async throws -> UUID {
        switch backend {
        case .hosted(let client): try await client.beginWidget(widget)
        case .direct(let engine): try await engine.beginWidget(widget)
        }
    }

    func endWidget(_ run: UUID) async throws {
        switch backend {
        case .hosted(let client): try await client.endWidget(run)
        case .direct(let engine): await engine.endWidget(run)
        }
    }

    func removeWidget(_ widget: ProjectWidget) async throws {
        switch backend {
        case .hosted(let client): try await client.removeWidget(widget)
        case .direct(let engine): try await engine.removeWidget(widget)
        }
    }

    func widgetCall(_ run: UUID, name: String, args: JSONValue) async throws -> String {
        switch backend {
        case .hosted(let client): try await client.widgetCall(run, name: name, args: args)
        case .direct(let engine): try await engine.widgetCall(run, name: name, args: args)
        }
    }

    func lastUserMessage(in id: String) async throws -> TranscriptItem? {
        switch backend {
        case .hosted(let client): try await client.lastUserMessage(in: id)
        case .direct(let engine): try await engine.lastUserMessage(in: id)
        }
    }

    func replySource(_ itemID: String, in id: String) async throws -> TranscriptItem {
        switch backend {
        case .hosted(let client): try await client.replySource(itemID, in: id)
        case .direct(let engine): try await engine.replySource(itemID, in: id)
        }
    }

    func posts(before: Int64 = .max, limit: Int = 100, query: String = "") async throws -> [BoardPost] {
        switch backend {
        case .hosted(let client): try await client.posts(before: before, limit: limit, query: query)
        case .direct(let engine): try await engine.posts(before: before, limit: limit, query: query)
        }
    }

    func inspect(workspaceID: String?, includeUntrackedContents: Bool = false) async throws -> GitInspection {
        switch backend {
        case .hosted(let client): try await client.inspect(workspaceID: workspaceID, includeUntrackedContents: includeUntrackedContents)
        case .direct(let engine): try await engine.inspect(workspaceID: workspaceID, includeUntrackedContents: includeUntrackedContents)
        }
    }

    func markRead(_ id: String) async {
        switch backend {
        case .hosted(let client):
            do { try await client.markRead(id) }
            catch is CancellationError {}
            catch { await issue(error.localizedDescription) }
        case .direct(let engine): await engine.markRead(id)
        }
    }

    func configure(_ proposed: ProjectSettings, replacing initial: ProjectSettings? = nil) async throws {
        switch backend {
        case .hosted(let client): try await client.configure(proposed, replacing: initial)
        case .direct(let engine): try await engine.configure(proposed, replacing: initial)
        }
    }

    func selectModel(_ model: ModelSelection, for id: String) async throws {
        switch backend {
        case .hosted(let client): try await client.selectModel(model, for: id)
        case .direct(let engine): try await engine.selectModel(model, for: id)
        }
    }

    func refreshTickets() async throws {
        switch backend {
        case .hosted(let client): try await client.refreshTickets()
        case .direct(let engine): try await engine.refreshTickets()
        }
    }

    @discardableResult func saveTickets(_ edits: [Ticket]) async throws -> [Ticket] {
        switch backend {
        case .hosted(let client): try await client.saveTickets(edits)
        case .direct(let engine): try await engine.saveTickets(edits)
        }
    }

    func submit(_ text: String, to id: String = Agent.mainID, files: [URL] = [], steer: Bool = true,
                       replyingTo itemID: String? = nil) async throws {
        switch backend {
        case .hosted(let client): try await client.submit(text, to: id, files: files, steer: steer, replyingTo: itemID)
        case .direct(let engine): try await engine.submit(text, to: id, files: files, steer: steer, replyingTo: itemID)
        }
    }

    func delegate(_ assignment: Assignment) async throws -> Agent {
        switch backend {
        case .hosted(let client): try await client.delegate(assignment)
        case .direct(let engine): try await engine.delegate(assignment)
        }
    }

    func assign(ticketID: String, to id: String, prompt: String = "", from parent: String = Agent.mainID) async throws {
        switch backend {
        case .hosted(let client): try await client.assign(ticketID: ticketID, to: id, prompt: prompt, from: parent)
        case .direct(let engine): try await engine.assign(ticketID: ticketID, to: id, prompt: prompt, from: parent)
        }
    }

    func removeWorkspace(_ id: String) async throws {
        switch backend {
        case .hosted(let client): try await client.removeWorkspace(id)
        case .direct(let engine): try await engine.removeWorkspace(id)
        }
    }

    func editQueued(_ messageID: String, in id: String, original: String, text: String) async throws {
        switch backend {
        case .hosted(let client): try await client.editQueued(messageID, in: id, original: original, text: text)
        case .direct(let engine): try await engine.editQueued(messageID, in: id, original: original, text: text)
        }
    }

    func removeQueued(_ messageID: String, from id: String) async throws {
        switch backend {
        case .hosted(let client): try await client.removeQueued(messageID, from: id)
        case .direct(let engine): try await engine.removeQueued(messageID, from: id)
        }
    }

    func schedule(_ schedule: ProjectSchedule) async throws {
        switch backend {
        case .hosted(let client): try await client.schedule(schedule)
        case .direct(let engine): try await engine.schedule(schedule)
        }
    }

    func removeSchedule(_ id: String) async {
        switch backend {
        case .hosted(let client):
            do { try await client.removeSchedule(id) }
            catch is CancellationError {}
            catch { await issue(error.localizedDescription) }
        case .direct(let engine): await engine.removeSchedule(id)
        }
    }

    @discardableResult func post(_ text: String, tags: [String] = [], recipient: String? = nil) async throws -> BoardPost {
        switch backend {
        case .hosted(let client): try await client.post(text, tags: tags, recipient: recipient)
        case .direct(let engine): try await engine.post(text, tags: tags, recipient: recipient)
        }
    }

    func setProjectPaused(_ paused: Bool) async {
        switch backend {
        case .hosted(let client):
            do { try await client.setProjectPaused(paused) }
            catch is CancellationError {}
            catch { await issue(error.localizedDescription) }
        case .direct(let engine): await engine.setProjectPaused(paused)
        }
    }

    func control(_ id: String, _ command: AgentControl) async throws {
        switch backend {
        case .hosted(let client): try await client.control(id, command)
        case .direct(let engine): try await engine.control(id, command)
        }
    }

    func respond(_ id: JSONValue, result: JSONValue, lifetimeID: UUID) async throws {
        switch backend {
        case .hosted(let client): try await client.respond(id, result: result, lifetimeID: lifetimeID)
        case .direct(let engine): try await engine.respond(id, result: result, lifetimeID: lifetimeID)
        }
    }

    func openSideChat(title: String, context: String = "", parentID: String = Agent.mainID,
                             forUserOnly: Bool = true) async throws -> UUID {
        switch backend {
        case .hosted(let client): try await client.openSideChat(title: title, context: context, parentID: parentID, forUserOnly: forUserOnly)
        case .direct(let engine): try await engine.openSideChat(title: title, context: context, parentID: parentID, forUserOnly: forUserOnly)
        }
    }

    func askAboutCommand(_ approval: PendingApproval, selection: ModelSelection? = nil,
                                forUserOnly: Bool = true) async throws -> UUID {
        switch backend {
        case .hosted(let client): try await client.askAboutCommand(approval, selection: selection, forUserOnly: forUserOnly)
        case .direct(let engine): try await engine.askAboutCommand(approval, selection: selection, forUserOnly: forUserOnly)
        }
    }

    func selectSideChatModel(_ id: UUID, selection: ModelSelection?) async throws {
        switch backend {
        case .hosted(let client): try await client.selectSideChatModel(id, selection: selection)
        case .direct(let engine): try await engine.selectSideChatModel(id, selection: selection)
        }
    }

    func sendSideChat(_ id: UUID, text: String) async throws {
        switch backend {
        case .hosted(let client): try await client.sendSideChat(id, text: text)
        case .direct(let engine): try await engine.sendSideChat(id, text: text)
        }
    }

    func retrySideChat(_ id: UUID) async throws {
        switch backend {
        case .hosted(let client): try await client.retrySideChat(id)
        case .direct(let engine): try await engine.retrySideChat(id)
        }
    }

    func cancelSideChat(_ id: UUID) async {
        switch backend {
        case .hosted(let client):
            do { try await client.cancelSideChat(id) }
            catch is CancellationError {}
            catch { await issue(error.localizedDescription) }
        case .direct(let engine): await engine.cancelSideChat(id)
        }
    }

    func closeSideChat(_ id: UUID) async {
        switch backend {
        case .hosted(let client):
            do { try await client.closeSideChat(id) }
            catch is CancellationError {}
            catch { await issue(error.localizedDescription) }
        case .direct(let engine): await engine.closeSideChat(id)
        }
    }
}

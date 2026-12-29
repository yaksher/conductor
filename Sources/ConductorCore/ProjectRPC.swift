import Foundation

/// Only the host derives a project's journal and worktree locations. Opening
/// another view of an existing project never replaces its saved settings.
struct ProjectOpen: Codable, Sendable {
    let root: URL
    var initialPrompts: PromptLibrary?
    var initialMaxWorkers: Int?
    var initialMaxCoordinators: Int?
    var initialMaxSubagents: Int?
}

struct ProjectCursor: Codable, Sendable {
    let generation: UUID
    let sequence: Int64
}

struct ProjectAttachment: Codable, Sendable {
    let snapshot: ProjectSnapshot
    let cursor: ProjectCursor
}

struct ProjectPoll: Codable, Sendable {
    let projectID: String
    let cursor: ProjectCursor
}

struct ProjectUpdates: Codable, Sendable {
    let cursor: ProjectCursor
    let events: [ProjectEvent]
}

struct ProjectCall: Codable, Sendable {
    let projectID: String
    let generation: UUID
    let request: ProjectRPC
}

/// The desktop API deliberately has no way to shut down a shared engine,
/// supply a provider, open an arbitrary journal, or invoke agent-only tools.
enum ProjectRPC: Codable, Sendable {
    case snapshot, connect, refreshAccount, beginLogin, cancelLogin
    case refreshUsage(force: Bool), refreshDailyUsage
    case startFreshSession(agentID: String, replacing: String)
    case history(agentID: String, before: Int64, limit: Int, forUserOnly: Bool)
    case historyAfter(agentID: String, after: Int64, limit: Int, forUserOnly: Bool)
    case search(text: String, agentID: String?, forUserOnly: Bool)
    case installAppWidget
    case beginWidget(ProjectWidget), endWidget(UUID), removeWidget(ProjectWidget)
    case widgetCall(UUID, String, JSONValue)
    case lastUserMessage(String)
    case deleteMessage(agentID: String, itemID: String, sequence: Int64, queued: Bool)
    case replySource(itemID: String, agentID: String)
    case posts(before: Int64, limit: Int, query: String)
    case inspect(workspaceID: String?, includeUntrackedContents: Bool)
    case markRead(agentID: String)
    case configure(settings: ProjectSettings, replacing: ProjectSettings?)
    case selectModel(model: ModelSelection, agentID: String)
    case refreshTickets, saveTickets([Ticket])
    case submit(text: String, to: String, files: [URL], steer: Bool, replyingTo: String?)
    case delegate(Assignment), delegateRemote(Assignment, machineID: String)
    case assign(ticketID: String, to: String, prompt: String, from: String)
    case editQueued(String, agent: String, original: String, text: String)
    case removeWorkspace(String), removeQueued(messageID: String, from: String)
    case schedule(ProjectSchedule), removeSchedule(String)
    case post(text: String, tags: [String], recipient: String?)
    case setProjectPaused(Bool), control(agentID: String, action: AgentControl)
    case respond(id: JSONValue, result: JSONValue, lifetimeID: UUID)
    case openSideChat(title: String, context: String, parentID: String, forUserOnly: Bool)
    case askAboutCommand(lifetimeID: UUID, selection: ModelSelection?, forUserOnly: Bool)
    case selectSideChatModel(UUID, selection: ModelSelection?)
    case sendSideChat(UUID, text: String), retrySideChat(UUID), cancelSideChat(UUID), closeSideChat(UUID)
    case humanChat(scope: String, request: HumanChatRequest)
    case setHumanChatSharing(scope: String, channelID: String, enabled: Bool, confirmed: Bool)
    case hostMultiplayer(name: String, port: UInt16, loopbackOnly: Bool)
    case joinMultiplayer(invite: String, name: String, host: String?, sshDestination: String?)
    case syncMultiplayer(machineID: String?), resolveMultiplayerSettings(MultiplayerSettingsChoice)
    case disconnectMultiplayer, leaveMultiplayer

    func execute(on engine: ProjectEngine) async throws -> ProjectReply {
        switch self {
        case .snapshot: return .snapshot(await engine.snapshot())
        case .connect: await engine.connect()
        case .refreshAccount: try await engine.refreshAccount()
        case .beginLogin: return .url(try await engine.beginLogin())
        case .cancelLogin: try await engine.cancelLogin()
        case .refreshUsage(let force): await engine.refreshUsage(force: force)
        case .refreshDailyUsage: await engine.refreshDailyUsage()
        case let .startFreshSession(id, thread): try await engine.startFreshSession(id, replacing: thread)
        case let .history(id, before, limit, filtered):
            return .items(try await engine.history(id, before: before, limit: limit, forUserOnly: filtered))
        case let .historyAfter(id, after, limit, filtered):
            return .items(try await engine.history(id, after: after, limit: limit, forUserOnly: filtered))
        case let .search(text, id, filtered):
            return .items(try await engine.search(text, agentID: id, forUserOnly: filtered))
        case .installAppWidget: try await engine.installAppWidget()
        case let .beginWidget(widget): return .widgetRun(try await engine.beginWidget(widget))
        case let .endWidget(run): await engine.endWidget(run)
        case let .widgetCall(run, name, args):
            return .widgetOutput(try await engine.widgetCall(run, name: name, args: args))
        case let .removeWidget(widget): try await engine.removeWidget(widget)
        case let .lastUserMessage(id): return .items(try await engine.lastUserMessage(in: id).map { [$0] } ?? [])
        case let .deleteMessage(id, item, sequence, queued):
            try await engine.deleteMessage(item, in: id, sequence: sequence, queued: queued)
        case let .replySource(item, id): return .item(try await engine.replySource(item, in: id))
        case let .posts(before, limit, query):
            try ProjectJournal.checkPageSize(limit)
            return .posts(try await engine.posts(before: before, limit: limit, query: query))
        case let .inspect(id, includeNew):
            return .inspection(try await engine.inspect(workspaceID: id, includeUntrackedContents: includeNew))
        case .markRead(let id): await engine.markRead(id)
        case let .configure(settings, initial): try await engine.configure(settings, replacing: initial)
        case let .selectModel(model, id): try await engine.selectModel(model, for: id)
        case .refreshTickets: try await engine.refreshTickets()
        case .saveTickets(let edits): return .tickets(try await engine.saveTickets(edits))
        case let .submit(text, id, files, steer, reply):
            try await engine.submit(text, to: id, files: files, steer: steer, replyingTo: reply)
        case .delegate(let assignment): return .agent(try await engine.delegate(assignment))
        case let .delegateRemote(assignment, machine):
            return .remoteAgent(try await engine.delegate(assignment, machineID: machine))
        case let .assign(ticket, id, prompt, parent):
            try await engine.assign(ticketID: ticket, to: id, prompt: prompt, from: parent)
        case .removeWorkspace(let id): try await engine.removeWorkspace(id)
        case let .editQueued(message, id, original, text):
            try await engine.editQueued(message, in: id, original: original, text: text)
        case let .removeQueued(message, id): try await engine.removeQueued(message, from: id)
        case .schedule(let schedule): try await engine.schedule(schedule)
        case .removeSchedule(let id): await engine.removeSchedule(id)
        case let .post(text, tags, recipient): return .post(try await engine.post(text, tags: tags, recipient: recipient))
        case .setProjectPaused(let paused): await engine.setProjectPaused(paused)
        case let .control(id, action): try await engine.control(id, action)
        case let .respond(id, result, lifetime): try await engine.respond(id, result: result, lifetimeID: lifetime)
        case let .openSideChat(title, context, parent, filtered):
            return .chat(try await engine.openSideChat(title: title, context: context, parentID: parent, forUserOnly: filtered))
        case let .askAboutCommand(lifetime, selection, filtered):
            guard let pending = await engine.approvals.first(where: { $0.lifetimeID == lifetime }) else {
                throw CancellationError()
            }
            return .chat(try await engine.askAboutCommand(pending, selection: selection, forUserOnly: filtered))
        case let .selectSideChatModel(id, selection): try await engine.selectSideChatModel(id, selection: selection)
        case let .sendSideChat(id, text): try await engine.sendSideChat(id, text: text)
        case .retrySideChat(let id): try await engine.retrySideChat(id)
        case .cancelSideChat(let id): await engine.cancelSideChat(id)
        case .closeSideChat(let id): await engine.closeSideChat(id)
        case let .humanChat(scope, request):
            return .humanChat(try await request.execute(on: engine, scope: scope))
        case let .setHumanChatSharing(scope, channel, enabled, confirmed):
            return .humanChat(.channel(try await engine.setHumanChatSharing(
                scope: scope, channelID: channel, enabled: enabled, confirmed: confirmed)))
        case let .hostMultiplayer(name, port, loopback):
            try await engine.hostMultiplayer(name: name, port: port, loopbackOnly: loopback)
        case let .joinMultiplayer(invite, name, host, ssh):
            try await engine.joinMultiplayer(invite: invite, name: name, host: host, sshDestination: ssh)
        case .syncMultiplayer(let id): try await engine.syncMultiplayer(machineID: id)
        case .resolveMultiplayerSettings(let choice): try await engine.resolveMultiplayerSettings(choice)
        case .disconnectMultiplayer: await engine.disconnectMultiplayer()
        case .leaveMultiplayer: await engine.leaveMultiplayer()
        }
        return .ok
    }
}

enum ProjectReply: Codable, Sendable {
    case ok
    case widgetRun(UUID), widgetOutput(String)
    case humanChat(HumanChatResponse)
    case snapshot(ProjectSnapshot), url(URL)
    case items([TranscriptItem]), item(TranscriptItem), posts([BoardPost]), post(BoardPost)
    case inspection(GitInspection), tickets([Ticket]), agent(Agent), remoteAgent(MultiplayerAgent), chat(UUID)
}

import Foundation
import os

/// A view of a hosted project. Closing the view only stops its event reader.
public final class ProjectClient: Sendable {
    public let location: ProjectLocation
    public let initialSnapshot: ProjectSnapshot
    public let events: AsyncStream<ProjectEvent>
    private let stop: @Sendable () -> Void
    private let invoke: @Sendable (ProjectRPC) async throws -> ProjectReply
    private let pending = OSAllocatedUnfairLock(initialState: 0)

    /// A quit check can run while the host is processing an action, before
    /// its effects are visible in any project snapshot.
    public var hasPendingActivity: Bool { pending.withLock { $0 > 0 } }

    init(location: ProjectLocation, initialSnapshot: ProjectSnapshot, events: AsyncStream<ProjectEvent>,
         stop: @escaping @Sendable () -> Void = {},
         dispatch: @escaping @Sendable (ProjectRPC) async throws -> ProjectReply) {
        self.location = location
        self.initialSnapshot = initialSnapshot
        self.events = events
        self.stop = stop
        self.invoke = dispatch
    }

    public static func open(_ location: ProjectLocation, initialPrompts: PromptLibrary = .defaults,
                            initialMaxWorkers: Int = ProjectSettings.defaultMaxWorkers,
                            initialMaxCoordinators: Int = ProjectSettings.defaultMaxCoordinators,
                            initialMaxSubagents: Int = ProjectSettings.defaultMaxSubagents) async throws -> ProjectClient {
        guard location == ProjectLocation(root: location.root) else {
            throw ConductorError("The project host requires the default storage location.")
        }
        let request = ProjectOpen(root: location.root, initialPrompts: initialPrompts,
                                  initialMaxWorkers: initialMaxWorkers, initialMaxCoordinators: initialMaxCoordinators, initialMaxSubagents: initialMaxSubagents)
        return try await attach(location, request: request, transport: .daemon)
    }

    static func attach(_ location: ProjectLocation, request: ProjectOpen,
                       transport: ProjectTransport) async throws -> ProjectClient {
        let initial = try await transport.open(request)
        try Task.checkCancellation()
        let session = ProjectSubscription(projectID: location.id, request: request,
                                          transport: transport, cursor: initial.cursor)
        let (events, output) = AsyncStream<ProjectEvent>.makeStream(bufferingPolicy: .bufferingNewest(64))
        let reader = Task { await session.listen(output) }
        output.onTermination = { _ in reader.cancel() }
        return ProjectClient(location: location, initialSnapshot: initial.snapshot, events: events,
                             stop: { reader.cancel(); output.finish() }) { request in
            guard !reader.isCancelled else { throw CancellationError() }
            return try await session.call(request)
        }
    }

    public func detach() { stop() }
    deinit { stop() }

    private static let invalidReply = ConductorError("Unexpected response from the project host.")

    private func dispatch(_ request: ProjectRPC) async throws -> ProjectReply {
        switch request {
        case .humanChat(_, .directory), .humanChat(_, .messages),
             .snapshot, .history, .historyAfter, .search, .lastUserMessage, .replySource, .posts, .inspect,
             .markRead, .refreshUsage, .refreshDailyUsage:
            return try await invoke(request)
        default:
            pending.withLock { $0 += 1 }
            defer { pending.withLock { $0 -= 1 } }
            return try await invoke(request)
        }
    }

    private func perform(_ request: ProjectRPC) async throws {
        guard case .ok = try await dispatch(request) else { throw Self.invalidReply }
    }

    public func snapshot() async throws -> ProjectSnapshot {
        guard case .snapshot(let snapshot) = try await dispatch(.snapshot) else { throw Self.invalidReply }
        return snapshot
    }

    public func connect() async throws { try await perform(.connect) }
    public func refreshAccount() async throws { try await perform(.refreshAccount) }
    public func cancelLogin() async throws { try await perform(.cancelLogin) }
    public func refreshUsage(force: Bool = false) async throws { try await perform(.refreshUsage(force: force)) }
    public func refreshDailyUsage() async throws { try await perform(.refreshDailyUsage) }

    public func beginLogin() async throws -> URL {
        guard case .url(let url) = try await dispatch(.beginLogin) else { throw Self.invalidReply }
        return url
    }

    public func startFreshSession(_ id: String, replacing thread: String) async throws {
        try await perform(.startFreshSession(agentID: id, replacing: thread))
    }

    /// The nearest rows strictly before the sequence, oldest first.
    public func history(_ agentID: String, before: Int64 = .max, limit: Int = 60,
                        forUserOnly: Bool = false) async throws -> [TranscriptItem] {
        try await transcript(.history(agentID: agentID, before: before, limit: limit, forUserOnly: forUserOnly))
    }

    /// The nearest rows strictly after the sequence, oldest first. Pass the
    /// last returned sequence unchanged to continue towards the live edge.
    public func history(_ agentID: String, after: Int64, limit: Int = 60,
                        forUserOnly: Bool = false) async throws -> [TranscriptItem] {
        try await transcript(.historyAfter(agentID: agentID, after: after, limit: limit, forUserOnly: forUserOnly))
    }

    public func search(_ text: String, agentID: String? = nil, forUserOnly: Bool = false) async throws -> [TranscriptItem] {
        try await transcript(.search(text: text, agentID: agentID, forUserOnly: forUserOnly))
    }

    private func transcript(_ request: ProjectRPC) async throws -> [TranscriptItem] {
        guard case .items(let items) = try await dispatch(request) else { throw Self.invalidReply }
        return items
    }

    package func installAppWidget() async throws { try await perform(.installAppWidget) }

    package func beginWidget(_ widget: ProjectWidget) async throws -> UUID {
        guard case .widgetRun(let run) = try await dispatch(.beginWidget(widget)) else { throw Self.invalidReply }
        return run
    }

    package func endWidget(_ run: UUID) async throws { try await perform(.endWidget(run)) }
    package func removeWidget(_ widget: ProjectWidget) async throws { try await perform(.removeWidget(widget)) }

    package func widgetCall(_ run: UUID, name: String, args: JSONValue) async throws -> String {
        guard case .widgetOutput(let result) = try await dispatch(.widgetCall(run, name, args)) else { throw Self.invalidReply }
        return result
    }

    public func lastUserMessage(in id: String) async throws -> TranscriptItem? {
        try await transcript(.lastUserMessage(id)).first
    }

    public func deleteMessage(_ row: TranscriptItem, queued: Bool) async throws {
        try await perform(.deleteMessage(agentID: row.agentID, itemID: row.id, sequence: row.sequence, queued: queued))
    }

    public func replySource(_ itemID: String, in id: String) async throws -> TranscriptItem {
        guard case .item(let item) = try await dispatch(.replySource(itemID: itemID, agentID: id)) else {
            throw Self.invalidReply
        }
        return item
    }

    public func posts(before: Int64 = .max, limit: Int = 100, query: String = "") async throws -> [BoardPost] {
        guard case .posts(let posts) = try await dispatch(.posts(before: before, limit: limit, query: query)) else {
            throw Self.invalidReply
        }
        return posts
    }

    public func inspect(workspaceID: String?, includeUntrackedContents: Bool = false) async throws -> GitInspection {
        let request = ProjectRPC.inspect(workspaceID: workspaceID, includeUntrackedContents: includeUntrackedContents)
        guard case .inspection(let inspection) = try await dispatch(request) else { throw Self.invalidReply }
        return inspection
    }

    public func markRead(_ id: String) async throws { try await perform(.markRead(agentID: id)) }

    public func configure(_ proposed: ProjectSettings, replacing initial: ProjectSettings? = nil) async throws {
        try await perform(.configure(settings: proposed, replacing: initial))
    }

    public func selectModel(_ model: ModelSelection, for id: String) async throws {
        try await perform(.selectModel(model: model, agentID: id))
    }

    public func refreshTickets() async throws { try await perform(.refreshTickets) }

    @discardableResult public func saveTickets(_ edits: [Ticket]) async throws -> [Ticket] {
        guard case .tickets(let tickets) = try await dispatch(.saveTickets(edits)) else { throw Self.invalidReply }
        return tickets
    }

    public func submit(_ text: String, to id: String = Agent.mainID, files: [URL] = [], steer: Bool = true,
                       replyingTo itemID: String? = nil) async throws {
        try await perform(.submit(text: text, to: id, files: files, steer: steer, replyingTo: itemID))
    }

    public func delegate(_ assignment: Assignment) async throws -> Agent {
        guard case .agent(let agent) = try await dispatch(.delegate(assignment)) else { throw Self.invalidReply }
        return agent
    }

    public func delegate(_ assignment: Assignment, machineID: String) async throws -> MultiplayerAgent {
        guard case .remoteAgent(let agent) = try await dispatch(.delegateRemote(assignment, machineID: machineID)) else {
            throw Self.invalidReply
        }
        return agent
    }

    public func assign(ticketID: String, to id: String, prompt: String = "", from parent: String = Agent.mainID) async throws {
        try await perform(.assign(ticketID: ticketID, to: id, prompt: prompt, from: parent))
    }

    public func removeWorkspace(_ id: String) async throws { try await perform(.removeWorkspace(id)) }
    public func editQueued(_ messageID: String, in id: String, original: String, text: String) async throws {
        try await perform(.editQueued(messageID, agent: id, original: original, text: text))
    }

    public func removeQueued(_ messageID: String, from id: String) async throws {
        try await perform(.removeQueued(messageID: messageID, from: id))
    }

    public func schedule(_ schedule: ProjectSchedule) async throws { try await perform(.schedule(schedule)) }
    public func removeSchedule(_ id: String) async throws { try await perform(.removeSchedule(id)) }

    @discardableResult public func post(_ text: String, tags: [String] = [], recipient: String? = nil) async throws -> BoardPost {
        guard case .post(let post) = try await dispatch(.post(text: text, tags: tags, recipient: recipient)) else {
            throw Self.invalidReply
        }
        return post
    }

    public func setProjectPaused(_ paused: Bool) async throws { try await perform(.setProjectPaused(paused)) }

    public func control(_ id: String, _ command: AgentControl) async throws {
        try await perform(.control(agentID: id, action: command))
    }

    public func respond(_ id: JSONValue, result: JSONValue, lifetimeID: UUID) async throws {
        try await perform(.respond(id: id, result: result, lifetimeID: lifetimeID))
    }

    public func openSideChat(title: String, context: String = "", parentID: String = Agent.mainID,
                             forUserOnly: Bool = true) async throws -> UUID {
        let request = ProjectRPC.openSideChat(title: title, context: context, parentID: parentID, forUserOnly: forUserOnly)
        guard case .chat(let id) = try await dispatch(request) else { throw Self.invalidReply }
        return id
    }

    public func askAboutCommand(_ approval: PendingApproval, selection: ModelSelection? = nil,
                                forUserOnly: Bool = true) async throws -> UUID {
        let request = ProjectRPC.askAboutCommand(lifetimeID: approval.lifetimeID, selection: selection, forUserOnly: forUserOnly)
        guard case .chat(let id) = try await dispatch(request) else { throw Self.invalidReply }
        return id
    }

    public func selectSideChatModel(_ id: UUID, selection: ModelSelection?) async throws {
        try await perform(.selectSideChatModel(id, selection: selection))
    }

    public func sendSideChat(_ id: UUID, text: String) async throws { try await perform(.sendSideChat(id, text: text)) }
    public func retrySideChat(_ id: UUID) async throws { try await perform(.retrySideChat(id)) }
    public func cancelSideChat(_ id: UUID) async throws { try await perform(.cancelSideChat(id)) }
    public func closeSideChat(_ id: UUID) async throws { try await perform(.closeSideChat(id)) }

    /// Pages belong to the requesting view. On resync, read the new scope
    /// from the snapshot and reload visible pages even if the revision matches.
    public func humanChatDirectory(scope: String) async throws -> HumanChatDirectory {
        guard case .humanChat(.directory(let value)) = try await dispatch(.humanChat(scope: scope, request: .directory))
        else { throw Self.invalidReply }
        return value
    }

    public func humanChatMessages(scope: String, channelID: String, before: Int64 = .max,
                                  limit: Int = 50) async throws -> [HumanChatMessage] {
        let request = HumanChatRequest.messages(channelID: channelID, before: before, limit: limit)
        guard case .humanChat(.messages(let value)) = try await dispatch(.humanChat(scope: scope, request: request))
        else { throw Self.invalidReply }
        return value
    }

    public func createHumanChatChannel(scope: String, name: String) async throws -> HumanChatChannel {
        let command = ProjectRPC.humanChat(scope: scope, request: .create(name: name))
        guard case .humanChat(.channel(let value)) = try await dispatch(command) else { throw Self.invalidReply }
        return value
    }

    public func sendHumanChatMessage(scope: String, channelID: String, text: String,
                                     id: UUID = UUID()) async throws -> HumanChatMessage {
        let request = HumanChatRequest.send(channelID: channelID, text: text, id: id)
        guard case .humanChat(.message(let value)) = try await dispatch(.humanChat(scope: scope, request: request))
        else { throw Self.invalidReply }
        return value
    }

    public func setHumanChatSharing(scope: String, channelID: String, enabled: Bool,
                                    confirmed: Bool) async throws -> HumanChatChannel {
        let command = ProjectRPC.setHumanChatSharing(scope: scope, channelID: channelID,
                                                     enabled: enabled, confirmed: confirmed)
        guard case .humanChat(.channel(let value)) = try await dispatch(command) else { throw Self.invalidReply }
        return value
    }

    public func hostMultiplayer(name: String, port: UInt16 = 0, loopbackOnly: Bool = false) async throws {
        try await perform(.hostMultiplayer(name: name, port: port, loopbackOnly: loopbackOnly))
    }

    public func joinMultiplayer(invite: String, name: String, host: String? = nil, sshDestination: String? = nil) async throws {
        try await perform(.joinMultiplayer(invite: invite, name: name, host: host, sshDestination: sshDestination))
    }

    public func syncMultiplayer(machineID: String? = nil) async throws {
        try await perform(.syncMultiplayer(machineID: machineID))
    }

    public func resolveMultiplayerSettings(_ choice: MultiplayerSettingsChoice) async throws {
        try await perform(.resolveMultiplayerSettings(choice))
    }

    public func disconnectMultiplayer() async throws { try await perform(.disconnectMultiplayer) }
    public func leaveMultiplayer() async throws { try await perform(.leaveMultiplayer) }
}

struct ProjectTransport: Sendable {
    let open: @Sendable (ProjectOpen) async throws -> ProjectAttachment
    let call: @Sendable (ProjectCall) async throws -> ProjectReply
    let poll: @Sendable (ProjectPoll) async throws -> ProjectUpdates

    static let daemon = ProjectTransport(
        open: { try await DaemonRPC.call(.host, "project.open", $0) },
        call: { try await DaemonRPC.call(.host, "project.call", $0) },
        poll: { try await DaemonRPC.call(.host, "project.events", $0) }
    )
}

private actor ProjectSubscription {
    let projectID: String
    let request: ProjectOpen
    let transport: ProjectTransport
    private var cursor: ProjectCursor
    private var wantsConnection = false

    init(projectID: String, request: ProjectOpen, transport: ProjectTransport, cursor: ProjectCursor) {
        self.projectID = projectID
        self.request = request
        self.transport = transport
        self.cursor = cursor
    }

    func call(_ request: ProjectRPC) async throws -> ProjectReply {
        if case .connect = request { wantsConnection = true }
        // Capture the generation once. Never resubmit an uncertain command,
        // even if the host is replaced while it is in flight.
        return try await transport.call(.init(projectID: projectID, generation: cursor.generation, request: request))
    }

    func listen(_ output: AsyncStream<ProjectEvent>.Continuation) async {
        defer { output.finish() }
        var reattach = false
        var reconnecting = false
        var delay: Duration = .milliseconds(250)
        while !Task.isCancelled {
            do {
                if reattach {
                    let fresh = try await transport.open(request)
                    try Task.checkCancellation()
                    cursor = fresh.cursor
                    output.yield(.resync(fresh.snapshot))
                    reconnecting = false
                    if wantsConnection && fresh.snapshot.connection == .offline {
                        _ = try await call(.connect)
                    }
                    reattach = false
                }
                let updates = try await transport.poll(.init(projectID: projectID, cursor: cursor))
                try Task.checkCancellation()
                cursor = updates.cursor
                delay = .milliseconds(250)
                // If the UI itself fell behind, use the same recovery path as
                // a gap in host replay. The newest event always fits.
                for event in updates.events {
                    if case .dropped = output.yield(event) { reattach = true; break }
                }
            } catch {
                guard !Task.isCancelled else { return }
                reattach = true
                if !reconnecting { output.yield(.reconnecting); reconnecting = true }
                try? await Task.sleep(for: delay)
                delay = min(.seconds(5), delay * 2)
            }
        }
    }
}

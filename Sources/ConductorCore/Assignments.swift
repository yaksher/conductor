import Foundation

public struct Assignment: Codable, Sendable {
    public var name: String
    public var prompt: String
    public var role: AgentRole
    public var parentID: String
    public var workspaceID: String?
    public var ticketID: String?
    public var model: ModelSelection

    public init(name: String, prompt: String, role: AgentRole = .worker, parentID: String = Agent.mainID,
                workspaceID: String? = nil, ticketID: String? = nil, model: ModelSelection = .init()) {
        self.name = name
        self.prompt = prompt
        self.role = role
        self.parentID = parentID
        self.workspaceID = workspaceID
        self.ticketID = ticketID
        self.model = model
    }
}

extension ProjectEngine {
    public func configure(_ proposed: ProjectSettings, replacing initial: ProjectSettings? = nil) throws {
        try writable()
        var settings = proposed
        let current = state.settings
        // An agent may append memory while the user is editing prompts. Merge
        // on the dispatcher, in the same isolation domain as the write.
        if var observed = initial, observed != current {
            let previous = observed.memory
            observed.memory = current.memory
            guard observed == current, current.memory.hasPrefix(previous) else {
                throw ConductorError("Project settings changed while you were editing. Reopen settings to see the latest values.")
            }
            let added = current.memory.dropFirst(previous.count)
            if !added.isEmpty, !settings.memory.isEmpty, !added.hasPrefix("\n") { settings.memory += "\n" }
            settings.memory += added
        }
        if let target = settings.workerStopRecipient, target != current.workerStopRecipient {
            guard let lead = state.agents[target], lead.role == .coordinator,
                  !lead.retired, state.isCurrentMember(lead) else {
                throw ConductorError("Choose a coordinator in this project.")
            }
        }
        try settings.validateLimits()
        guard settings.instructions.utf8.count <= 32_768, settings.memory.utf8.count <= 65_536 else {
            throw ConductorError("Instructions can contain up to 32 KiB and project memory up to 64 KiB.")
        }
        try settings.prompts.validate(standingInstructions: settings.instructions)
        guard settings.sharedFiles.allSatisfy({ path in
            let file = location.root.appendingPathComponent(path).standardizedFileURL.resolvingSymlinksInPath()
            return !path.hasPrefix("/") && file.path.hasPrefix(location.root.path + "/")
        }) else { throw ConductorError("Shared files must be inside the project.") }
        let updated = ModelCatalog(catalog.available, settings: settings)
        guard updated.all.isEmpty || !updated.enabled.isEmpty else {
            throw ConductorError("Enable at least one model in Project Settings.")
        }
        if settings.defaultWorker != current.defaultWorker { try updated.validate(settings.defaultWorker) }
        if settings.defaultSubagent != current.defaultSubagent { try updated.validate(settings.defaultSubagent) }
        var next = state
        next.settings = settings
        next.reconcileModels(updated)
        do { try journal.save(next) }
        catch {
            failStorage(error)
            throw error
        }
        state = next
        catalog = updated
        publish()
        pump()
    }

    public func selectModel(_ model: ModelSelection, for id: String) throws {
        try writable()
        guard state.agents[id] != nil else { throw ConductorError("No such agent.") }
        try catalog.validate(model)
        state.agents[id]?.model = model
        checkpoint()
    }

    public func refreshTickets() throws {
        try writable()
        guard !isClient else { return }
        let result = try ticketStore.load()
        if result != tickets {
            tickets = result
            ticketByID = Dictionary(uniqueKeysWithValues: result.map { ($0.id, $0) })
            reconcileTicketQueues()
            publish()
            pump()
        }
    }

    @discardableResult public func saveTickets(_ edits: [Ticket]) throws -> [Ticket] {
        try writable()
        let saved = try saveTasks(edits)
        reconcileTicketQueues()
        publish()
        pump()
        return saved
    }

    @discardableResult func saveTasks(_ edits: [Ticket]) throws -> [Ticket] {
        guard !isClient else { throw ConductorError("The hosting conductor owns the project tickets.") }
        let saved = try ticketStore.saveBatch(edits)
        for ticket in saved { ticketByID[ticket.id] = ticket }
        tickets = ticketByID.values.sorted { $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt < $1.createdAt }
        return saved
    }

    /// Ticket edits can also come from Git. Keep blocked work in the queue but
    /// retire obsolete requests before a future resume can run them.
    func reconcileTicketQueues() {
        if !isClient, let jobs = state.remoteJobs {
            for job in jobs.values {
                guard let key = job.ticket else { continue }
                if ticketByID[key]?.status == .cancelled || ticketByID[key]?.assignee != job.agent {
                    do { try endRemoteReservation(job, reason: "The host cancelled or reassigned the ticket.") }
                    catch { issue(error.localizedDescription) }
                }
            }
        }
        for agent in state.agents.values where !agent.retired && mayRun(agent) {
            for message in agent.queue {
                guard let id = message.ticketID else { continue }
                if let ticket = ticketByID[id], ticket.assignee == agent.id,
                   ![.cancelled, .done].contains(ticket.status) { continue }
                dropQueued(message, from: agent.id, reason: "Ticket \(id) was closed or reassigned")
            }
            if let id = agent.assignment?.ticketID,
               ticketByID[id]?.status == .cancelled || (agent.multiplayerJob != nil && ticketByID[id]?.assignee != agent.id),
               agent.run != nil {
                state.agents[agent.id]?.run?.discardOnInterrupt = true
                requestInterrupt(agent.id)
            }
        }
    }

    public func submit(_ text: String, to id: String = Agent.mainID, files: [URL] = [], steer: Bool = true,
                       replyingTo itemID: String? = nil) throws {
        try writable()
        guard let agent = state.agents[id], !agent.retired, mayRun(agent) else { throw ConductorError("This agent is unavailable.") }
        guard !text.trimmed.isEmpty || !files.isEmpty else { throw ConductorError("Enter a message.") }
        guard text.utf8.count <= 512 * 1024 else { throw ConductorError("Attach larger inputs as files.") }
        var message = DispatchMessage(text.trimmed, origin: .user, files: files, steer: steer && agent.run != nil)
        if let itemID {
            let source = try replySource(itemID, in: id)
            message.reply = ReplyReference(source, in: agent)
        }
        try enqueue(message, to: id)
    }

    @discardableResult func enqueue(_ message: DispatchMessage, to id: String, post: BoardPost? = nil,
                                    fullResult: String? = nil, showInChat: Bool = true,
                                    copies: [(String, DispatchMessage)] = []) throws -> BoardPost? {
        guard let agent = state.agents[id], !agent.retired else { throw ConductorError("Sender or recipient is unavailable.") }
        if let workspace = agent.workspaceID, blockedWorkspaces.contains(workspace) {
            throw ConductorError("This worktree is being removed.")
        }
        let sender = message.from.flatMap { state.agents[$0] ?? multiplayer.status.agent($0)?.agent }
        var message = message
        if sender != nil || message.origin == .direct {
            message.author = message.author ?? MessageAuthor(sender)
            message.tags = post?.tags
        }
        if message.origin == .assignment, message.parentAssignmentID == nil { message.parentAssignmentID = sender?.assignment?.id }
        let kind: TranscriptItem.Kind = switch message.origin {
        case .user: .user
        case .direct, .conductor: .direct
        case .reportContext: throw ConductorError("Report context cannot start a turn.")
        case .result: .result
        case .assignment, .schedule: .assignment
        case .continuation, .capacity: .notice
        }
        var item = TranscriptItem(id: message.id, agentID: id, kind: kind, text: fullResult ?? message.text, detail: sender?.path)
        item.audience = message.origin == .conductor ? .conductor : (message.isForUser ? .user : .coordination)
        item.files = message.files
        item.reply = message.reply
        item.linkedAgent = sender?.id
        item.author = message.author
        item.tags = message.tags
        if message.origin == .result { item.producingModel = sender?.actualModel ?? sender?.model.model }
        // Queue all routed copies and their transcript rows in one journal transaction.
        let originals = copies.compactMap { state.agents[$0.0] }
        let extraItems = copies.map { target, copy -> TranscriptItem in
            var copy = copy
            copy.author = message.author
            state.agents[target]?.queue.append(copy)
            state.agents[target]?.lastActivity = Date()
            if target != Agent.mainID { state.agents[target]?.hasUnread = true }
            var row = TranscriptItem(id: copy.id, agentID: target, kind: .result, text: copy.text, detail: sender?.path)
            row.audience = .coordination
            row.linkedAgent = item.linkedAgent
            row.author = item.author
            row.producingModel = item.producingModel
            return row
        }
        state.agents[id]?.queue.append(message)
        state.agents[id]?.lastActivity = Date()
        if message.origin != .user, id != Agent.mainID || item.isForUser {
            state.agents[id]?.hasUnread = true
        }
        do {
            let (saved, added) = try journal.transaction {
                try journal.save(state)
                return (try (showInChat ? [item] + extraItems : extraItems).map { try journal.put($0) }, try post.map { try journal.post($0, session: state.participation?.key) })
            }
            if !saved.isEmpty { emit(.items(saved)) }
            if let added { emit(.post(added)) }
            publish()
            pump()
            return added
        } catch {
            state.agents[id] = agent
            for original in originals { state.agents[original.id] = original }
            failStorage(error)
            throw error
        }
    }


    public func delegate(_ assignment: Assignment) async throws -> Agent {
        try await delegate(assignment, originatingRun: nil)
    }

    func delegate(_ assignment: Assignment, originatingRun: String?, incoming: MultiplayerJob? = nil,
                  validateRegistration: (@Sendable (isolated ProjectEngine) throws -> Void)? = nil) async throws -> Agent {
        try writable()
        let session = state.participation?.key
        let generation = multiplayer.generation
        let source = incoming == nil ? state.agents[assignment.parentID] : multiplayer.status.agent(assignment.parentID)?.agent
        guard let parent = source, !parent.retired, incoming != nil || mayRun(parent) else {
            throw ConductorError("The parent agent is unavailable.")
        }
        let name = assignment.name.trimmed
        guard !name.isEmpty, name.count <= 100, !name.contains(where: \.isNewline) else {
            throw ConductorError("Use a single-line thread name up to 100 characters.")
        }
        guard assignment.prompt.utf8.count <= 256 * 1024 else { throw ConductorError("Shorten the assignment.") }
        guard (parent.role.isCoordinator && [.coordinator, .worker].contains(assignment.role))
                || (parent.role.canSpawnSubagents && assignment.role == .subagent) else {
            throw ConductorError("Only the conductor and workers can spawn one-shot subagents.")
        }
        guard assignment.role != .subagent || !assignment.prompt.trimmed.isEmpty else {
            throw ConductorError("Give the subagent a finite task.")
        }
        guard assignment.role != .subagent || assignment.ticketID == nil else {
            throw ConductorError("Assign tickets to workers or coordinators. Give a subagent its task in the prompt.")
        }
        let model = try state.settings.launchSelection(assignment.model, for: assignment.role, catalog: catalog)
        let id = incoming?.agent ?? ((session == nil ? "" : multiplayer.status.machineID + "-") + uniqueID(assignment.role.rawValue))
        let base = incoming == nil ? nil : multiplayer.status.base
        var workspace: Workspace?
        var newTree = false
        if assignment.role == .worker {
            if let workspaceID = assignment.workspaceID {
                guard !blockedWorkspaces.contains(workspaceID),
                      let shared = state.workspaces.first(where: { $0.id == workspaceID }) else {
                    throw ConductorError("Select an existing worktree to share.")
                }
                workspace = shared
            } else {
                let workspaceID = uniqueID("wt")
                let git = try await Task.detached(priority: .userInitiated) { [worktrees] in
                    if let base { return try worktrees.create(id: workspaceID, title: name, base: base) }
                    return try worktrees.create(id: workspaceID, title: name)
                }.value
                workspace = Workspace(id: workspaceID, name: name, git: git)
                newTree = true
            }
        } else if assignment.role == .subagent, parent.role == .worker {
            guard let owned = state.workspace(for: parent), !blockedWorkspaces.contains(owned.id) else {
                throw ConductorError("A subagent needs its parent's worktree.")
            }
            workspace = owned
        } else if assignment.role == .subagent, let workspaceID = assignment.workspaceID {
            guard !blockedWorkspaces.contains(workspaceID),
                  let shared = state.workspaces.first(where: { $0.id == workspaceID }) else {
                throw ConductorError("Choose an available checkout for the subagent to inspect.")
            }
            workspace = shared
        }
        let treePath = assignment.role == .worker ? workspace.map { "/\($0.id)" } ?? "" : ""
        let path = parent.path + treePath + "/" + (name.slug.isEmpty ? assignment.role.rawValue : name.slug) + "-" + id.suffix(5)
        var worker = Agent(id: id, name: name, path: path, role: assignment.role, parentID: parent.id,
                           workspaceID: workspace?.id, model: model)
        if let session {
            worker.multiplayerSession = session
            worker.multiplayerJob = incoming
            worker.path = "/main/" + multiplayer.status.machineID + "/" + id
        }
        do {
            // Git creation yields the engine. Recheck the caller's authority
            // before registering the checkout, assigning a ticket or queuing work.
            try validateRegistration?(self)
            if newTree, let workspace { state.workspaces.append(workspace) }
            try writable()
            try Task.checkCancellation()
            guard session == state.participation?.key, session == nil || generation == multiplayer.generation,
                  mayRun(worker), state.agents[id] == nil else { throw ConductorError("The active session changed.") }
            // Settings or account availability may change while Git creates the worktree.
            if newTree {
                worker.model = try state.settings.launchSelection(assignment.model, for: assignment.role, catalog: catalog)
            }
            if let originatingRun {
                guard let current = state.agents[parent.id], current.run?.id == originatingRun,
                      !current.paused, !state.paused, current.run?.interrupting == false else {
                    throw ConductorError("The dispatching turn ended or was paused while the worktree was being created.")
                }
            }
            var text = assignment.prompt.trimmed
            var ticketID = assignment.ticketID
            if let incoming {
                guard incoming.ticket == ticketID, let ticketID, ticketByID[ticketID]?.assignee == id else {
                    throw ConductorError("The host ticket has changed.")
                }
            } else if let key = ticketID {
                let ticket = try assignTicket(key, to: id, from: parent.id)
                if text.isEmpty { text = ticket.title + "\n\n" + ticket.details }
            } else if assignment.role == .worker, !text.isEmpty {
                let ticket = Ticket(title: name, details: text, assignee: id)
                ticketID = try saveTasks([ticket]).first?.id
            }
            state.agents[id] = worker
            if !text.isEmpty {
                var message = DispatchMessage(text, origin: .assignment, from: parent.id, ticketID: ticketID)
                if let incoming {
                    message.author = MessageAuthor(parent, machine: "host")
                    message.parentAssignmentID = incoming.parentAssignment
                }
                try enqueue(message, to: id)
            } else {
                if worker.role == .coordinator { state.agents[id]?.automaticPause = .idle }
                checkpoint()
            }
            worker = state.agents[id] ?? worker
            if incoming != nil { return worker }
            record(TranscriptItem(agentID: parent.id, kind: .notice, text: "Dispatched \(name)", detail: worker.path),
                   linked: id)
            return worker
        } catch {
            if newTree, let workspace, state.agents[id] == nil {
                state.workspaces.removeAll { $0.id == workspace.id }
                do { try worktrees.remove(path: workspace.git.path) }
                catch {
                    state.workspaces.append(workspace)
                    checkpoint()
                    issue(error.localizedDescription)
                }
            }
            throw error
        }
    }


    @discardableResult func assignTicket(_ ticketID: String, to id: String, from parent: String) throws -> Ticket {
        guard var ticket = ticketByID[ticketID], ![.done, .cancelled].contains(ticket.status) else {
            throw ConductorError("Choose an open ticket.")
        }
        guard state.remoteJobs?.values.contains(where: { $0.ticket == ticketID }) != true,
              !state.agents.values.contains(where: { mayRun($0) && ($0.run?.message.ticketID == ticketID || $0.assignment?.ticketID == ticketID) }) else {
            throw ConductorError("This ticket is already running. Stop its worker before reassigning it.")
        }
        ticket.assignee = id
        let saved = try saveTasks([ticket])[0]
        for agent in state.agents.values where mayRun(agent) {
            for old in agent.queue where old.ticketID == ticketID {
                // Keep the same lead waiting for the replacement. A different
                // lead needs a result so it can finish its own assignment.
                dropQueued(old, from: agent.id, reason: "Ticket \(ticketID) was reassigned",
                           notifyParent: old.from != parent)
            }
        }
        return saved
    }

    public func assign(ticketID: String, to id: String, prompt: String = "", from parent: String = Agent.mainID) throws {
        try writable()
        guard !isClient, let target = state.agents[id], mayRun(target), !target.retired, target.role != .subagent else {
            throw ConductorError("Choose an available worker or coordinator.")
        }
        guard state.agents[parent]?.role.isCoordinator == true, id != parent,
              !blockedWorkspaces.contains(target.workspaceID ?? "") else {
            throw ConductorError("Choose a different active coordinator or worker.")
        }
        var ancestor: String? = parent
        var seen = Set<String>()
        while let current = ancestor, seen.insert(current).inserted {
            guard current != id else { throw ConductorError("This assignment would make the coordinators wait for each other.") }
            ancestor = state.agents[current]?.assignment?.sender
        }
        let ticket = try assignTicket(ticketID, to: id, from: parent)
        let text = prompt.trimmed.isEmpty ? ticket.title + "\n\n" + ticket.details : prompt
        try enqueue(DispatchMessage(text, origin: .assignment, from: parent, ticketID: ticketID), to: id)
    }

    public func removeWorkspace(_ id: String) async throws {
        try writable()
        guard let tree = state.workspaces.first(where: { $0.id == id }), !blockedWorkspaces.contains(id) else {
            throw ConductorError("The worktree is unavailable.")
        }
        let occupants = state.agents.values.filter { $0.workspaceID == id }
        guard !sideWorkspaceUsers.values.contains(id) else {
            throw ConductorError("Wait for the side chat to finish reading this worktree before removing it.")
        }
        guard occupants.allSatisfy({ $0.run == nil && $0.assignment == nil && $0.queue.isEmpty }) else {
            throw ConductorError("Stop work and clear queued messages before removing this worktree.")
        }
        blockedWorkspaces.insert(id)
        defer { blockedWorkspaces.remove(id) }
        try await Task.detached(priority: .utility) { [worktrees] in try worktrees.remove(path: tree.git.path) }.value
        retireWorkspace(id)
    }

    func retireWorkspace(_ id: String) {
        state.reportRouting?.workspaces[id] = nil
        for agent in state.agents.values where agent.workspaceID == id {
            state.reportRouting?.threads[agent.id] = nil
            state.agents[agent.id]?.retired = true
            state.agents[agent.id]?.workspaceID = nil
            if let thread = agent.threadID {
                threadMap.removeValue(forKey: thread)
                Task { [provider] in await provider?.release(thread: thread) }
            }
        }
        state.workspaces.removeAll { $0.id == id }
        checkpoint()
    }

    public func lastUserMessage(in id: String) throws -> TranscriptItem? {
        guard let agent = state.agents[id], state.isCurrentMember(agent) else { return nil }
        return try journal.lastUserMessage(in: id)
    }

    public func deleteMessage(_ item: String, in id: String, sequence: Int64, queued: Bool) throws {
        try writable()
        guard var agent = state.agents[id], state.isCurrentMember(agent), !isClient,
              let row = try journal.entry(item, in: id), row.sequence == sequence,
              [.user, .assistant, .update].contains(row.kind), streams[streamKey(id, item)] == nil else {
            throw ConductorError("This message is unavailable or still streaming.")
        }
        let index = agent.queue.firstIndex { $0.id == item && $0.origin == .user }
        guard queued == (index != nil) else {
            throw ConductorError("The queue changed. Check the message before deleting it again.")
        }
        if let index { agent.queue.remove(at: index) }
        agent.confirmedUserInputs?.removeAll { $0 == item }
        for i in agent.queue.indices where agent.queue[i].reply?.itemID == item {
            agent.queue[i].reply = nil
        }
        var next = state
        next.agents[id] = agent
        do {
            try journal.transaction {
                try journal.deleteMessage(row)
                try journal.save(next)
            }
        } catch {
            failStorage(error)
            throw error
        }
        state = next
        emit(.resync(snapshot()))
        pump()
    }

    public func editQueued(_ messageID: String, in id: String, original: String, text: String) throws {
        try writable()
        guard let agent = state.agents[id], !agent.retired, mayRun(agent),
              let index = agent.queue.firstIndex(where: { $0.id == messageID && $0.origin == .user }),
              agent.queue[index].text == original,
              var row = try journal.entry(messageID, in: id), row.kind == .user, row.text == original else {
            throw ConductorError("This message changed or left the queue. Reopen it to edit again.")
        }
        guard !text.trimmed.isEmpty || !row.files.isEmpty else { throw ConductorError("Enter a message.") }
        guard text.utf8.count <= 512 * 1024 else { throw ConductorError("Attach larger inputs as files.") }
        row.text = text.trimmed
        state.agents[id]?.queue[index].text = row.text
        do {
            let saved = try journal.transaction {
                try journal.save(state)
                return try journal.put(row)
            }
            emit(.items([saved]))
            publish()
        } catch {
            state.agents[id] = agent
            failStorage(error)
            throw error
        }
    }

    public func removeQueued(_ messageID: String, from id: String) throws {
        try writable()
        guard let agent = state.agents[id], let message = agent.queue.first(where: { $0.id == messageID }) else { return }
        dropQueued(message, from: id, reason: "Removed from queue")
        pump()
    }

    func dropQueued(_ message: DispatchMessage, from id: String, reason: String, notifyParent: Bool = true) {
        guard var agent = state.agents[id], agent.queue.contains(where: { $0.id == message.id }) else { return }
        agent.queue.removeAll { $0.id == message.id }
        var assignment = ActiveAssignment(message)
        if agent.run == nil, let current = agent.assignment,
           message.id == current.id || message.origin == .continuation {
            assignment = current
            agent.assignment = nil
            agent.failure = nil
        }
        if agent.role == .subagent, agent.run == nil, agent.queue.isEmpty {
            agent.retired = true
            releaseEphemeral(&agent)
        }
        state.agents[id] = agent
        record(TranscriptItem(agentID: id, kind: .notice, text: reason, detail: message.text.limited(160)))
        if let job = agent.multiplayerJob, message.ticketID == job.ticket {
            saveResult(job, text: reason, success: false)
            return
        }
        // A waiting parent must be told when a child is removed before it runs.
        let leads = reportLeads(for: id)
        if notifyParent, let assignment,
           !leads.isEmpty || (assignment.parentAssignmentID != nil &&
                state.agents[assignment.sender]?.assignment?.id == assignment.parentAssignmentID) {
            var update = DispatchMessage("\(agent.name) did not complete. \(reason). Do not retry without confirmation.",
                                         origin: .result, from: agent.id, steer: true)
            update.parentAssignmentID = assignment.parentAssignmentID
            do {
                try deliverResult(update, to: leads.first ?? assignment.sender, leads: leads, parent: assignment.sender, status: update.text)
                return
            }
            catch { issue(error.localizedDescription) }
        }
        checkpoint()
    }

    public func schedule(_ schedule: ProjectSchedule) throws {
        try writable()
        guard !isClient, state.agents[schedule.agentID]?.retired == false, !schedule.title.trimmed.isEmpty, !schedule.prompt.trimmed.isEmpty,
              (schedule.intervalMinutes ?? 1) >= 1 else { throw ConductorError("Specify a title, prompt, and active thread.") }
        state.schedules.removeAll { $0.id == schedule.id }
        state.schedules.append(schedule)
        checkpoint()
    }

    public func removeSchedule(_ id: String) {
        state.schedules.removeAll { $0.id == id }
        checkpoint()
    }
}

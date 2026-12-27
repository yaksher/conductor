import Foundation

public struct Assignment: Sendable {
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
        guard ProjectSettings.workerLimitRange.contains(settings.maxWorkers) else {
            throw ConductorError("Choose 1 to 64 workers.")
        }
        guard settings.instructions.utf8.count <= 32_768, settings.memory.utf8.count <= 65_536 else {
            throw ConductorError("Instructions can contain up to 32 KiB and project memory up to 64 KiB.")
        }
        try settings.prompts.validate(standingInstructions: settings.instructions)
        guard settings.sharedFiles.allSatisfy({ path in
            let file = URL(fileURLWithPath: path, relativeTo: location.root).standardizedFileURL.resolvingSymlinksInPath()
            return !path.hasPrefix("/") && file.path.hasPrefix(location.root.path + "/")
        }) else { throw ConductorError("Shared files must be inside the project.") }
        try validateModel(settings.defaultWorker)
        try validateModel(settings.defaultSubagent)
        state.settings = settings
        do { try journal.save(state) }
        catch {
            state.settings = current
            failStorage(error)
            throw error
        }
        publish()
        pump()
    }

    func validateModel(_ model: ModelSelection) throws {
        guard !models.isEmpty else { return }
        let option = models.first { $0.id == model.model || (model.model == nil && $0.isDefault) }
        if model.model != nil, option == nil {
            throw ConductorError("Unknown account model. Use one of \(models.map(\.id).joined(separator: ", ")).")
        }
        if let effort = model.effort, let option, !option.efforts.isEmpty, !option.efforts.contains(effort) {
            throw ConductorError("\(option.name) supports \(option.efforts.joined(separator: ", ")).")
        }
    }

    public func selectModel(_ model: ModelSelection, for id: String) throws {
        try writable()
        guard state.agents[id] != nil else { throw ConductorError("No such agent.") }
        try validateModel(model)
        state.agents[id]?.model = model
        checkpoint()
    }

    public func refreshTickets() throws {
        try writable()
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
        let saved = try ticketStore.saveBatch(edits)
        for ticket in saved { ticketByID[ticket.id] = ticket }
        tickets = ticketByID.values.sorted { $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt < $1.createdAt }
        return saved
    }

    /// Ticket edits can also come from Git. Keep blocked work in the queue but
    /// retire obsolete requests before a future resume can run them.
    func reconcileTicketQueues() {
        for agent in state.agents.values where !agent.retired {
            for message in agent.queue {
                guard let id = message.ticketID else { continue }
                if let ticket = ticketByID[id], ticket.assignee == agent.id,
                   ![.cancelled, .done].contains(ticket.status) { continue }
                dropQueued(message, from: agent.id, reason: "Ticket \(id) was closed or reassigned")
            }
            if let id = agent.assignment?.ticketID,
               ticketByID[id]?.status == .cancelled, agent.run != nil {
                state.agents[agent.id]?.run?.discardOnInterrupt = true
                requestInterrupt(agent.id)
            }
        }
    }

    public func submit(_ text: String, to id: String = Agent.mainID, files: [URL] = [], steer: Bool = true) throws {
        try writable()
        guard let agent = state.agents[id], !agent.retired else { throw ConductorError("This agent has finished.") }
        guard !text.trimmed.isEmpty || !files.isEmpty else { throw ConductorError("Enter a message.") }
        guard text.utf8.count <= 512 * 1024 else { throw ConductorError("Attach larger inputs as files.") }
        let message = DispatchMessage(text.trimmed, origin: .user, files: files, steer: steer && agent.run != nil)
        try enqueue(message, to: id)
    }

    @discardableResult func enqueue(_ message: DispatchMessage, to id: String, post: BoardPost? = nil,
                                    fullResult: String? = nil, showInChat: Bool = true) throws -> BoardPost? {
        guard let agent = state.agents[id], !agent.retired else { throw ConductorError("Sender or recipient is unavailable.") }
        if let workspace = agent.workspaceID, blockedWorkspaces.contains(workspace) {
            throw ConductorError("This worktree is being removed.")
        }
        let sender = message.from.flatMap { state.agents[$0] }
        var message = message
        if sender != nil || message.origin == .direct {
            message.author = MessageAuthor(sender)
            message.tags = post?.tags
        }
        if message.origin == .assignment { message.parentAssignmentID = sender?.assignment?.id }
        let kind: TranscriptItem.Kind = switch message.origin {
        case .user: .user
        case .direct: .direct
        case .result: .result
        case .assignment, .schedule: .assignment
        case .continuation: .notice
        }
        var item = TranscriptItem(id: message.id, agentID: id, kind: kind, text: fullResult ?? message.text, detail: sender?.path)
        item.files = message.files
        item.linkedAgent = sender?.id
        item.author = message.author
        item.tags = message.tags
        if message.origin == .result { item.producingModel = sender?.actualModel ?? sender?.model.model }
        state.agents[id]?.queue.append(message)
        state.agents[id]?.lastActivity = Date()
        if message.origin != .user { state.agents[id]?.hasUnread = true }
        do {
            let (saved, added) = try journal.transaction {
                try journal.save(state)
                return (showInChat ? try journal.put(item) : nil, try post.map(journal.post))
            }
            if let saved { output.yield(.items([saved])) }
            if let added { output.yield(.post(added)) }
            publish()
            pump()
            return added
        } catch {
            state.agents[id] = agent
            failStorage(error)
            throw error
        }
    }


    public func delegate(_ assignment: Assignment) async throws -> Agent {
        try await delegate(assignment, originatingRun: nil)
    }

    func delegate(_ assignment: Assignment, originatingRun: String?) async throws -> Agent {
        try writable()
        guard let parent = state.agents[assignment.parentID], !parent.retired else {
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
        let model = assignment.model == ModelSelection() ?
            state.settings.selection(for: assignment.role, models: models) : assignment.model
        try validateModel(model)
        let id = uniqueID(assignment.role.rawValue)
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
                    try worktrees.create(id: workspaceID, title: name)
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
        if newTree, let workspace { state.workspaces.append(workspace) }
        do {
            try writable()
            try Task.checkCancellation()
            if let originatingRun {
                guard let current = state.agents[parent.id], current.run?.id == originatingRun,
                      !current.paused, !state.paused, current.run?.interrupting == false else {
                    throw ConductorError("The dispatching turn ended or was paused while the worktree was being created.")
                }
            }
            var text = assignment.prompt.trimmed
            var ticketID = assignment.ticketID
            if let key = ticketID {
                let ticket = try assignTicket(key, to: id, from: parent.id)
                if text.isEmpty { text = ticket.title + "\n\n" + ticket.details }
            } else if assignment.role == .worker, !text.isEmpty {
                let ticket = Ticket(title: name, details: text, assignee: id)
                ticketID = try saveTasks([ticket]).first?.id
            }
            state.agents[id] = worker
            if !text.isEmpty {
                try enqueue(DispatchMessage(text, origin: .assignment, from: parent.id, ticketID: ticketID), to: id)
            } else {
                if worker.role == .coordinator { state.agents[id]?.automaticPause = .idle }
                checkpoint()
            }
            worker = state.agents[id] ?? worker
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
        guard !state.agents.values.contains(where: { $0.run?.message.ticketID == ticketID || $0.assignment?.ticketID == ticketID }) else {
            throw ConductorError("This ticket is already running. Stop its worker before reassigning it.")
        }
        ticket.assignee = id
        let saved = try saveTasks([ticket])[0]
        for agent in state.agents.values {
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
        guard let target = state.agents[id], !target.retired, target.role != .subagent else {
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

    /// Run serially on the local service clock so a later external merge is noticed too.
    func cleanCompletedWorkspaces() async {
        guard !closing, !state.paused, storageFailure == nil, !state.workspaces.isEmpty,
              (try? refreshTickets()) != nil else { return }
        for tree in state.workspaces {
            guard !closing, !state.paused, storageFailure == nil else { return }
            let occupants = state.agents.values.filter { $0.workspaceID == tree.id }
            let workers = occupants.filter { $0.role == .worker }
            guard !workers.isEmpty, occupants.allSatisfy({ agent in
                !agent.paused && agent.failure == nil &&
                !approvals.contains { $0.agentID == agent.id } &&
                !state.schedules.contains { $0.enabled && $0.agentID == agent.id }
            }), workers.allSatisfy({ worker in
                let assigned = tickets.filter { $0.assignee == worker.id }
                return !assigned.isEmpty && assigned.allSatisfy { $0.status == .done }
            }) else { continue }
            // Unmerged, dirty, locked or busy trees stay available for a later pass.
            try? await removeWorkspace(tree.id, automatic: true)
        }
    }

    public func removeWorkspace(_ id: String) async throws {
        try await removeWorkspace(id, automatic: false)
    }

    private func removeWorkspace(_ id: String, automatic: Bool) async throws {
        try writable()
        guard let tree = state.workspaces.first(where: { $0.id == id }), !blockedWorkspaces.contains(id) else {
            throw ConductorError("The worktree is unavailable.")
        }
        let occupants = state.agents.values.filter { $0.workspaceID == id }
        guard occupants.allSatisfy({ $0.run == nil && $0.assignment == nil && $0.queue.isEmpty }) else {
            throw ConductorError("Stop work and clear queued messages before removing this worktree.")
        }
        blockedWorkspaces.insert(id)
        defer { blockedWorkspaces.remove(id) }
        try await Task.detached(priority: .utility) { [worktrees] in
            try worktrees.remove(path: tree.git.path, mergedWorkspace: automatic ? tree.git : nil)
        }.value
        for agent in occupants {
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

    public func removeQueued(_ messageID: String, from id: String) throws {
        try writable()
        guard let agent = state.agents[id], let message = agent.queue.first(where: { $0.id == messageID }) else { return }
        dropQueued(message, from: id, reason: "Removed from queue")
        pump()
    }

    private func dropQueued(_ message: DispatchMessage, from id: String, reason: String, notifyParent: Bool = true) {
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
        // A waiting parent must be told when a child is removed before it runs.
        if notifyParent, let assignment, let parentID = assignment.parentAssignmentID,
           let parent = state.agents[assignment.sender], parent.assignment?.id == parentID {
            var update = DispatchMessage("\(agent.name) did not complete. \(reason). Do not retry without confirmation.",
                                         origin: .result, from: agent.id, steer: true)
            update.parentAssignmentID = parentID
            do { try enqueue(update, to: parent.id); return }
            catch { issue(error.localizedDescription) }
        }
        checkpoint()
    }

    public func schedule(_ schedule: ProjectSchedule) throws {
        try writable()
        guard state.agents[schedule.agentID]?.retired == false, !schedule.title.trimmed.isEmpty, !schedule.prompt.trimmed.isEmpty,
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

import Foundation

extension MobileRequest {
    /// Reject misplaced parameters even when they are valid on another command.
    func validOperation(_ keys: Set<String>) -> Bool {
        func fits(_ value: String?, _ size: Int) -> Bool {
            guard let value else { return true }
            return !value.utf8.contains(0) && value.utf8.count <= size
        }
        func slug(_ value: String) -> Bool {
            guard let first = value.utf8.first, first != 45, first != 95, value.utf8.count <= 80 else { return false }
            return value.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0)
                || (97...122).contains($0) || $0 == 45 || $0 == 95 }
        }
        guard fits(text, 8192), text?.trimmed.isEmpty != true, fits(title, 1024), fits(details, 8192),
              ticketID.map(slug) ?? true, parentID.map({ $0.isEmpty || slug($0) }) ?? true,
              status.map({ TicketStatus(rawValue: $0) != nil }) ?? true,
              dependencies.map({ $0.count <= 32 && $0.allSatisfy(slug) }) ?? true,
              labels.map({ $0.count <= 16 && $0.allSatisfy { fits($0, 80) } }) ?? true,
              tags.map({ $0.count <= 16 && $0.allSatisfy { fits($0, 40) } }) ?? true,
              fits(queueID, 128), fits(model, 128), fits(effort, 64), fits(name, 400) else { return false }
        let fields = keys.subtracting(["action", "id"])
        if action == .ticket { return fields == ["ticketID"] }
        if action == .queue { return fields == ["agentID"] }
        guard revision.flatMap(UUID.init(uuidString:)) != nil else { return false }
        let args = fields.subtracting(["revision"])
        let selection: Set<String> = ["model", "effort", "fastMode"]
        switch action {
        case .pauseProject, .resumeProject: return args.isEmpty
        case .post: return args == ["text"] || args == ["text", "tags"]
        case .dm: return args == ["agentID", "text"]
        case .editQueued: return args == ["agentID", "queueID", "text"]
        case .removeQueued: return args == ["agentID", "queueID"]
        case .selectModel: return model != nil && args.subtracting(selection) == ["agentID"]
        case .dispatch:
            return args.subtracting(selection.union(["ticketID"])) == ["name", "role", "text"]
                && (model != nil || (effort == nil && fastMode == nil))
                && (role == "worker" || role == "coordinator" || (role == "subagent" && ticketID == nil))
        case .createTicket, .editTicket:
            return ticketID != nil && args.count > 1 && (action == .editTicket || title != nil)
                && args.isSubset(of: ["ticketID", "title", "status", "details", "parentID", "dependencies", "labels"])
        default: return false
        }
    }
}

/// Keep independent read grants so polling a snapshot never silently upgrades
/// the authority of an open editor. No raw provider information is serialized.
struct MobileOperationGrant {
    enum Key: Hashable {
        case project, ticket(String), queue(String)
    }
    enum Value: Equatable {
        case project(paused: Bool, agents: Set<String>, tickets: [String: Date], models: [ModelOption],
                     worker: ModelSelection, helper: ModelSelection)
        case ticket(Ticket)
        case queue(String, [MobileQueued])
    }
    let value: Value
    let token = UUID().uuidString
    let expires = ContinuousClock.now.advanced(by: .seconds(120))
}

extension ProjectEngine {
    func mobileCanControl(_ agent: Agent) -> Bool {
        mobileReady && !state.paused && !agent.retired && agent.run?.interrupting != true &&
            (agent.workspaceID.map { !blockedWorkspaces.contains($0) } ?? true)
    }

    var mobileModels: [ModelOption] {
        Array(catalog.enabled.lazy.filter { option in
            func valid(_ value: String, limit: Int) -> Bool {
                !value.isEmpty && value.utf8.count <= limit && value.rangeOfCharacter(from: .controlCharacters) == nil
            }
            return valid(option.id, limit: 128) && option.efforts.count <= 16 &&
                option.efforts.allSatisfy { valid($0, limit: 64) } &&
                (option.defaultEffort.map { valid($0, limit: 64) } ?? true)
        }.prefix(32))
    }

    var mobileProjectActions: [MobileRequest.Action] {
        guard mobileReady, !isClient, let main = state.agents[Agent.mainID], mayRun(main), !main.retired else { return [] }
        if state.paused { return [.resumeProject, .createTicket, .editTicket, .post] }
        return [.pauseProject, .createTicket, .editTicket, .post, .dm, .dispatch]
    }

    var mobileCapacity: [MobileCapacity] {
        [.init(role: "worker", running: state.liveWorkers, limit: state.settings.maxWorkers),
         .init(role: "coordinator", running: state.liveCoordinators, limit: state.settings.maxCoordinators),
         .init(role: "subagent", running: state.liveSubagents + reservedSubagentSlots.count,
               limit: state.settings.maxSubagents)]
    }

    var mobileUsage: [MobileUsage] {
        (account?.windows ?? []).filter { !$0.expired(at: Date()) }.prefix(12).map { window in
            let duration = window.duration.map { $0 % 60 == 0 ? "\($0 / 60)h" : "\($0)m" }
            return MobileUsage(name: duration ?? (window.id.slot == "primary" ? "Primary" : "Secondary"),
                               usedPercent: Double(window.used), resetsAt: window.resets?.timeIntervalSince1970)
        }
    }

    func mobileProjectGrant(agents: Set<String>, tickets: [String: Date]) -> MobileOperationGrant.Value {
        .project(paused: state.paused, agents: agents, tickets: tickets, models: mobileModels,
                 worker: state.settings.defaultWorker, helper: state.settings.defaultSubagent)
    }

    private func mobileCanAssign(_ ticket: Ticket) -> Bool {
        guard ticketByID[ticket.id] == ticket, ticket.assignee == nil, ticket.status == .todo,
              ticket.dependencies.allSatisfy({ ticketByID[$0]?.status == .done }),
              state.remoteJobs?.values.contains(where: { $0.ticket == ticket.id }) != true else { return false }
        return !state.agents.values.contains { agent in
            agent.run?.message.ticketID == ticket.id || agent.assignment?.ticketID == ticket.id ||
                agent.queue.contains { $0.ticketID == ticket.id }
        }
    }

    func mobileOperation(_ request: MobileRequest, session: MobileControlSession) async throws -> MobileResponse {
        let stale = MobileResponse(id: request.id, ok: false, error: "Action unavailable or changed. Refresh and try again.")
        let success = MobileResponse(id: request.id)
        switch request.action {
        case .queue, .editQueued, .removeQueued:
            guard let id = request.agentID, let agent = state.agents[id], mayRun(agent), !agent.retired,
                  session.displayed(id) else { return stale }
            let key = MobileOperationGrant.Key.queue(id)
            let writable = mobileCanControl(agent)
            var remaining = 32_768
            var items = [MobileQueued]()
            var truncated = false
            for message in agent.queue where message.origin == .user {
                guard items.count < 24, remaining > 0 else { truncated = true; break }
                let text = message.text.limited(min(8192, remaining))
                remaining -= text.utf8.count
                let complete = text == message.text
                if !complete { truncated = true }
                items.append(MobileQueued(id: message.id, text: text, editable: writable && complete))
            }
            let current = MobileOperationGrant.Value.queue(id, items)
            if request.action == .queue {
                return MobileResponse(id: request.id, queue: items, revision: session.grant(key, current),
                                      truncated: truncated)
            }
            guard let message = items.first(where: { $0.id == request.queueID && $0.editable }),
                  session.consumeOperation(request, key, matching: current) != nil else { return stale }
            if let text = request.text {
                try editQueued(message.id, in: id, original: message.text, text: text)
            } else {
                try removeQueued(message.id, from: id)
            }
        case .ticket, .editTicket:
            guard !isClient, let id = request.ticketID, let ticket = ticketByID[id] else { return stale }
            let key = MobileOperationGrant.Key.ticket(id)
            if request.action == .ticket {
                let clipped = ticket.details.utf8.count > 8192 || ticket.dependencies.count > 32 ||
                    ticket.labels.count > 16 || ticket.labels.contains { $0.utf8.count > 80 }
                let detail = MobileTicket(id: id, title: ticket.title, status: ticket.status.rawValue,
                    assignee: ticket.assignee?.limited(128), details: ticket.details.limited(8192),
                    parentID: ticket.parentID, dependencies: Array(ticket.dependencies.prefix(32)),
                    labels: ticket.labels.prefix(16).map { $0.limited(80) }, truncated: clipped)
                return MobileResponse(id: request.id, ticket: detail,
                    revision: clipped ? nil : session.grant(key, .ticket(ticket)))
            }
            guard mobileProjectActions.contains(.editTicket),
                  session.consumeOperation(request, key, matching: .ticket(ticket)) != nil else { return stale }
            try saveTickets([request.patching(ticket)])
        default:
            guard mobileProjectActions.contains(request.action),
                  case let .project(_, agents, tickets, _, _, _) = session.operation(.project),
                  session.consumeOperation(request, .project,
                      matching: mobileProjectGrant(agents: agents, tickets: tickets)) != nil else { return stale }
            switch request.action {
            case .pauseProject, .resumeProject: setProjectPaused(request.action == .pauseProject)
            case .createTicket:
                guard let id = request.ticketID, ticketByID[id] == nil, let title = request.title else { return stale }
                try saveTickets([request.patching(Ticket(id: id, title: title))])
            case .post, .dm:
                guard let text = request.text else { return stale }
                if let id = request.agentID {
                    guard agents.contains(id), let target = state.agents[id], mayRun(target), !target.retired else { return stale }
                }
                try post(text, tags: request.tags ?? [], recipient: request.agentID)
            case .dispatch:
                guard let name = request.name, let text = request.text,
                      let role = request.role.flatMap(AgentRole.init(rawValue:)),
                      request.model.map({ id in mobileModels.contains { $0.id == id } }) ?? true else { return stale }
                let ticket = request.ticketID.flatMap { ticketByID[$0] }
                if let id = request.ticketID {
                    guard let ticket, tickets[id] == ticket.updatedAt else { return stale }
                }
                let parent = state.conductor.createdAt
                let context = mobileProjectGrant(agents: agents, tickets: tickets)
                let validate: @Sendable (isolated ProjectEngine) throws -> Void = { engine in
                    guard session.valid, !Task.isCancelled, engine.mobileProjectActions.contains(.dispatch),
                          engine.state.conductor.createdAt == parent,
                          engine.mobileProjectGrant(agents: agents, tickets: tickets) == context,
                          ticket.map({ engine.mobileCanAssign($0) }) ?? true else {
                        throw ConductorError("Dispatch changed. Refresh and try again.")
                    }
                }
                try validate(self)
                let assignment = Assignment(name: name, prompt: text, role: role, ticketID: request.ticketID,
                                            model: request.mobileSelection)
                _ = try await delegate(assignment, originatingRun: nil, validateRegistration: validate)
            default: return stale
            }
        }
        try writable()
        return success
    }
}

extension MobileRequest {
    var mobileSelection: ModelSelection { .init(model: model, effort: effort, fastMode: fastMode) }

    fileprivate func patching(_ original: Ticket) -> Ticket {
        var result = original
        if let title { result.title = title }
        if let details { result.details = details }
        if let status, let value = TicketStatus(rawValue: status) { result.status = value }
        if let parentID { result.parentID = parentID.isEmpty ? nil : parentID }
        if let dependencies { result.dependencies = dependencies }
        if let labels { result.labels = labels }
        return result
    }
}

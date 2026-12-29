import Foundation

extension ProjectEngine {
    public func delegate(_ assignment: Assignment, machineID: String) async throws -> MultiplayerAgent {
        try await dispatchRemote(assignment, to: machineID, originatingRun: nil)
    }

    func dispatchRemote(_ assignment: Assignment, to machine: String, originatingRun: String?) async throws -> MultiplayerAgent {
        try writable()
        guard multiplayer.status.mode == .hosting, multiplayer.status.peers.contains(where: { $0.id == machine && $0.connected }),
              let channel = multiplayer.channels[machine],
              let parent = state.agents[assignment.parentID], parent.role.isCoordinator, mayRun(parent), !parent.retired,
              Self.remoteRole(assignment.role) else {
            throw ConductorError("A host coordinator or conductor can assign workers to a connected machine.")
        }
        guard assignment.model == .init(), assignment.workspaceID == nil else {
            throw ConductorError("Remote workers use a new checkout and the receiving machine's model settings.")
        }
        let name = assignment.name.trimmed
        var text = assignment.prompt.trimmed
        guard !name.isEmpty, name.count <= 100, !name.contains(where: \.isNewline), text.utf8.count <= 256 * 1024,
              !text.isEmpty || assignment.ticketID != nil else { throw ConductorError("Enter a worker name and an assignment or ticket.") }
        let id = machine + "-" + uniqueID("worker")
        let ticket: Ticket
        if let key = assignment.ticketID {
            ticket = try assignTicket(key, to: id, from: parent.id)
            if text.isEmpty { text = ticket.title + "\n\n" + ticket.details }
        } else {
            ticket = try saveTasks([Ticket(title: name, details: text, assignee: id)])[0]
        }
        let job = MultiplayerJob(machine: machine, agent: id, ticket: ticket.id, parent: parent.id, role: assignment.role,
                                 parentAssignment: parent.assignment?.id)
        if state.remoteJobs == nil { state.remoteJobs = [:] }
        state.remoteJobs?[id] = job
        guard checkpoint() else { throw ConductorError("Failed to store the remote assignment.") }
        var sent = false
        do {
            let base = try await pushBase(to: machine)
            try Task.checkCancellation()
            if let originatingRun {
                guard let current = state.agents[parent.id], current.run?.id == originatingRun,
                      current.run?.interrupting == false, !current.paused, !state.paused else {
                    throw ConductorError("The dispatching turn ended during Git synchronization.")
                }
            }
            guard multiplayer.channels[machine] === channel, ticketByID[ticket.id]?.assignee == id else {
                throw ConductorError("The machine or assignment changed during synchronization.")
            }
            sent = true
            _ = try await request(.dispatch(job, name: name, prompt: text, base: base), from: machine)
            guard let agent = multiplayer.status.agent(id) else { throw ConductorError("The remote directory has changed.") }
            record(TranscriptItem(agentID: parent.id, kind: .notice, text: "Dispatched " + name, detail: agent.path))
            return agent
        } catch {
            // Loss of an acknowledgement is ambiguous. Retain the reservation
            // until reconciliation rather than assigning the same work twice.
            if !sent || (multiplayer.channels[machine] === channel && multiplayer.status.agent(id) == nil) {
                state.remoteJobs?[id] = nil
                if var current = ticketByID[ticket.id], current.assignee == id {
                    current.assignee = nil
                    try saveTasks([current])
                }
                checkpoint()
            }
            throw error
        }
    }

    func handleRequest(_ operation: MultiplayerRequest, from machine: String, link: UUID) async throws -> String {
        let invalid = ConductorError("This operation is unavailable to the sending machine.")
        if machine == "host" {
            guard multiplayer.status.mode == .joined else { throw invalid }
            switch operation {
            case let .dispatch(job, name, prompt, base):
                guard Self.remoteRole(job.role), job.machine == multiplayer.status.machineID,
                      job.agent.hasPrefix(job.machine + "-worker-"), job.agent.utf8.count <= 80,
                      job.agent.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }),
                      let parent = multiplayer.status.agent(job.parent), parent.machineID == "host", parent.role.isCoordinator,
                      state.agents[job.agent] == nil, base == multiplayer.status.base,
                      !prompt.trimmed.isEmpty else { throw invalid }
                let assignment = Assignment(name: name, prompt: prompt, role: job.role, parentID: job.parent, ticketID: job.ticket)
                return try await delegate(assignment, originatingRun: nil, incoming: job).id
            case .sync:
                try await pushWorkspaces(link: link)
                return "Synchronized"
            case let .control(id, action):
                guard let agent = state.agents[id], mayRun(agent), Self.remoteRole(agent.role) else { throw invalid }
                switch action {
                case "pause": try control(id, .pause, fromButton: false)
                case "stop": try control(id, .stop)
                default: throw invalid
                }
                return "Requested " + action
            default: throw invalid
            }
        }
        guard multiplayer.status.mode == .hosting else { throw invalid }
        switch operation {
        case let .humanChat(project, request):
            guard project == state.hostedProject else { throw invalid }
            return try hostHumanChat(request, from: machine, link: link).wireValue()
        case let .tasks(id, args):
            guard let peer = multiplayer.status.agent(id), peer.machineID == machine,
                  Self.remoteRole(peer.role) || peer.role == .subagent else { throw invalid }
            return try taskTool(args, agent: peer.agent)
        case let .begin(id):
            guard let job = state.remoteJobs?.values.first(where: { $0.id == id && $0.machine == machine }),
                  let key = job.ticket, var ticket = ticketByID[key], ticket.assignee == job.agent,
                  ![.cancelled, .done, .blocked].contains(ticket.status),
                  ticket.dependencies.allSatisfy({ ticketByID[$0]?.status == .done }) else { throw invalid }
            if ticket.status != .inProgress {
                ticket.status = .inProgress
                try saveTasks([ticket])
                publish()
            }
            return "Ready"
        case let .result(result):
            guard let job = state.remoteJobs?[result.job.agent] else {
                // A successful reply might have been lost after the durable enqueue.
                return "Already closed"
            }
            guard job == result.job, job.machine == machine,
                  let peer = multiplayer.status.agent(job.agent), peer.machineID == machine,
                  peer.role == job.role else { throw invalid }
            if let key = job.ticket, var ticket = ticketByID[key], ticket.assignee == job.agent,
               ticket.status == .inProgress || (!result.success && ticket.status == .todo) {
                ticket.status = result.success ? .review : .blocked
                try saveTasks([ticket])
            }
            let label = job.ticket.map { "Ticket " + $0 + "\n" } ?? ""
            let imported = peer.ref.map { "\nImported Git ref: " + $0 } ?? ""
            var message = DispatchMessage(label + result.summary.limited(24_576) + imported, origin: .result,
                                          from: job.agent, steer: true)
            let author = MessageAuthor(peer.agent, machine: machine)
            message.author = author
            message.parentAssignmentID = job.parentAssignment
            let leads = reportLeads(for: job.agent)
            let recipient = leads.first ?? job.parent
            state.remoteJobs?[job.agent] = nil
            stageWorkerStop(author, ticket: job.ticket,
                            reason: (result.success ? "Completed. " : "Needs attention. ") + result.summary,
                            leads: leads, alreadySentTo: recipient)
            do {
                try deliverResult(message, to: recipient, leads: leads, parent: job.parent,
                                  status: label + (result.success ? "Completed." : "Needs attention."))
            }
            catch { state.remoteJobs?[job.agent] = job; throw error }
            return "Delivered"
        default: throw invalid
        }
    }

    func endRemoteReservation(_ job: MultiplayerJob, reason: String) throws {
        guard state.remoteJobs?[job.agent] == job else { return }
        if let key = job.ticket, var ticket = ticketByID[key], ticket.assignee == job.agent,
           ![.cancelled, .done].contains(ticket.status) {
            ticket.assignee = nil
            ticket.status = .blocked
            try saveTasks([ticket])
        }
        let leads = reportLeads(for: job.agent)
        let recipient = leads.first ?? job.parent
        state.remoteJobs?[job.agent] = nil
        var message = DispatchMessage("Remote assignment " + (job.ticket ?? job.agent) + " stopped. " + reason,
                                      origin: .result, from: job.agent, steer: true)
        message.parentAssignmentID = job.parentAssignment
        // A vanished worker still has a host-issued identity. Avoid attributing
        // this result to /user when the directory is empty after a restart.
        let peer = multiplayer.status.agent(job.agent)?.agent ?? Agent(
            id: job.agent, name: job.agent, path: "/main/\(job.machine)/\(job.agent)", role: job.role)
        let author = MessageAuthor(peer, machine: job.machine)
        message.author = author
        stageWorkerStop(author, ticket: job.ticket, reason: reason, leads: leads, alreadySentTo: recipient)
        do { try deliverResult(message, to: recipient, leads: leads, parent: job.parent, status: message.text) }
        catch { state.remoteJobs?[job.agent] = job; throw error }
    }

    func saveResult(_ job: MultiplayerJob, text: String, success: Bool) {
        state.agents[job.agent]?.multiplayerJob = nil
        if state.pendingResults == nil { state.pendingResults = [] }
        state.pendingResults?.append(.init(job: job, summary: text.limited(24_576), success: success))
        if checkpoint() { sendPendingResults(); pump() }
    }

    func sendPendingResults() {
        guard multiplayer.status.mode == .joined, let link = multiplayer.channels["host"]?.id else { return }
        for result in state.pendingResults ?? [] {
            guard let agent = state.agents[result.job.agent], mayRun(agent),
                  multiplayer.uploads.insert(result.job.id).inserted else { continue }
            Task { [weak self] in await self?.sendResult(result, link: link) }
        }
    }

    private func sendResult(_ result: MultiplayerResult, link: UUID) async {
        defer { multiplayer.uploads.remove(result.job.id) }
        do {
            var value = result
            do { try await pushWorkspaces(agentID: result.job.agent, link: link) }
            catch {
                value = .init(job: result.job, summary: "Git synchronization failed. Inspect the client worktree.\n" + result.summary,
                              success: false)
                issue(error.localizedDescription)
            }
            guard multiplayer.channels["host"]?.id == link else { return }
            _ = try await request(.result(value), from: "host")
            state.pendingResults?.removeAll { $0.job.id == result.job.id }
            checkpoint()
        } catch {
            issue("Worker result saved for reconnect. " + error.localizedDescription)
        }
    }
}

import Foundation

/// Keys are stable project identities, never ephemeral provider thread IDs.
/// Only workers use workspace rules, so only thread edges can form cycles.
struct ReportRouting: Codable, Sendable {
    var threads: [String: String] = [:]
    var workspaces: [String: String] = [:]

    func hasCycle(from id: String) -> Bool {
        var seen = Set<String>()
        var current: String? = id
        while let thread = current {
            guard seen.insert(thread).inserted else { return true }
            current = threads[thread]
        }
        return false
    }

    var json: JSONValue {
        ["threads": .object(threads.mapValues(JSONValue.string)),
         "workspaces": .object(workspaces.mapValues(JSONValue.string))]
    }
}

extension ProjectEngine {
    func reportRoutingTool(_ request: JSONValue) throws -> String {
        var routing = state.reportRouting ?? ReportRouting()
        if request == ["action": "list"] { return routing.json.compact }
        let setting = request["action"] == "set"
        let scope = request.object?["thread"] == nil ? "workspace" : "thread"
        let keys: Set<String> = setting ? ["action", scope, "coordinator"] : ["action", scope]
        guard let fields = request.object, setting || request["action"] == "clear",
              Set(fields.keys) == keys else {
            throw ConductorError("Use list alone, or set or clear one thread or workspace. Only set takes a coordinator.")
        }
        var target: String?
        if setting {
            guard let reference = request["coordinator"].string?.trimmed, let lead = state.agent(reference),
                  lead.role == .coordinator, !lead.retired, mayRun(lead) else {
                throw ConductorError("Select a local coordinator by path or ID.")
            }
            target = lead.id
        }
        if let reference = fields["thread"]?.string?.trimmed {
            let id: String
            if let source = state.agent(reference), mayRun(source), !source.retired,
               source.role == .worker || source.role == .coordinator {
                id = source.id
            } else if let peer = multiplayer.status.agent(reference), let job = state.remoteJobs?[peer.id],
                      job.machine == peer.machineID, peer.role == .worker {
                id = job.agent
            } else if !setting, routing.threads[reference] != nil {
                // A remote worker can leave the directory before the override is cleared.
                id = reference
            } else {
                throw ConductorError("Select a worker or coordinator thread by path or ID.")
            }
            routing.threads[id] = target
            guard !routing.hasCycle(from: id) else {
                throw ConductorError("A report route cannot point to itself or form a cycle.")
            }
        } else if let id = fields["workspace"]?.string?.trimmed,
                  (!setting && routing.workspaces[id] != nil) ||
                    (state.workspaces.contains { $0.id == id } && !blockedWorkspaces.contains(id)) {
            routing.workspaces[id] = target
        } else {
            throw ConductorError("Select an existing local workspace ID.")
        }
        state.reportRouting = routing
        guard checkpoint() else { throw ConductorError("Could not save report routing.") }
        return routing.json.compact
    }

    private func availableLead(_ id: String?) -> String? {
        guard let id, let lead = state.agents[id], lead.role == .coordinator, !lead.retired,
              !lead.paused, lead.failure == nil, lead.run?.discardOnInterrupt != true, mayRun(lead) else { return nil }
        return id
    }

    /// Resolve once, when a report is created. Changes never replay old reports
    /// or move queued messages. A client-supplied workspace cannot match a local rule.
    func reportLead(for id: String) -> String? {
        guard !isClient, let routes = state.reportRouting else { return nil }
        let source = state.agents[id]
        if let source {
            guard !source.retired, mayRun(source), source.role == .worker || source.role == .coordinator else { return nil }
        } else if state.remoteJobs?[id] == nil { return nil }
        if let thread = availableLead(routes.threads[id]), !routes.hasCycle(from: id) { return thread }
        guard source?.role == .worker, let workspace = source?.workspaceID else { return nil }
        return availableLead(routes.workspaces[workspace])
    }

    /// Stage a wake in the same journal write as the result or terminal state.
    private func stageNotice(_ notice: DispatchMessage, to target: String) {
        state.agents[target]?.queue.append(notice)
        state.agents[target]?.lastActivity = Date()
        if target != Agent.mainID { state.agents[target]?.hasUnread = true }
    }

    func stageWorkerStop(_ author: MessageAuthor, ticket: String?, reason: String,
                         lead: String?, alreadySentTo recipient: String?) {
        guard author.role == AgentRole.worker.rawValue, !isClient else { return }
        let target = lead ?? availableLead(state.settings.workerStopRecipient) ?? Agent.mainID
        guard target != recipient else { return }
        let label = ticket.map { "Ticket \($0)\n" } ?? ""
        var notice = DispatchMessage(label + "Worker \(author.path) stopped. " + reason.limited(1024),
                                     origin: .result, from: author.id, steer: true)
        notice.author = author
        stageNotice(notice, to: target)
    }

    /// Only the original waiting assignment owns this completion. Its signal
    /// must not travel with a report sent to another coordinator, or a queue
    /// there could block the parent indefinitely. Respect a manual hold on either.
    func deliverResult(_ result: DispatchMessage, to recipient: String, parent: String,
                       status: String, fullResult: String? = nil, showInChat: Bool = true) throws {
        var message = result
        if recipient != parent {
            if let assignmentID = result.parentAssignmentID, let owner = state.agents[parent],
               owner.assignment?.id == assignmentID, !owner.retired, mayRun(owner) {
                let path = state.agents[recipient]?.path ?? recipient
                var signal = DispatchMessage(status + " Report delivered to \(path).", origin: .result,
                                             from: result.from, steer: true)
                signal.author = result.author ?? result.from.flatMap { state.agents[$0].map { MessageAuthor($0) } }
                signal.parentAssignmentID = assignmentID
                stageNotice(signal, to: parent)
            }
            message.parentAssignmentID = nil
        }
        try enqueue(message, to: recipient, fullResult: fullResult, showInChat: showInChat)
    }
}

import Foundation

/// Keys are stable project identities, never ephemeral provider thread IDs.
/// Only workers use workspace rules, so only thread edges can form cycles.
struct ReportRouting: Codable, Sendable {
    var threads: [String: [String]]
    var workspaces: [String: [String]]

    init(threads: [String: String] = [:], workspaces: [String: String] = [:]) {
        self.threads = threads.mapValues { [$0] }
        self.workspaces = workspaces.mapValues { [$0] }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func read(_ key: CodingKeys) throws -> [String: [String]] {
            if let old = try? container.decode([String: String].self, forKey: key) {
                return old.mapValues { [$0] }
            }
            return try container.decode([String: [String]].self, forKey: key)
        }
        threads = try read(.threads)
        workspaces = try read(.workspaces)
    }

    func hasCycle(from id: String) -> Bool {
        var active = Set<String>(), done = Set<String>()
        func visit(_ current: String) -> Bool {
            if done.contains(current) { return false }
            guard active.insert(current).inserted else { return true }
            for next in threads[current] ?? [] where visit(next) { return true }
            active.remove(current)
            done.insert(current)
            return false
        }
        return visit(id)
    }

    var json: JSONValue {
        func targets(_ ids: [String]) -> JSONValue {
            ids.count == 1 ? .string(ids[0]) : .array(ids.map(JSONValue.string))
        }
        return ["threads": .object(threads.mapValues(targets)),
                "workspaces": .object(workspaces.mapValues(targets))]
    }
}

extension ProjectEngine {
    func reportRoutingTool(_ request: JSONValue) throws -> String {
        var routing = state.reportRouting ?? ReportRouting()
        if request == ["action": "list"] { return routing.json.compact }
        let setting = request["action"] == "set"
        let scope = request.object?["thread"] == nil ? "workspace" : "thread"
        let field = request.object?["coordinators"] == nil ? "coordinator" : "coordinators"
        let keys: Set<String> = setting ? ["action", scope, field] : ["action", scope]
        guard let fields = request.object, setting || request["action"] == "clear",
              Set(fields.keys) == keys else {
            throw ConductorError("Use list alone, or set or clear one thread or workspace. Only set takes a coordinator.")
        }
        var target: [String]?
        if setting {
            let refs = field == "coordinator" ? [request[field]] : request[field].array ?? []
            guard !refs.isEmpty else { throw ConductorError("Select at least one recipient.") }
            var ids = [String]()
            for ref in refs {
                guard let reference = ref.string?.trimmed, let lead = state.agent(reference),
                      lead.role == .coordinator || (field == "coordinators" && lead.id == Agent.mainID),
                      !lead.retired, mayRun(lead) else {
                    throw ConductorError("Choose local coordinators by path or ID, or include main in coordinators.")
                }
                if !ids.contains(lead.id) { ids.append(lead.id) }
            }
            target = ids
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
        guard let id, let lead = state.agents[id], lead.role.isCoordinator, !lead.retired,
              !lead.paused, lead.failure == nil, lead.run?.discardOnInterrupt != true, mayRun(lead) else { return nil }
        return id
    }

    /// Resolve once, when a report is created. Changes never replay old reports
    /// or move queued messages. A client-supplied workspace cannot match a local rule.
    func reportLeads(for id: String) -> [String] {
        guard !isClient, let routes = state.reportRouting else { return [] }
        let source = state.agents[id]
        if let source {
            guard !source.retired, mayRun(source), source.role == .worker || source.role == .coordinator else { return [] }
        } else if state.remoteJobs?[id] == nil { return [] }
        let targets = (routes.threads[id] ?? []).compactMap { availableLead($0) }
        if !targets.isEmpty, !routes.hasCycle(from: id) { return targets }
        guard source?.role == .worker, let workspace = source?.workspaceID else { return [] }
        return (routes.workspaces[workspace] ?? []).compactMap { availableLead($0) }
    }

    /// Stage a wake in the same journal write as the result or terminal state.
    private func stageNotice(_ notice: DispatchMessage, to target: String) {
        state.agents[target]?.queue.append(notice)
        state.agents[target]?.lastActivity = Date()
        if target != Agent.mainID { state.agents[target]?.hasUnread = true }
    }

    func stageWorkerStop(_ author: MessageAuthor, ticket: String?, reason: String,
                         leads: [String], alreadySentTo recipient: String?) {
        guard author.role == AgentRole.worker.rawValue, !isClient else { return }
        if !leads.isEmpty && recipient != nil { return } // Full result goes to every configured recipient.
        let targets = leads.isEmpty ? [availableLead(state.settings.workerStopRecipient) ?? Agent.mainID] : leads
        let label = ticket.map { "Ticket \($0)\n" } ?? ""
        for target in targets where target != recipient {
            var notice = DispatchMessage(label + "Worker \(author.path) stopped. " + reason.limited(1024),
                                         origin: .result, from: author.id, steer: true)
            notice.author = author
            stageNotice(notice, to: target)
        }
    }

    /// Only the original waiting assignment owns this completion. Its signal
    /// must not travel with a report sent to another coordinator, or a queue
    /// there could block the parent indefinitely. Respect a manual hold on either.
    func deliverResult(_ result: DispatchMessage, to recipient: String, leads: [String], parent: String,
                       status: String, fullResult: String? = nil, showInChat: Bool = true) throws {
        var message = result
        if recipient != parent && !leads.contains(parent) {
            if let assignmentID = result.parentAssignmentID, let owner = state.agents[parent],
               owner.assignment?.id == assignmentID, !owner.retired, mayRun(owner) {
                let path = (leads.isEmpty ? [recipient] : leads).map { state.agents[$0]?.path ?? $0 }.joined(separator: ", ")
                var signal = DispatchMessage(status + " Report delivered to \(path).", origin: .result,
                                             from: result.from, steer: true)
                signal.author = result.author ?? result.from.flatMap { state.agents[$0].map { MessageAuthor($0) } }
                signal.parentAssignmentID = assignmentID
                stageNotice(signal, to: parent)
            }
        }
        if recipient != parent { message.parentAssignmentID = nil }
        let copies = leads.filter { $0 != recipient }.map { target in
            var copy = DispatchMessage(result.text, origin: .result, from: result.from, steer: true)
            copy.author = result.author
            if target == parent { copy.parentAssignmentID = result.parentAssignmentID }
            return (target, copy)
        }
        try enqueue(message, to: recipient, fullResult: fullResult, showInChat: showInChat, copies: copies)
    }
}

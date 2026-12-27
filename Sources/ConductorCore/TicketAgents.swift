/// Ticket ownership survives a turn. An assignment, meanwhile, can span
/// several turns and delegate work to other assignments with their own tickets.
package struct TicketAgents {
    package struct Link: Identifiable {
        package enum Work { case active, queued, assigned }
        package let agent: Agent
        package let work: Work
        package let prompt: String?
        package let needsInput: Bool
        package var remote: (machine: String, status: String, connected: Bool)? = nil
        package var id: String { agent.id }
    }

    private let agents: [String: Agent]
    private var remoteOwners: [String: Link] = [:]
    private var links: [String: [Link]] = [:]

    package init(_ snapshot: ProjectSnapshot) {
        let directory = snapshot.multiplayer
        let joining = directory.mode == .joining && !directory.isRemote
        agents = joining ? [:] : snapshot.state.agents.filter { snapshot.state.isCurrentMember($0.value) }
        let peers = Dictionary(directory.peers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for entry in directory.agents where agents[entry.id] == nil {
            let peer = peers[entry.machineID]
            remoteOwners[entry.id] = Link(agent: entry.agent, work: .assigned, prompt: nil, needsInput: false,
                                          remote: (peer?.name ?? entry.machineID, entry.status, peer?.connected ?? false))
        }
        let approvals = Set(snapshot.approvals.map(\.agentID))
        var assignments: [String: ActiveAssignment] = [:]
        for agent in agents.values {
            if let active = agent.assignment { assignments[active.id] = active }
        }

        for agent in snapshot.state.orderedAgents where agents[agent.id] != nil && !agent.retired {
            // A thread can be working on one ticket while others wait in its
            // queue. Keep the strongest link for each (agent, ticket) pair.
            var seen = Set<String>()
            func add(_ ticketID: String?, parent: String?, work: Link.Work, message: DispatchMessage?) {
                let prompt = message?.origin == .assignment ? message?.text : nil
                let link = Link(agent: agent, work: work, prompt: prompt,
                                needsInput: work == .active && approvals.contains(agent.id))
                if let ticketID, seen.insert(ticketID).inserted {
                    links[ticketID, default: []].append(link)
                }
                // Match dispatch identities, never the thread's permanent parent
                // or checkout. Both can be reused for unrelated work.
                var next = parent
                var visited = Set<String>()
                while let id = next, visited.insert(id).inserted, let assignment = assignments[id] {
                    if let key = assignment.ticketID, seen.insert(key).inserted {
                        links[key, default: []].append(link)
                    }
                    next = assignment.parentAssignmentID
                }
            }

            let run = agent.run?.message
            if agent.assignment != nil || run != nil {
                add(agent.assignment?.ticketID ?? run?.ticketID,
                    parent: agent.assignment?.parentAssignmentID ?? (run?.origin == .assignment ? run?.parentAssignmentID : nil),
                    work: .active, message: run)
            }
            for message in agent.queue where message.origin == .assignment || message.ticketID != nil {
                add(message.ticketID, parent: message.parentAssignmentID, work: .queued, message: message)
            }
        }
    }

    package subscript(ticket: Ticket) -> [Link] {
        var result = links[ticket.id] ?? []
        guard let id = ticket.assignee else { return result }
        guard let owner = agents[id] else {
            if let remote = remoteOwners[id] { result.insert(remote, at: 0) }
            return result
        }
        if let index = result.firstIndex(where: { $0.id == id }) {
            if index != 0 { result.insert(result.remove(at: index), at: 0) }
        } else {
            result.insert(Link(agent: owner, work: .assigned, prompt: nil, needsInput: false), at: 0)
        }
        return result
    }
}

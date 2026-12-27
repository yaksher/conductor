extension Ticket {
    var isOpen: Bool { status != .done && status != .cancelled }
}

/// Advisory only. A dependency-ready ticket can still be a parent, have an
/// owner, or be reserved in a queue even if its assignee changed on disk.
struct SchedulingOverview: Hashable {
    var busyCoordinators = 0
    var queuedCoordinators = 0
    var spareCoordinators = 0
    var busyWorkers: Int
    var queuedWorkers = 0
    var spareWorkers: Int
    var remoteReservations: Int
    var reservedTickets = 0
    var waitingOnDependencies = 0
    var readyLeaves = [String]()
    var review = [String]()
    var holds = [String]()

    static let guidance = """
    Review results as they arrive. After ticket changes and before yielding, recheck project_tasks ready and \
    project_agents, paging as needed. Verify dependencies, ownership, queues and overlapping work with the owning \
    coordinators. Use coordinators for independent workstreams. Batch independent, already authorized, unassigned \
    leaves within your scope with project_batch and project_dispatch, even while other workers are busy. \
    spareAfterQueue counts worker slots. spareCoordinatorsAfterQueue counts coordinator slots. \
    Tickets and spare slots grant no authorization. Respect approvals, model eligibility and concurrency limits. \
    Leave slots unused when necessary. Never duplicate work, poll or override a manual pause or stop.
    """

    func summary(limit: Int = 16) -> JSONValue {
        func group(_ ids: [String]) -> JSONValue {
            ["count": .int(ids.count), "ids": .array(ids.prefix(limit).map(JSONValue.string))]
        }
        return [
            "busyCoordinators": .int(busyCoordinators), "queuedCoordinators": .int(queuedCoordinators),
            "spareCoordinatorsAfterQueue": .int(spareCoordinators),
            "busyWorkers": .int(busyWorkers), "queuedWorkers": .int(queuedWorkers),
            "spareAfterQueue": .int(spareWorkers), "remoteReservations": .int(remoteReservations),
            "reservedTickets": .int(reservedTickets), "waitingOnDependencies": .int(waitingOnDependencies),
            "readyLeaves": group(readyLeaves), "review": group(review), "holds": group(holds)
        ]
    }
}

extension ProjectEngine {
    func schedulingOverview() -> SchedulingOverview {
        let live = state.liveWorkers
        var result = SchedulingOverview(busyCoordinators: state.liveCoordinators, busyWorkers: live, spareWorkers: 0,
                                        remoteReservations: state.remoteJobs?.count ?? 0)
        var reserved = Set(state.remoteJobs?.values.compactMap(\.ticket) ?? [])
        var held = Set<String>()
        for agent in state.agents.values where !agent.retired && mayRun(agent) {
            let unavailable = agent.paused || agent.failure != nil || agent.run?.interrupting == true ||
                agent.workspaceID.map(blockedWorkspaces.contains) == true
            let links = [agent.assignment?.ticketID, agent.run?.message.ticketID, agent.run?.steering?.ticketID]
                .compactMap { $0 } + agent.queue.compactMap(\.ticketID)
            reserved.formUnion(links)
            if unavailable { held.formUnion(links) }
            // The pump can start at most one turn per idle thread. Active
            // threads, including those still opening, already own their slot.
            if !unavailable, agent.run == nil, agent.role == .worker || agent.role == .coordinator,
               agent.queue.contains(where: { runnable($0, for: agent) }) {
                if agent.role == .coordinator { result.queuedCoordinators += 1 }
                else { result.queuedWorkers += 1 }
            }
        }
        result.spareWorkers = max(0, state.settings.maxWorkers - live - result.queuedWorkers)
        result.spareCoordinators = max(0, state.settings.maxCoordinators - result.busyCoordinators - result.queuedCoordinators)
        let parents = Set(tickets.compactMap(\.parentID))
        // Keep the canonical creation/ID order. Only truncate after scanning
        // the entire backlog, independently of the agent and ticket pages.
        for ticket in tickets where ticket.isOpen {
            let id = ticket.id
            if ticket.status == .blocked || held.contains(id) {
                result.holds.append(id)
            } else if ticket.status == .review {
                result.review.append(id)
            } else if reserved.contains(id) {
                result.reservedTickets += 1
            } else if ticket.assignee != nil || ticket.status == .inProgress {
                // Stopping a worker can clear its run and assignment while
                // leaving the ticket assigned. Never suggest restarting it.
                result.holds.append(id)
            } else if ticket.dependencies.contains(where: { ticketByID[$0]?.status != .done }) {
                result.waitingOnDependencies += 1
            } else if ticket.status == .todo && !parents.contains(id) {
                result.readyLeaves.append(id)
            }
        }
        return result
    }
}

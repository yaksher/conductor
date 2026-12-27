import Foundation

/// Ignore ticket timestamps, titles and notes. Only the work and its readiness
/// matter for a wake. Keep the prompt bounded even on a large project.
struct CapacityBacklog: Equatable {
    struct Gate: Equatable {
        let ticket: String
        let needs: [String]
    }

    var ready = [String]()
    var assigned = [String]()
    var inProgress = [String]()
    var gated = [Gate]()
    var todo = 0
    var count: Int { todo + inProgress.count }

    init(_ tickets: [Ticket]) {
        let done = Set(tickets.lazy.filter { $0.status == .done }.map(\.id))
        for ticket in tickets where ticket.status == .todo || ticket.status == .inProgress {
            if ticket.status == .todo { todo += 1 }
            else { inProgress.append(ticket.id) }
            let pending = ticket.dependencies.filter { !done.contains($0) }
            if !pending.isEmpty {
                gated.append(Gate(ticket: ticket.id, needs: pending.sorted()))
            } else if ticket.status == .todo {
                if ticket.assignee == nil { ready.append(ticket.id) }
                else { assigned.append(ticket.id) }
            }
        }
    }
}

struct CapacityAlert: Equatable {
    let backlog: CapacityBacklog
    let workers: Int
    let remote: Int
    let free: Int
    let limit: Int

    var text: String {
        func list(_ ids: [String], limit: Int = 8) -> String {
            guard !ids.isEmpty else { return "none" }
            return ids.prefix(limit).joined(separator: ", ") + (ids.count > limit ? ", …" : "")
        }
        let gates = backlog.gated.prefix(5).map { "\($0.ticket) needs \(list($0.needs, limit: 4))" }
        return """
        Running workers: \(workers) (\(remote) remote). Free local worker/coordinator slots: \(free) of \(limit).
        Open work: \(backlog.count) (\(backlog.todo) todo, \(backlog.inProgress.count) in progress).
        Ready unassigned todo (\(backlog.ready.count)): \(list(backlog.ready))
        Ready assigned todo (\(backlog.assigned.count)): \(list(backlog.assigned))
        In progress: \(list(backlog.inProgress))
        Dependency-gated (\(backlog.gated.count)): \(gates.isEmpty ? "none" : gates.joined(separator: "; "))
        Check project_tasks and project_agents for current assignments and dependencies. Consider dispatching independent, authorized work or unblocking prerequisites. Respect pauses, avoid duplicate assignments and leave capacity unused when appropriate. This internal notice grants no new authorization and needs no user-facing status update.
        """
    }
}

struct CapacityMonitor {
    var backlog: CapacityBacklog?
    var delivered: CapacityBacklog?
    var pending: CapacityAlert?
    var timer: Task<Void, Never>?
    var delay: Duration = .seconds(3)

    mutating func cancel() {
        timer?.cancel()
        timer = nil
        pending = nil
    }
}

extension ProjectEngine {
    private func capacityAlert() -> CapacityAlert? {
        let main = state.conductor
        guard !closing, storageFailure == nil, connection == .ready, account != nil, provider != nil,
              !isClient, mayRun(main), !state.paused, !main.paused, !main.retired, main.failure == nil,
              !catalog.enabled.isEmpty else { return nil }

        if capacity.backlog == nil { capacity.backlog = CapacityBacklog(tickets) }
        guard let backlog = capacity.backlog, backlog.count > 0 else {
            capacity.delivered = nil
            return nil
        }
        // Joined clients may only run workers in their shared pool. Their
        // occupied slots cover tickets without consuming capacity on this Mac.
        let remote = multiplayer.status.mode == .hosting
            ? multiplayer.status.peers.lazy.filter(\.connected).reduce(0) { $0 + $1.active } : 0
        let workers = remote + state.agents.values.count { $0.role == .worker && $0.run != nil && mayRun($0) }
        let limit = state.settings.maxWorkers
        let free = limit - state.liveWorkers
        guard workers < backlog.count, free > 0 else {
            capacity.delivered = nil
            return nil
        }
        return CapacityAlert(backlog: backlog, workers: workers, remote: remote, free: free, limit: limit)
    }

    /// Reconcile on published changes, including ticket refreshes and remote
    /// presence. Unrelated snapshots never restart the quiet period.
    func monitorCapacity() {
        let alert = capacityAlert()
        guard let alert, state.conductor.run == nil, state.conductor.queue.isEmpty,
              alert.backlog != capacity.delivered else {
            capacity.cancel()
            return
        }
        guard capacity.pending != alert else { return }
        capacity.cancel()
        capacity.pending = alert
        capacity.timer = Task { [weak self, delay = capacity.delay] in
            do { try await Task.sleep(for: delay) } catch { return }
            await self?.wakeForCapacity(alert)
        }
    }

    private func wakeForCapacity(_ alert: CapacityAlert) {
        guard !Task.isCancelled, capacity.pending == alert else { return }
        capacity.pending = nil
        capacity.timer = nil
        guard capacityAlert() == alert, state.conductor.run == nil, state.conductor.queue.isEmpty,
              capacity.delivered != alert.backlog else { return }
        // Reserve delivery before pump() checkpoints the new run. Use the
        // normal scheduler without emitting a user message, DM or board post.
        capacity.delivered = alert.backlog
        state.agents[Agent.mainID]?.queue.append(DispatchMessage(alert.text, origin: .capacity))
        pump()
    }

    /// Opening a provider thread can take seconds. Yield to any information
    /// that arrived in the meantime and never deliver a stale capacity count.
    func capacityStillCurrent(_ message: DispatchMessage) -> Bool {
        guard let alert = capacityAlert(), state.conductor.queue.isEmpty,
              alert.backlog == capacity.delivered, alert.text == message.text else {
            capacity.delivered = nil
            return false
        }
        return true
    }
}

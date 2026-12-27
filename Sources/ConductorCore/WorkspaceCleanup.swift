import Foundation

extension ProjectEngine {
    private var canCleanWorkspaces: Bool {
        !Task.isCancelled && !closing && !state.paused && storageFailure == nil &&
        multiplayer.status.mode == .solo && !multiplayer.hosting && state.participation == nil &&
        state.remoteJobs?.isEmpty != false && state.pendingResults?.isEmpty != false
    }

    private func isComplete(_ tree: Workspace, tickets: [Ticket]) -> Bool {
        guard state.workspaces.contains(tree), !blockedWorkspaces.contains(tree.id),
              !sideWorkspaceUsers.values.contains(tree.id) else { return false }
        var hasWorker = false
        for agent in state.agents.values where agent.workspaceID == tree.id {
            guard agent.multiplayerSession == nil, agent.multiplayerJob == nil,
                  agent.run == nil, agent.assignment == nil, agent.queue.isEmpty,
                  !agent.paused, agent.failure == nil,
                  !approvals.contains(where: { $0.agentID == agent.id }),
                  !state.schedules.contains(where: { $0.enabled && $0.agentID == agent.id }) else { return false }
            if agent.role == .worker {
                let assigned = tickets.filter { $0.assignee == agent.id }
                guard !assigned.isEmpty, assigned.allSatisfy({ $0.status == .done }) else { return false }
                hasWorker = true
            }
        }
        return hasWorker
    }

    /// Retry ineligible checkouts on later ticks, including after an external merge.
    func cleanCompletedWorkspaces() async {
        // Inspect disk tickets without reconciling or dropping queued work as
        // a side effect of a scan (the user may have switched branches).
        guard canCleanWorkspaces, !state.workspaces.isEmpty, let stored = try? ticketStore.load() else { return }
        for tree in state.workspaces {
            guard canCleanWorkspaces else { return }
            guard isComplete(tree, tickets: stored) else { continue }
            // Keep the recurring scan of dirty or unmerged trees off the dispatcher.
            let ready = await Task.detached(priority: .utility) { [worktrees] in
                worktrees.canRemoveMerged(tree.git)
            }.value
            guard ready, canCleanWorkspaces, let latest = try? ticketStore.load(),
                  isComplete(tree, tickets: latest) else { continue }
            // No actor suspension between the final eligibility check, Git's
            // independent revalidation and retirement. A new assignment, pause
            // or side read during inspection must keep the checkout alive.
            do {
                try worktrees.remove(path: tree.git.path, mergedWorkspace: tree.git)
                retireWorkspace(tree.id)
            } catch { continue }
        }
    }
}

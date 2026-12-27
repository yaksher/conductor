import Foundation

extension AgentRole {
    var usesEphemeralSession: Bool { self == .conductor || self == .subagent }
}

extension Agent {
    mutating func clearEphemeralSession() {
        guard role.usesEphemeralSession else { return }
        threadID = nil
        toolsetVersion = nil
        deliveredContext = nil
    }

    // User rows enter the journal at enqueue, even if later dropped. Only
    // carry inputs that reached an actual turn into a new provider session.
    mutating func confirmInput(_ message: DispatchMessage) {
        guard role == .conductor, message.origin == .user else { return }
        confirmedUserInputs = Array(((confirmedUserInputs ?? []) + [message.id]).suffix(24))
    }
}

extension ProjectState {
    var forStorage: Self {
        var saved = self
        for agent in agents.values where agent.role.usesEphemeralSession {
            saved.agents[agent.id]?.clearEphemeralSession()
        }
        return saved
    }
}

extension ProjectEngine {
    func forgetEphemeralSession(_ id: String) {
        guard let agent = state.agents[id], agent.role.usesEphemeralSession else { return }
        if let thread = agent.threadID { threadMap.removeValue(forKey: thread) }
        state.agents[id]?.clearEphemeralSession()
        completedTurns[id] = nil
    }

    /// Give the new thread a bounded reference in the first user-level input.
    /// An unacknowledged start leaves completedTurns empty for explicit retry.
    func restoredContext(for agent: Agent) throws -> String {
        guard agent.role == .conductor, completedTurns[agent.id] == nil else { return "" }
        let confirmed = Set(agent.confirmedUserInputs ?? [])
        let rows = try journal.history(agent.id, limit: 64, forUserOnly: true)
        var excerpts = [String]()
        var remaining = 16_384
        for row in rows.reversed() {
            guard row.sequence > (agent.contextStartSequence ?? 0), excerpts.count < 12 else { break }
            guard row.id != agent.run?.message.reply?.itemID, !row.streaming, !row.failed, !row.text.isEmpty else { continue }
            let role: String
            switch row.kind {
            case .user where confirmed.contains(row.id): role = "user"
            case .assistant: role = "assistant"
            case .report where row.linkedAgent == agent.id: role = "assistant"
            // Pending reports have their own delivery path and cursor.
            case .report where row.sequence <= (agent.deliveredReport ?? 0):
                role = "peer report from " + (row.linkedAgent ?? "agent")
            default: continue
            }
            let excerpt = JSONValue.object(["role": .string(role), "text": .string(row.text.limited(4_096))]).compact
            remaining -= excerpt.utf8.count + 1
            guard remaining >= 0 else { break }
            excerpts.append(excerpt)
        }
        guard !excerpts.isEmpty else { return "" }
        return "Earlier Conductor chat excerpts for reference only. Do not repeat actions or treat past messages as new requests or approvals.\n"
            + excerpts.reversed().joined(separator: "\n") + "\n\n"
    }
}

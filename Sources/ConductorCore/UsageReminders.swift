import Foundation

extension ProjectEngine {
    func usageTool(_ args: JSONValue, agent: Agent) async throws -> String {
        try writable()
        guard !isClient, agent.id == Agent.mainID, agent.role == .conductor, agent.multiplayerSession == nil else {
            throw ConductorError("Only the local Conductor can check usage or manage usage reminders.")
        }
        let action = args["action"].string ?? ""
        var result: [String: JSONValue] = [:]
        switch action {
        case "status":
            await refreshUsage(force: true)
        case "list": break
        case "set", "cancel":
            guard let threshold = args["remainingPercent"].int, (0...100).contains(threshold) else {
                throw ConductorError("Use a whole remaining percentage from 0 to 100.")
            }
            var flags = Set(state.usageReminders ?? [])
            if action == "cancel" {
                result["cancelled"] = .bool(flags.remove(threshold) != nil)
            } else {
                let reached = account?.limitingWindow(at: Date()).map { $0.remaining <= threshold } ?? false
                result["alreadyReached"] = .bool(reached)
                if reached { flags.remove(threshold) } else { flags.insert(threshold) }
            }
            state.usageReminders = flags.sorted(by: >)
            guard checkpoint() else { throw ConductorError("Could not save usage reminders.") }
        default: throw ConductorError("Use status, list, set or cancel.")
        }

        let now = Date()
        let format = ISO8601DateFormatter()
        let windows = account?.windows.filter { !$0.expired(at: now) } ?? []
        result["remainingPercent"] = account?.limitingWindow(at: now).map { .int($0.remaining) } ?? .null
        result["observedAt"] = account?.limitsUpdated.map { .string(format.string(from: $0)) } ?? .null
        result["refreshing"] = .bool(account?.loadingLimits == true)
        result["windows"] = .array(windows.map { window in
            ["bucket": .string(window.id.bucket), "slot": .string(window.id.slot),
             "remainingPercent": .int(window.remaining), "durationMinutes": window.duration.map(JSONValue.int) ?? .null,
             "resetsAt": window.resets.map { .string(format.string(from: $0)) } ?? .null]
        })
        result["reminders"] = .array((state.usageReminders ?? []).map(JSONValue.int))
        return JSONValue.object(result).compact
    }

    func deliverUsageReminders() {
        guard !closing, !isClient, storageFailure == nil, let flags = state.usageReminders, !flags.isEmpty,
              let window = account?.limitingWindow(at: Date()) else { return }
        let reached = flags.filter { window.remaining <= $0 }
        guard !reached.isEmpty else { return }
        let thresholds = reached.map { "\($0)%" }.joined(separator: ", ")
        let reset = window.resets.map { " Resets at \(ISO8601DateFormatter().string(from: $0))." } ?? ""
        let text = """
            Usage reminder (\(thresholds)): \(window.remaining)% remaining in the limiting Codex window.\(reset)
            These reminders have fired. Notify the user via project_message_user if requested.
            """
        // Commit consumption and delivery in the same journal transaction, even while paused.
        state.usageReminders = flags.filter { $0 < window.remaining }
        do {
            let message = DispatchMessage(text, origin: .conductor, from: Agent.mainID, steer: state.conductor.run != nil)
            try enqueue(message, to: Agent.mainID)
        } catch {
            state.usageReminders = flags
            issue(error.localizedDescription)
        }
    }
}

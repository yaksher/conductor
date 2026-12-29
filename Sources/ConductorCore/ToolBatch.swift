import Foundation

extension ProjectEngine {
    /// Only project tools can be batched. Codex continues to own all shell,
    /// network, permission and approval handling for the original thread.
    func performBatch(_ args: JSONValue, caller: ToolCall, agent: Agent, widgetRun: UUID? = nil) async throws -> String {
        guard let list = args["calls"].array, (1...16).contains(list.count),
              args["parallel"] == .null || args["parallel"].bool != nil else {
            throw ConductorError("Supply 1–16 calls and an optional boolean parallel flag.")
        }
        // Preflight the entire envelope before the first side effect. Every
        // operation then rechecks the caller's role and exact live turn.
        let allowed = Set(ProjectTools.definitions(for: agent).map(\.name)).subtracting(["project_batch"])
        let calls = try list.enumerated().map { index, item -> ToolCall in
            guard let name = item["tool"].string, allowed.contains(name), item["arguments"].object != nil else {
                throw ConductorError("Call \(index + 1) needs an available project tool and an arguments object. Nested batches are unavailable.")
            }
            return ToolCall(id: caller.id, threadID: caller.threadID, turnID: caller.turnID,
                            name: name, arguments: item["arguments"])
        }

        var replies = calls.map { JSONValue.object(["tool": .string($0.name), "skipped": true]) }
        if args["parallel"].bool == true {
            // Bound independent worktree creation and diff inspection. Running
            // agents started by calls still share the project's concurrency cap.
            await withTaskGroup(of: (Int, JSONValue).self) { group in
                var next = 0
                func submit(_ index: Int) {
                    group.addTask {
                        (index, await self.batchReply(calls[index], agentID: agent.id, widgetRun: widgetRun))
                    }
                }
                while next < min(4, calls.count) { submit(next); next += 1 }
                while let (index, result) = await group.next() {
                    replies[index] = result
                    if next < calls.count && !Task.isCancelled { submit(next); next += 1 }
                }
            }
        } else {
            for (index, call) in calls.enumerated() {
                replies[index] = await batchReply(call, agentID: agent.id, widgetRun: widgetRun)
                if replies[index]["ok"] != true { break }
            }
        }
        return JSONValue.array(replies).compact
    }

    private func batchReply(_ call: ToolCall, agentID: String, widgetRun: UUID?) async -> JSONValue {
        do {
            try Task.checkCancellation()
            let text: String
            if let widgetRun { text = try await widgetCall(widgetRun, name: call.name, args: call.arguments) }
            else { text = try await perform(call, agentID: agentID) }
            var reply: JSONValue = ["tool": .string(call.name), "ok": true]
            // A single wide read must not crowd out the outcome of later
            // writes. Keep JSON structured and make truncation explicit.
            if text.utf8.count > 48 * 1024 {
                reply["preview"] = .string(text.limited(48 * 1024))
                reply["truncated"] = true
                reply["hint"] = "Use a narrower query or a separate read for the full response."
            } else if text.first == "{" || text.first == "[",
                      let value = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) {
                reply["result"] = value
            } else {
                reply["result"] = .string(text)
            }
            return reply
        } catch {
            return ["tool": .string(call.name), "ok": false, "error": .string(error.localizedDescription)]
        }
    }
}

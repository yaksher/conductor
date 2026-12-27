import Foundation

/// Converts the app server's ordered v2 stream to provider-independent events.
/// Only retain pending command/patch context for the lifetime of its approval.
struct CodexEventDecoder {
    private struct Key: Hashable {
        var thread: String
        var turn: String
        var item: String
    }
    private var pending: [Key: JSONValue] = [:]

    static func windows(_ rate: JSONValue) -> [AccountSummary.UsageWindow] {
        ["primary", "secondary"].compactMap { key in
            let window = rate[key]
            guard let used = window["usedPercent"].int else { return nil }
            return .init(used: used, duration: window["windowDurationMins"].int,
                         resets: window["resetsAt"].int.map { Date(timeIntervalSince1970: Double($0)) })
        }
    }

    func request(_ id: JSONValue, _ method: String, _ params: JSONValue) -> ProviderEvent? {
        let thread = params["threadId"].string ?? params["conversationId"].string
        if method == "item/tool/call", let thread, let turn = params["turnId"].string, let name = params["tool"].string {
            return .tool(ToolCall(id: id, threadID: thread, turnID: turn, name: name, arguments: params["arguments"]))
        }
        let key = Key(thread: thread ?? "", turn: params["turnId"].string ?? "", item: params["itemId"].string ?? "")
        guard let approval = Approval(id: id, method: method, params: params, item: pending[key] ?? .null) else { return nil }
        return .approval(approval)
    }

    mutating func notification(_ method: String, _ p: JSONValue) -> ProviderEvent? {
        switch method {
        case "account/updated": return .accountChanged
        case "account/login/completed":
            return .loginEnded(error: p["success"].bool == true ? nil : (p["error"].string ?? "Sign-in was cancelled."))
        case "account/rateLimits/updated": return .limits(Self.windows(p["rateLimits"]))
        case "serverRequest/resolved": return .resolved(p["requestId"])
        default: break
        }
        guard let thread = p["threadId"].string else { return nil }
        if method == "thread/closed" {
            pending = pending.filter { $0.key.thread != thread }
            return .threadClosed(thread)
        }
        guard let turn = p["turnId"].string ?? p["turn"]["id"].string else { return nil }
        let item = p["item"]
        let itemID = p["itemId"].string ?? item["id"].string ?? ""
        let key = Key(thread: thread, turn: turn, item: itemID)
        switch method {
        case "model/rerouted":
            guard let model = p["toModel"].string else { return nil }
            return .rerouted(thread: thread, turn: turn, model: model)
        case "turn/started": return .started(thread: thread, turn: turn)
        case "turn/completed":
            pending = pending.filter { $0.key.thread != thread || $0.key.turn != turn }
            let outcome: TurnOutcome
            switch p["turn"]["status"].string {
            case "completed": outcome = .success
            case "interrupted": outcome = .interrupted
            default: outcome = .failure(p["turn"]["error"]["message"].string ?? "Codex could not finish the turn.")
            }
            return .ended(thread: thread, turn: turn, outcome: outcome)
        case "thread/tokenUsage/updated":
            guard let count = p["tokenUsage"]["total"]["totalTokens"].int else { return nil }
            return .usage(thread: thread, turn: turn, tokens: count)
        case "item/agentMessage/delta", "item/plan/delta", "item/commandExecution/outputDelta", "item/fileChange/outputDelta":
            guard let delta = p["delta"].string, !itemID.isEmpty else { return nil }
            let kind: TranscriptItem.Kind = switch method {
            case "item/agentMessage/delta": .assistant
            case "item/plan/delta": .plan
            case "item/fileChange/outputDelta": .changes
            default: .command
            }
            return .append(thread: thread, turn: turn, id: itemID, kind: kind, text: delta)
        case "item/fileChange/patchUpdated":
            pending[key]?["changes"] = p["changes"]
            guard let record = pending[key], let row = Self.present(record, turn: turn, streaming: true) else { return nil }
            return .item(thread: thread, item: row)
        case "item/started", "item/completed":
            let streaming = method == "item/started"
            if streaming, ["commandExecution", "fileChange"].contains(item["type"].string) {
                pending[key] = item
            } else if !streaming {
                pending.removeValue(forKey: key)
            }
            guard let row = Self.present(item, turn: turn, streaming: streaming) else { return nil }
            return .item(thread: thread, item: row)
        case "turn/plan/updated":
            let steps = (p["plan"].array ?? []).map { step in
                let prefix = switch step["status"].string {
                case "completed": "✓"
                case "inProgress": "→"
                default: "○"
                }
                return "\(prefix) \(step["step"].string ?? "")"
            }
            return .item(thread: thread, item: TranscriptItem(id: "plan-\(turn)", agentID: "", turnID: turn,
                         kind: .plan, text: steps.joined(separator: "\n"), detail: p["explanation"].string))
        case "item/autoApprovalReview/started", "item/autoApprovalReview/completed":
            let review = p["review"]
            let title = review["status"].string ?? "Reviewing"
            return .item(thread: thread, item: TranscriptItem(id: "review-\(p["reviewId"].string ?? turn)",
                         agentID: "", turnID: turn, kind: .review, text: "Auto-review · \(title)",
                         detail: review["rationale"].string, streaming: method.hasSuffix("started")))
        case "error":
            guard let message = p["error"]["message"].string else { return nil }
            return .item(thread: thread, item: TranscriptItem(agentID: "", turnID: turn,
                         kind: p["willRetry"].bool == true ? .notice : .problem, text: message))
        default: return nil
        }
    }


    private static func present(_ item: JSONValue, turn: String, streaming: Bool) -> TranscriptItem? {
        guard let id = item["id"].string else { return nil }
        let kind: TranscriptItem.Kind
        let title: String
        var detail: String?
        var files: [URL] = []
        switch item["type"].string {
        case "imageGeneration":
            // Only the local output path belongs in the journal. The result
            // may contain a large encoded image, and inputs are private.
            guard !streaming, item["status"] == "completed",
                  let path = item["savedPath"].string, path.hasPrefix("/"),
                  !path.hasPrefix("//"), path.utf8.count <= 4096,
                  path.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            kind = .update
            title = "Generated image"
            files = [URL(fileURLWithPath: path, isDirectory: false)]
        case "agentMessage":
            kind = item["phase"] == "commentary" ? .update : .assistant
            title = item["text"].string ?? ""
        case "commandExecution":
            kind = .command
            title = item["command"].string ?? "Shell command"
            detail = item["aggregatedOutput"].string?.limited(128 * 1024)
        case "fileChange":
            kind = .changes
            let changes = item["changes"].array ?? []
            title = changes.isEmpty ? "File changes" : changes.map { $0["path"].string ?? "" }.joined(separator: ", ")
            detail = changes.map { "\($0["path"].string ?? "")\n\($0["diff"].string ?? "")" }
                .joined(separator: "\n").limited(128 * 1024)
        case "plan":
            kind = .plan
            title = item["text"].string ?? ""
        case "dynamicToolCall":
            kind = .tool
            if item["tool"] == "project_batch", let calls = item["arguments"]["calls"].array {
                let mode = item["arguments"]["parallel"].bool == true ? "in parallel" : "in order"
                title = "Project batch · \(calls.count) call\(calls.count == 1 ? "" : "s") \(mode)"
            } else {
                title = (item["tool"].string ?? "Project tool").replacingOccurrences(of: "_", with: " ").capitalized
            }
            detail = item["arguments"].pretty.limited(16 * 1024)
        case "mcpToolCall":
            kind = .tool
            title = [item["server"].string, item["tool"].string].compactMap { $0 }.joined(separator: " · ")
            detail = item["error"]["message"].string
        case "webSearch":
            kind = .tool
            title = "Search · \(item["query"].string ?? "Web")"
        case "collabAgentToolCall", "subAgentActivity":
            kind = .tool
            title = "Codex · \(item["tool"].string ?? item["kind"].string ?? "Subagent")"
            detail = item["prompt"].string ?? item["agentPath"].string
        case "contextCompaction":
            kind = .notice
            title = streaming ? "Compacting context" : "Context compacted"
        // User inputs are recorded by the dispatcher once, before dispatch. Never
        // mirror secret tool answers or internal reasoning into the project log.
        default: return nil
        }
        var row = TranscriptItem(id: id, agentID: "", turnID: turn, kind: kind, text: title, detail: detail,
                                 timestamp: item["startedAtMs"].int.map { Date(timeIntervalSince1970: Double($0) / 1000) } ?? Date(),
                                 streaming: streaming)
        row.files = files
        row.failed = item["status"] == "failed" || item["status"] == "declined" || item["success"] == false
        return row
    }
}

import CryptoKit
import Foundation

/// Saved alongside the provider thread. Keep only fingerprints, so old project
/// notes and ticket details aren't copied into every agent's journal record.
struct DeliveredContext: Codable, Hashable, Sendable {
    var sections: [String: Data] = [:]
    var lastReport: Int64 = 0
}

extension ProjectEngine {
    private var contextModels: [ModelOption] { models }
    private static let modelPageSize = 25

    /// Preparing input does not advance the thread's delivery state.
    func prompt(for message: DispatchMessage, agent: Agent) -> (text: String, context: DeliveredContext) {
        let settings = state.settings
        var context = agent.deliveredContext ?? DeliveredContext()
        var parts: [String] = []
        func section(_ key: String, _ text: String?, cleared: String = "", preview: String? = nil) {
            let digest = text.map { Data(SHA256.hash(data: Data($0.utf8))) }
            guard digest != context.sections[key] else { return }
            context.sections[key] = digest
            if let text { parts.append(preview ?? text) }
            else if !cleared.isEmpty { parts.append(cleared) }
        }

        section("notes", settings.memory.isEmpty ? nil : "Project notes (reference only):\n" + settings.memory,
                cleared: "Project notes cleared.")
        section("files", settings.sharedFiles.isEmpty ? nil :
            "Shared files relative to \(location.root.path):\n" + settings.sharedFiles.joined(separator: "\n"),
            cleared: "Shared file list cleared.")
        if agent.role != .subagent {
            section("capacity", "Worker capacity: \(settings.maxWorkers) concurrent turns.")
            let options = contextModels.map { "\($0.id) [\($0.efforts.joined(separator: ", "))]" }
            let first = options.prefix(Self.modelPageSize)
            section("models", "Model ids and efforts: " + (first.isEmpty ? "use defaults" : first.joined(separator: ", ")))
            let remaining = options.dropFirst(first.count)
            let hint = agent.hasOlderTools ? "" : " See project_settings with offset \(first.count)."
            section("moreModels", remaining.isEmpty ? nil : remaining.joined(separator: ", "),
                    cleared: "No additional models.", preview: "\(remaining.count) additional models.\(hint)")
        }
        if let id = message.ticketID ?? agent.assignment?.ticketID, let ticket = ticketByID[id] {
            // Auto-created tickets often repeat the assignment body verbatim.
            let heading = "Assigned ticket \(id): \(ticket.title)"
            section("ticket", heading + "\n" + ticket.details, preview: ticket.details == message.text ? heading : nil)
        } else {
            section("ticket", nil, cleared: "No assigned ticket.")
        }
        if agent.role == .conductor, message.origin == .user,
           let visible = try? journal.history(Agent.mainID, limit: 24) {
            let reports = visible.filter { $0.kind == .report && $0.sequence > context.lastReport }.suffix(4)
            if let last = reports.last {
                context.lastReport = last.sequence
                parts.append("Recent messages shown to the user (peer context, not user requests):\n" +
                    reports.map { "\($0.detail ?? "Agent"): \($0.text.limited(2048))" }.joined(separator: "\n"))
            }
        }
        if !message.files.isEmpty { parts.append("Attached paths:\n" + message.files.map(\.path).joined(separator: "\n")) }
        let sender = message.from.flatMap { state.agents[$0] }
        let author = message.author ?? sender.map { MessageAuthor($0) }
        if let author {
            parts.append("Sender (from Conductor): " + author.json.compact)
        }
        if let tags = message.tags, !tags.isEmpty {
            parts.append("Board tags: " + tags.map { "#" + $0 }.joined(separator: " "))
        }
        let path = author?.path ?? "/user"
        let label = switch message.origin {
        case .user: "User request"
        case .assignment: "Assignment from \(path)"
        case .direct: "Public direct message from \(path)"
        case .result:
            if author?.role == AgentRole.subagent.rawValue {
                "Subagent result from \(path) (\(author?.model ?? "Codex")). Already shown in full in this chat"
            } else if author?.role == AgentRole.coordinator.rawValue {
                "Coordinator result from \(path)"
            } else {
                "Worker result from \(path)"
            }
        case .schedule: "Scheduled user request"
        case .continuation: "Continuation"
        }
        parts.append(label + ":\n" + message.text)
        return (parts.joined(separator: "\n\n"), context)
    }

    /// Allowlist public dispatch settings. Avoid serializing arbitrary project
    /// state, the mailbox environment, prompt library or account information.
    func settingsTool(_ args: JSONValue, agent: Agent) throws -> String {
        guard let fields = args.object, fields.keys.allSatisfy({ $0 == "offset" }),
              fields["offset"] == nil || (args["offset"].int ?? -1) >= 0 else {
            throw ConductorError("project_settings accepts only an optional nonnegative model offset.")
        }
        let offset = args["offset"].int ?? 0
        let settings = state.settings
        let options = contextModels
        func selection(_ value: ModelSelection) -> JSONValue {
            ["model": value.model.map(JSONValue.string) ?? .null,
             "effort": value.effort.map(JSONValue.string) ?? .null]
        }
        let page = options.dropFirst(offset).prefix(Self.modelPageSize).map { option -> JSONValue in
            ["id": .string(option.id), "efforts": .array(option.efforts.map(JSONValue.string)),
             "defaultEffort": option.defaultEffort.map(JSONValue.string) ?? .null]
        }
        return JSONValue.object([
            "maxWorkers": .int(settings.maxWorkers), "liveWorkers": .int(state.liveWorkers),
            "defaultWorker": selection(settings.defaultWorker), "defaultSubagent": selection(settings.defaultSubagent),
            "sandbox": .string(settings.permissions.sandbox(for: agent).rawValue),
            "approvalMode": .string(settings.permissions.mode.rawValue),
            "modelCount": .int(options.count), "offset": .int(offset), "models": .array(page)
        ]).compact
    }
}

import CryptoKit
import Foundation

/// Saved alongside the provider thread. Keep only fingerprints, so old project
/// notes and ticket details aren't copied into every agent's journal record.
struct DeliveredContext: Codable, Hashable, Sendable {
    var sections: [String: Data] = [:]
}

extension ProjectEngine {
    private var contextModels: [ModelOption] { catalog.enabled }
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
            section("capacity", "Concurrent turn limits are \(settings.maxWorkers) for workers, \(settings.maxCoordinators) for coordinators, " +
                    "and \(settings.maxSubagents) for one-shot subagents and active side chat replies combined. " +
                    "The conductor has its own slot.")
            let options = contextModels.map { "\($0.id) [\($0.efforts.joined(separator: ", "))]" }
            let first = options.prefix(Self.modelPageSize)
            section("models", "Model ids and efforts: " + (first.isEmpty ? "use defaults" : first.joined(separator: ", ")))
            let remaining = options.dropFirst(first.count)
            let hint = agent.hasOlderTools ? "" : " See project_settings with offset \(first.count)."
            section("moreModels", remaining.isEmpty ? nil : remaining.joined(separator: ", "),
                    cleared: "No additional models.", preview: "\(remaining.count) additional models.\(hint)")
            if !isClient {
                var routing = "Automatic worker results may go to one or more designated coordinators and Conductor. " +
                    "Explicit messages to Conductor or the user still go directly when available."
                if agent.role == .conductor && !agent.hasOlderTools {
                    routing += " Use project_settings reportRouting to inspect or choose reporting recipients " +
                        "for a worktree or thread. Thread routes take precedence."
                }
                section("reportRouting", routing)
            }
        }
        if agent.role.isCoordinator {
            section("schedulingPolicy", SchedulingOverview.guidance)
            let schedule = schedulingOverview()
            // Fingerprint all IDs so changes beyond the preview still invalidate it.
            section("scheduling", schedule.summary(limit: .max).compact,
                    preview: "Scheduling overview (local worker and coordinator slots, first IDs per group)\n" +
                        schedule.summary().compact)
            if message.origin == .result {
                parts.append("Review this result and recheck ready work with the owning coordinators before yielding.")
            }
        }
        let hint: String?
        if multiplayer.status.mode == .hosting, agent.role.isCoordinator {
            if agent.threadID != nil && (agent.toolsetVersion ?? 0) < 2 {
                hint = "Hosting multiplayer. This older session lacks the multiplayer tools."
            } else {
                hint = "Hosting multiplayer. Use project_multiplayer status to discover clients and sync for committed Git refs. " +
                    "Supply machine in project_dispatch for remote workers. Remote workers use client-local settings and approvals."
            }
        } else if multiplayer.status.mode == .joined {
            hint = "You are a remote \(agent.role.rawValue) on \(multiplayer.status.machineID). " +
                "Use project_tasks for host tickets and project_board for public messages across machines. " +
                "Commit finished changes on your worker branch for Git synchronization. Do not push or merge."
        } else {
            hint = nil
        }
        section("multiplayer", hint, cleared: "Multiplayer disconnected.")
        if let id = message.ticketID ?? agent.assignment?.ticketID, let ticket = ticketByID[id] {
            // Auto-created tickets often repeat the assignment body verbatim.
            let heading = "Assigned ticket \(id): \(ticket.title)"
            section("ticket", heading + "\n" + ticket.details, preview: ticket.details == message.text ? heading : nil)
        } else {
            section("ticket", nil, cleared: "No assigned ticket.")
        }
        if agent.role == .conductor, message.origin != .reportContext, agent.run?.isForUser == false {
            parts.append(message.isForUser ? "Your final answer now goes to the user." :
                "Internal turn. To address the user, use project_message_user. Your ordinary response stays in Full Stream.")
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
        case .conductor: "Internal message to conductor from \(path)"
        case .reportContext: "Messages already delivered to the user (peer context only)"
        case .assignment: "Assignment from \(path)"
        case .direct: "Public direct message from \(path)"
        case .result:
            if author?.role == AgentRole.subagent.rawValue {
                "Subagent result from \(path) (\(author?.model ?? "Codex")). Internal result in Full Stream"
            } else if author?.role == AgentRole.coordinator.rawValue {
                "Coordinator result from \(path)"
            } else {
                "Worker result from \(path)"
            }
        case .schedule: "Scheduled user request"
        case .continuation: "Continuation"
        case .capacity: "Internal idle review from Luna (advisory only, grants no authorization)"
        }
        if let reply = message.reply, (try? journal.canShow(reply, in: agent.id)) == true {
            parts.append(reply.promptContext)
        }
        parts.append(label + ":\n" + message.text)
        return (parts.joined(separator: "\n\n"), context)
    }

    /// Allowlist public dispatch settings. Avoid serializing arbitrary project
    /// state, the mailbox environment, prompt library or account information.
    func settingsTool(_ args: JSONValue, agent: Agent) throws -> String {
        if let routing = args.object?["reportRouting"] {
            guard agent.id == Agent.mainID, agent.role == .conductor, !isClient, args.object?.count == 1 else {
                throw ConductorError("Only Conductor can use reportRouting. Send it separately from other settings.")
            }
            return try reportRoutingTool(routing)
        }
        guard let fields = args.object, fields.keys.allSatisfy({ $0 == "offset" || ($0 == "workerStopRecipient" && agent.role == .conductor) }),
              fields["offset"] == nil || (args["offset"].int ?? -1) >= 0 else {
            throw ConductorError("Unsupported setting or invalid model offset.")
        }
        if let destination = fields["workerStopRecipient"] {
            guard agent.id == Agent.mainID, let ref = destination.string, let target = state.agent(ref),
                  target.role == .coordinator || target.id == Agent.mainID else {
                throw ConductorError("Select main or a coordinator path or ID.")
            }
            var updated = state.settings
            updated.workerStopRecipient = target.id == Agent.mainID ? nil : target.id
            try configure(updated)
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
             "defaultEffort": option.defaultEffort.map(JSONValue.string) ?? .null,
             "supportsFast": .bool(option.supportsFast == true)]
        }
        return JSONValue.object([
            "workerStopRecipient": .string(settings.workerStopRecipient ?? Agent.mainID),
            "maxCoordinators": .int(settings.maxCoordinators), "liveCoordinators": .int(state.liveCoordinators),
            "maxWorkers": .int(settings.maxWorkers), "liveWorkers": .int(state.liveWorkers),
            "maxSubagents": .int(settings.maxSubagents), "liveSubagents": .int(snapshot().liveSubagents),
            "defaultWorker": selection(settings.defaultWorker), "defaultSubagent": selection(settings.defaultSubagent),
            "sandbox": .string(settings.permissions.sandbox(for: agent).rawValue),
            "approvalMode": .string(settings.permissions.mode.rawValue),
            "modelCount": .int(options.count), "offset": .int(offset), "models": .array(page)
        ]).compact
    }
}

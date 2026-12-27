import Foundation

public enum MultiplayerSettingsChoice: String, Codable, Sendable {
    case keepLocal, apply, cancel
}

public struct MultiplayerSettingChange: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public let title: String
    public let oldValue: String?
    public let newValue: String?
}

public struct MultiplayerSettingsReview: Codable, Hashable, Sendable {
    public let hostName: String
    public let changes: [MultiplayerSettingChange]
    public var localOnly: [String] {
        ["Codex account and credentials", "Models and reasoning effort", "Worker, coordinator and subagent limits",
         "Sandbox and approvals", "Local paths and shared files", "Schedules and thread history"]
    }

    init(hostName: String, local: SharedProjectSettings, incoming: SharedProjectSettings) {
        self.hostName = hostName
        var changes = [MultiplayerSettingChange]()
        func compare(_ id: String, _ title: String, _ old: String?, _ new: String?) {
            if old != new { changes.append(.init(id: id, title: title, oldValue: old, newValue: new)) }
        }
        compare("instructions", "Standing instructions", local.instructions, incoming.instructions)
        compare("memory", "Project memory", local.memory, incoming.memory)
        let ids = Set(local.prompts.prompts.map(\.id)).union(incoming.prompts.prompts.map(\.id))
        for id in ids.sorted() {
            let old = local.prompts.prompt(id)
            let new = incoming.prompts.prompt(id)
            compare("prompt-name-" + id, "Prompt name · " + id, old?.name, new?.name)
            compare("prompt-text-" + id, "Prompt text · " + (new?.name ?? old?.name ?? id), old?.text, new?.text)
        }
        func order(_ list: [InstructionPrompt]) -> String { list.map { $0.name + " [" + $0.id + "]" }.joined(separator: "\n") }
        compare("order", "Prompt library order", order(local.prompts.prompts), order(incoming.prompts.prompts))
        for role in AgentRole.allCases {
            compare(role.rawValue, role.title + " prompt order", order(local.prompts.assigned(to: role)),
                    order(incoming.prompts.assigned(to: role)))
        }
        self.changes = changes
    }
}

/// Explicit allowlist. New project preferences stay local unless reviewed here.
struct SharedProjectSettings: Codable, Hashable, Sendable {
    let prompts: PromptLibrary
    let instructions: String
    let memory: String

    init(_ settings: ProjectSettings) {
        prompts = settings.prompts
        instructions = settings.instructions
        memory = settings.memory
    }
}

struct SettingsOffer {
    let participation: Participation
    let hostName: String
    var local: SharedProjectSettings
    let incoming: SharedProjectSettings
    var review: MultiplayerSettingsReview { .init(hostName: hostName, local: local, incoming: incoming) }
}

extension ProjectEngine {
    public func resolveMultiplayerSettings(_ choice: MultiplayerSettingsChoice) async throws {
        try writable()
        guard multiplayer.status.mode == .joining, var offer = multiplayer.offer else {
            throw ConductorError("There is no settings review pending.")
        }
        if choice == .cancel {
            closeMultiplayer()
            publish()
            return
        }
        if choice == .apply && offer.local != SharedProjectSettings(state.settings) {
            offer.local = SharedProjectSettings(state.settings)
            multiplayer.offer = offer
            multiplayer.status.settingsReview = offer.review
            publish()
            throw ConductorError("Local settings changed. Review the updated comparison before applying.")
        }
        try acceptOffer(offer, choice: choice)
        try await waitForJoin()
    }

    func acceptOffer(_ offer: SettingsOffer, choice: MultiplayerSettingsChoice?) throws {
        var next = state
        if choice == .apply {
            let proposed = offer.incoming
            guard proposed.instructions.utf8.count <= 32_768, proposed.memory.utf8.count <= 65_536 else {
                throw ConductorError("The host instructions or project memory exceed local size limits.")
            }
            try proposed.prompts.validate(standingInstructions: proposed.instructions)
            next.settings.prompts = proposed.prompts
            next.settings.instructions = proposed.instructions
            next.settings.memory = proposed.memory
        }
        let session = offer.participation
        if let choice {
            var decisions = next.multiplayerChoices ?? [:]
            decisions[session.key] = choice
            next.multiplayerChoices = decisions
        }
        next.participation = session
        try journal.save(next)
        state = next
        multiplayer.offer = nil
        multiplayer.status.settingsReview = nil
        multiplayer.status.machineID = session.machineID
        multiplayer.status.isRemote = true
        multiplayer.status.syncStatus = "Synchronizing the board…"
        armJoinTimeout(for: "host")
        try send(.history(after: state.boardCursors?[session.key] ?? 0), to: "host")
        publish()
    }
}

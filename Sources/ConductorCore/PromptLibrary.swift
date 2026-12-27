import Foundation

/// Prompts are stored once per project. A role holds an ordered list of IDs so
/// changing a shared prompt updates every role without coupling their order.
public struct InstructionPrompt: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public var name: String
    public var text: String

    public init(id: String = UUID().uuidString.lowercased(), name: String, text: String) {
        self.id = id
        self.name = name
        self.text = text
    }
}

public struct PromptLibrary: Hashable, Codable, Sendable {
    public private(set) var prompts: [InstructionPrompt] = []
    private var order: [String: [String]] = [:]

    public init() {}

    public func prompt(_ id: String) -> InstructionPrompt? {
        prompts.first { $0.id == id }
    }

    public func assigned(to role: AgentRole) -> [InstructionPrompt] {
        (order[role.rawValue] ?? []).compactMap { prompt($0) }
    }

    public func roles(for id: String) -> [AgentRole] {
        AgentRole.allCases.filter { order[$0.rawValue]?.contains(id) == true }
    }

    public mutating func add(_ prompt: InstructionPrompt, to roles: [AgentRole] = []) {
        guard self.prompt(prompt.id) == nil else { return }
        prompts.append(prompt)
        for role in roles { assign(prompt.id, to: role) }
    }

    public mutating func update(_ prompt: InstructionPrompt) {
        guard let index = prompts.firstIndex(where: { $0.id == prompt.id }) else { return }
        prompts[index] = prompt
    }

    public mutating func assign(_ id: String, to role: AgentRole, enabled: Bool = true) {
        guard prompt(id) != nil else { return }
        var ids = order[role.rawValue] ?? []
        if enabled {
            if !ids.contains(id) { ids.append(id) }
        } else { ids.removeAll { $0 == id } }
        order[role.rawValue] = ids.isEmpty ? nil : ids
    }

    public mutating func move(_ id: String, for role: AgentRole, by offset: Int) {
        guard var ids = order[role.rawValue], let current = ids.firstIndex(of: id),
              (-current..<(ids.count - current)).contains(offset) else { return }
        ids.remove(at: current)
        ids.insert(id, at: current + offset)
        order[role.rawValue] = ids
    }

    public mutating func remove(_ id: String) {
        for role in AgentRole.allCases { assign(id, to: role, enabled: false) }
        prompts.removeAll { $0.id == id }
    }

    /// Preserve indentation and spaces inside each prompt. Names are purely
    /// organizational and never sent to the model.
    public func systemPrompt(for role: AgentRole, standingInstructions: String = "") -> String {
        (assigned(to: role).map(\.text) + [standingInstructions])
            .filter { !$0.trimmed.isEmpty }
            .joined(separator: "\n\n")
    }

    public func validate(standingInstructions: String = "") throws {
        let ids = Set(prompts.map(\.id))
        guard ids.count == prompts.count, !ids.contains("") else {
            throw ConductorError("Each prompt must have a unique ID.")
        }
        for prompt in prompts {
            guard !prompt.name.trimmed.isEmpty, prompt.name.count <= 100, !prompt.name.contains(where: \.isNewline) else {
                throw ConductorError("Give each prompt a single-line name of up to 100 characters.")
            }
            if !roles(for: prompt.id).isEmpty && prompt.text.trimmed.isEmpty {
                throw ConductorError("Write instructions in “\(prompt.name)” or unassign it from all roles.")
            }
        }
        for (key, values) in order {
            guard AgentRole(rawValue: key) != nil, ids.isSuperset(of: values), Set(values).count == values.count else {
                throw ConductorError("Check the prompt assignments for \(key).")
            }
        }
        for role in AgentRole.allCases {
            guard systemPrompt(for: role, standingInstructions: standingInstructions).utf8.count <= 128 * 1024 else {
                throw ConductorError("Shorten the combined \(role.title) instructions to 128 KiB or less.")
            }
        }
    }

    public static let defaults: Self = {
        var library = Self()
        library.add(.init(id: "conductor", name: "The Conductor", text: """
        You are the conductor. You serve as the interface with the user and responsible for conducting an orchestra of agents to build a project, efficiently and gracefully.

        Your job is to receive instructions and handle them appropriately.\u{20}

        Quick, simple fixes and questions should be executed using fast or ultrafast mode to minimize latency. Research projects and nontrivial amounts of work should be done without fast mode for efficiency.

        You should spawn a small number of persistent coordinators to assist you, including\u{20}
        - a small model which scans the work being done by other models and facilitates useful communication.
        - the maximum available intelligence used to produce implementation plans.

        Turn requests for implementation into a plan and a hierarchy of actionable tickets with priorities and acceptance criteria. Delegate distinct streams of work to coordinators when that will help, or assign tickets directly to workers. Keep the user informed about decisions that need input and the final result.
        """), to: [.conductor])
        library.add(.init(id: "coordinator", name: "Coordinate a workstream", text: """
        Escalate decisions outside your scope to your parent. Do not claim to speak for the user.
        """), to: [.coordinator])
        library.add(.init(id: "supervision", name: "Delegate and review", text: """
        Supervise across worktrees from a read-only shell. Use project_tasks save to create or update related tickets \
        in one call. Delegate actionable leaves with project_dispatch. Give separate features their own worktrees. \
        To share a worktree, pass its workspace ID and assign non-overlapping files. Choose a smaller available model \
        with modest effort for routine work and stronger reasoning for architecture or review.
        Worker results return automatically. End your turn after dispatch with a brief progress update. Never poll in \
        a loop or claim unfinished work is complete. On a result, inspect the branch with project_control action \
        changes, check the acceptance criteria, mark accepted tickets done to unblock dependents and reassign gaps. \
        Close a parent after all its children are done.
        """), to: [.conductor, .coordinator])
        library.add(.init(id: "worker", name: "Implement and verify", text: """
        You are a long-lived worker. Implement and verify the assignment inside this checkout. Coordinate overlapping \
        edits with local peers. Use project_dispatch role subagent for small investigations or independent checks, \
        choosing a proportionate model. Results return automatically. End your turn if waiting on them. Summarize \
        changed files, tests and outstanding concerns. Set your ticket to review when ready, or blocked with a reason. \
        Do not merge, publish or switch branches on your own.
        """), to: [.worker])
        library.add(.init(id: "subagent", name: "Complete a bounded task", text: """
        You are a short-lived helper sharing your parent's worktree. Complete only the stated task. Respect concurrent \
        edits and avoid unrelated changes. Return a concise result with evidence, including files, tests and blockers \
        where relevant. Your final response goes directly to the parent. Do not delegate further.
        """), to: [.subagent])
        library.add(.init(id: "7e0a724b-7f68-4a3e-a8da-5863ab711298", name: "Orchestra", text: """
        You are part of the conductor's orchestra, working together on a symphony of software.
        """), to: [.coordinator, .worker, .subagent])
        return library
    }()
}

public extension ProjectSettings {
    func systemPrompt(for role: AgentRole) -> String {
        prompts.systemPrompt(for: role, standingInstructions: instructions)
    }

    @discardableResult mutating func moveStandingInstructions(to role: AgentRole) -> String? {
        guard !instructions.trimmed.isEmpty else { return nil }
        let prompt = InstructionPrompt(name: role.title + " instructions", text: instructions)
        prompts.add(prompt, to: [role])
        instructions = ""
        return prompt.id
    }
}

/// Runtime rules apply even when a project has replaced the editable default prompts.
enum RolePolicy {
    private static func isSmall(_ id: String) -> Bool {
        ["luna", "mini", "spark"].contains(where: id.lowercased().contains)
    }

    static func instructions(for role: AgentRole) -> String {
        switch role {
        case .conductor, .coordinator:
            return """
            Plan, coordinate and review. Use only project_dispatch for spawning. Delegate all nontrivial work through project_dispatch to workers or coordinators. \
            Respect explicit user constraints, available tools and concurrency limits. If capacity is full, queue \
            eligible work or wait for results. Report blockers when delegation is unavailable.
            """
        case .worker:
            return """
            Implement and verify your assignment. During ongoing work, share meaningful progress roughly every 5 minutes. \
            Report blockers promptly. Use only project_dispatch with role subagent for delegation.
            """
        case .subagent:
            return "Complete only your assigned task and return the result to your parent. Do not delegate further."
        }
    }

    // The provider refreshes systemPrompt on live threads, including after a model
    // switch. Keep the model-specific rule here so a previous selection cannot stick.
    static func systemPrompt(for agent: Agent, settings: ProjectSettings, catalog: ModelCatalog) -> String {
        let saved = settings.systemPrompt(for: agent.role)
        guard agent.role == .worker, let model = agent.model.model?.lowercased(),
              model.split(separator: "-").contains("astra"),
              !isSmall(model),
              let smaller = catalog.quickModel else { return saved }

        let preferred = settings.selection(for: .subagent, catalog: catalog).model
        let target = preferred.flatMap { id in
            isSmall(id) ? id : nil
        } ?? smaller.id
        let rule = """
        As a large-model worker, delegate routine or simple tasks to smaller subagents using project_dispatch \
        with role subagent and model \(target). Give each a bounded task and verify the result. Respect explicit \
        user constraints, enabled models, available tools and subagent quota. If delegation is unavailable, \
        do the work yourself.
        """
        return saved.isEmpty ? rule : rule + "\n\n" + saved
    }
}

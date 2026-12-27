import Foundation

private struct VersionedModel {
    let family: String
    let version: [Int]

    init?(_ id: String) {
        // Only group known GPT version syntax. Preserve unfamiliar IDs (including
        // dated snapshots) instead of guessing which model they supersede.
        guard let match = id.lowercased().wholeMatch(of: #/gpt-([0-9]+(?:\.[0-9]+)*)(?:-([a-z]+(?:-[a-z]+)*))?/#) else {
            return nil
        }
        family = String(match.2 ?? "")
        guard family != "astra", !family.hasPrefix("astra-") else { return nil }
        let parts = match.1.split(separator: ".")
        version = parts.compactMap { Int($0) }
        guard version.count == parts.count else { return nil }
    }
}

extension ProjectSettings {
    /// Compute automatic choices from the complete catalog before applying overrides.
    /// Disabling a family’s latest version must not silently enable its predecessor.
    public func enabledModels(from models: [ModelOption]) -> [ModelOption] {
        let versions = models.map { VersionedModel($0.id) }
        var newest = [String: [Int]]()
        for case let entry? in versions {
            if newest[entry.family, default: []].lexicographicallyPrecedes(entry.version) {
                newest[entry.family] = entry.version
            }
        }
        return zip(models, versions).compactMap { option, entry in
            let automatic = entry.map { newest[$0.family] == $0.version } ?? true
            return (modelOverrides[option.id] ?? automatic) ? option : nil
        }
    }

    public func selection(for role: AgentRole, models: [ModelOption]) -> ModelSelection {
        selection(for: role, catalog: ModelCatalog(models, settings: self))
    }

    /// An effort-only helper request targets the project's chosen helper model.
    /// Naming a model alone uses that model's own default effort.
    func launchSelection(_ request: ModelSelection, for role: AgentRole, catalog: ModelCatalog) throws -> ModelSelection {
        var choice = request
        if request.model == nil, request.effort == nil, request.fastMode != nil {
            choice = request.applyingSpeedOverride(to: selection(for: role, catalog: catalog))
        } else if request == .init() {
            choice = selection(for: role, catalog: catalog)
        } else if role == .subagent, request.model == nil {
            choice.model = selection(for: role, catalog: catalog).model
        }
        try catalog.validate(choice)
        return choice
    }

    func selection(for role: AgentRole, catalog: ModelCatalog) -> ModelSelection {
        if role == .conductor { return .init() }
        let worker = catalog.reconciled(defaultWorker)
        guard role == .subagent else { return worker }
        let subagent = catalog.reconciled(defaultSubagent)
        if subagent != .init() { return subagent }
        if worker != .init() { return worker }
        guard let quick = catalog.quickModel else { return .init() }
        return ModelSelection(model: quick.id, effort: quick.efforts.contains("low") ? "low" : quick.validDefaultEffort)
    }
}

extension ModelOption {
    /// Keep the provider's family preference. Enabling an older version makes it
    /// selectable without changing which version automatic turns use.
    public static func automatic(in enabled: [ModelOption]) -> ModelOption? {
        let preferred = enabled.first(where: \.isDefault) ?? enabled.first
        return preferred?.newest(in: enabled)
    }

    fileprivate func newest(in enabled: [ModelOption]) -> ModelOption {
        guard var best = VersionedModel(id) else { return self }
        var result = self
        for option in enabled {
            guard let candidate = VersionedModel(option.id), candidate.family == best.family,
                  best.version.lexicographicallyPrecedes(candidate.version) else { continue }
            best = candidate
            result = option
        }
        return result
    }

    public func supports(_ effort: String) -> Bool {
        efforts.contains(effort) || (efforts.isEmpty && defaultEffort == effort)
    }

    public var validDefaultEffort: String? {
        defaultEffort.flatMap { supports($0) ? $0 : nil }
    }
}

/// Cached for the lifetime of a catalog/settings pair. Validation rejects new
/// invalid requests, while recovery repairs selections saved under older policy.
struct ModelCatalog {
    // nil means the account hasn't loaded yet. An empty provider response is
    // authoritative and cannot be used for a dispatch.
    let available: [ModelOption]?
    var all: [ModelOption] { available ?? [] }
    let enabled: [ModelOption]
    private let automatic: ModelOption?
    private let overrides: [String: Bool]

    init(_ models: [ModelOption]?, settings: ProjectSettings) {
        available = models
        enabled = settings.enabledModels(from: models ?? [])
        automatic = ModelOption.automatic(in: enabled)
        overrides = settings.modelOverrides
    }

    var quickModel: ModelOption? {
        let quick = enabled.first { option in
            let id = option.id.lowercased()
            return ["luna", "mini", "spark"].contains(where: id.contains)
        }
        return quick?.newest(in: enabled)
    }

    private func option(for selection: ModelSelection) -> ModelOption? {
        if let id = selection.model { return enabled.first { $0.id == id } }
        return automatic
    }

    func validate(_ selection: ModelSelection) throws {
        if let id = selection.model, overrides[id] == false {
            throw ConductorError("The model \(id) is disabled in Project Settings.")
        }
        guard available != nil else { return } // Recheck offline edits on connection.
        guard !enabled.isEmpty else {
            throw ConductorError("No enabled models are available. Check your account and Project Settings.")
        }
        guard let option = option(for: selection) else {
            throw ConductorError("Choose an enabled account model. Available models: \(enabled.map(\.id).joined(separator: ", ")).")
        }
        if selection.fastMode == true && option.supportsFast != true {
            throw ConductorError("Fast mode is unavailable for this model.")
        }
        if let effort = selection.effort, !option.supports(effort) {
            throw ConductorError("Choose a supported reasoning effort for \(option.name).")
        }
    }

    func reconciled(_ selection: ModelSelection) -> ModelSelection {
        if let id = selection.model, overrides[id] == false { return .init() }
        guard !all.isEmpty else { return selection }
        guard let option = option(for: selection) else { return .init() }
        var result = selection
        if let effort = selection.effort, !option.supports(effort) { result.effort = nil }
        if option.supportsFast != true { result.fastMode = nil }
        return result
    }

    /// Always send an enabled model explicitly, including on a resumed thread
    /// whose provider-side model may no longer be available.
    func resolved(_ selection: ModelSelection) throws -> ModelSelection {
        let safe = reconciled(selection)
        guard let option = option(for: safe) else {
            throw ConductorError("No enabled models are available. Check your account and Project Settings.")
        }
        return .init(model: option.id, effort: safe.effort ?? option.validDefaultEffort, fastMode: safe.fastMode)
    }
}

extension ProjectState {
    mutating func reconcileModels(_ catalog: ModelCatalog) {
        settings.defaultWorker = catalog.reconciled(settings.defaultWorker)
        settings.defaultSubagent = catalog.reconciled(settings.defaultSubagent)
        // Agent.model is the next-turn preference. Keep actualModel and all
        // transcript attribution intact, including for turns still in progress.
        for agent in agents.values where !agent.retired && agent.model != .init() {
            let selection = catalog.reconciled(agent.model)
            if selection != agent.model { agents[agent.id]?.model = selection }
        }
    }
}

extension ModelSelection {
    func applyingSpeedOverride(to existing: Self) -> Self {
        guard model == nil, effort == nil, let fastMode else { return self }
        var result = existing
        result.fastMode = fastMode
        return result
    }
}

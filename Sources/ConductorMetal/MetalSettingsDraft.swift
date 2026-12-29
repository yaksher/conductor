import AppKit
import ConductorCore

enum MetalSettingsPage: String, CaseIterable {
    case project = "Project", prompts = "Prompts", context = "Context"
    case permissions = "Permissions", schedules = "Schedules", account = "Account"
}

enum MetalSettingsDefaults {
    static let keys = ["defaultMaxWorkers", "defaultMaxCoordinators", "defaultMaxSubagents"]
    static let invalidMessage = "Enter a whole number from 1 to 64 for each concurrent turn limit."

    static func value(_ text: String) -> Int? {
        guard let number = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              ProjectSettings.workerLimitRange.contains(number) else { return nil }
        return number
    }

    static var limits: (workers: Int, coordinators: Int, subagents: Int) {
        limits(defaults: MetalPreferenceImport.shared)
    }

    static func limits(defaults: UserDefaults) -> (workers: Int, coordinators: Int, subagents: Int) {
        let values = keys.map { value(String(defaults.integer(forKey: $0))) }
        return (values[0] ?? ProjectSettings.defaultMaxWorkers,
                values[1] ?? ProjectSettings.defaultMaxCoordinators,
                values[2] ?? ProjectSettings.defaultMaxSubagents)
    }

    static func appearance(defaults: UserDefaults = MetalPreferenceImport.shared) -> String {
        defaults.string(forKey: "appAppearance") ?? "system"
    }

    @MainActor static func applyAppearance(defaults: UserDefaults = MetalPreferenceImport.shared) {
        switch appearance(defaults: defaults) {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: NSApp.appearance = nil
        }
    }

    static func relativePath(_ url: URL, root: URL) -> String? {
        let prefix = root.resolvingSymlinksInPath().path + "/"
        let path = url.resolvingSymlinksInPath().path
        guard path.hasPrefix(prefix) else { return nil }
        return String(path.dropFirst(prefix.count))
    }
}

@MainActor
final class MetalSettingsDraft {
    private(set) var initial: ProjectSettings
    var settings: ProjectSettings
    var workerLimitText: String {
        didSet {
            if let value = MetalSettingsDefaults.value(workerLimitText) { settings.maxWorkers = value }
        }
    }
    var coordinatorLimitText: String {
        didSet {
            if let value = MetalSettingsDefaults.value(coordinatorLimitText) { settings.maxCoordinators = value }
        }
    }
    var subagentLimitText: String {
        didSet {
            if let value = MetalSettingsDefaults.value(subagentLimitText) { settings.maxSubagents = value }
        }
    }
    var useForNewProjects = false
    private(set) var saving = false
    var hasValidLimits: Bool {
        MetalSettingsDefaults.value(workerLimitText) != nil && MetalSettingsDefaults.value(coordinatorLimitText) != nil &&
            MetalSettingsDefaults.value(subagentLimitText) != nil
    }
    var isProtected: Bool { saving || useForNewProjects || settings != initial || !hasValidLimits }

    init(_ settings: ProjectSettings) {
        initial = settings
        self.settings = settings
        workerLimitText = String(settings.maxWorkers)
        coordinatorLimitText = String(settings.maxCoordinators)
        subagentLimitText = String(settings.maxSubagents)
    }

    func setModel(_ id: String, enabled: Bool, catalog: [ModelOption]) {
        var proposed = settings
        proposed.modelOverrides[id] = enabled
        guard !proposed.enabledModels(from: catalog).isEmpty else { return }
        updateModelSettings(proposed, catalog: catalog)
    }

    func resetModels(catalog: [ModelOption]) {
        var proposed = settings
        proposed.modelOverrides.removeAll()
        updateModelSettings(proposed, catalog: catalog)
    }

    private func updateModelSettings(_ proposed: ProjectSettings, catalog: [ModelOption]) {
        var updated = proposed
        if !catalog.isEmpty {
            let enabledIDs = Set(updated.enabledModels(from: catalog).map(\.id))
            if let id = updated.defaultWorker.model, !enabledIDs.contains(id) { updated.defaultWorker = .init() }
            if let id = updated.defaultSubagent.model, !enabledIDs.contains(id) { updated.defaultSubagent = .init() }
        }
        settings = updated
    }

    /// Save one immutable edit. If the text view committed another edit while
    /// the dispatcher was busy, keep it open against the new baseline.
    func save(defaults: UserDefaults = MetalPreferenceImport.shared, using configure: (ProjectSettings, ProjectSettings) async throws -> Void) async throws -> Bool {
        guard !saving else { return false }
        guard hasValidLimits else { throw ConductorError(MetalSettingsDefaults.invalidMessage) }
        guard isProtected else { return true }
        let proposal = settings, saveDefaults = useForNewProjects
        saving = true
        defer { saving = false }
        try await configure(proposal, initial)
        initial = proposal
        if saveDefaults { try MetalPromptDefaults.save(proposal.prompts, to: defaults) }
        return settings == proposal && useForNewProjects == saveDefaults && hasValidLimits
    }
}

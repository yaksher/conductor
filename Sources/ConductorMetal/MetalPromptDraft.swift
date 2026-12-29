import ConductorCore
import Foundation

enum MetalPromptDefaults {
    private static let key = "newProjectPrompts"

    static var saved: PromptLibrary? { load(from: MetalPreferenceImport.shared) }

    static func load(from defaults: UserDefaults) -> PromptLibrary? {
        guard let data = defaults.data(forKey: key),
              let library = try? JSONDecoder().decode(PromptLibrary.self, from: data),
              (try? library.validate()) != nil else { return nil }
        return library
    }

    static func save(_ library: PromptLibrary, to defaults: UserDefaults = MetalPreferenceImport.shared) throws {
        try library.validate()
        defaults.set(try JSONEncoder().encode(library), forKey: key)
    }
}

/// Selection and preview are local to this page. Only library edits change the settings draft.
struct MetalPromptDraft {
    private(set) var library: PromptLibrary
    private(set) var role: AgentRole
    private(set) var selectedID: String?
    var previewing = false

    init(library: PromptLibrary, role: AgentRole, selectedID: String? = nil) {
        self.library = library
        self.role = role
        self.selectedID = selectedID.flatMap { library.prompt($0)?.id } ??
            library.assigned(to: role).first?.id ?? library.prompts.first?.id
    }

    var selected: InstructionPrompt? { selectedID.flatMap(library.prompt) }
    var assigned: [InstructionPrompt] { library.assigned(to: role) }
    var others: [InstructionPrompt] {
        let ids = Set(assigned.map(\.id))
        return library.prompts.filter { !ids.contains($0.id) }
    }

    mutating func choose(_ role: AgentRole) {
        self.role = role
        selectedID = assigned.first?.id ?? library.prompts.first?.id
    }

    mutating func select(_ id: String) {
        selectedID = id
        previewing = false
    }

    mutating func assignToCurrentRole(_ id: String) {
        library.assign(id, to: role)
        selectedID = id
    }

    mutating func create(copying source: InstructionPrompt? = nil) {
        let value = InstructionPrompt(name: source.map { $0.name + " copy" } ?? "New prompt", text: source?.text ?? "")
        library.add(value, to: [role])
        select(value.id)
    }

    mutating func update(_ value: InstructionPrompt) { library.update(value) }

    mutating func move(_ id: String, by offset: Int) { library.move(id, for: role, by: offset) }

    mutating func assign(_ id: String, to target: AgentRole, enabled: Bool) {
        library.assign(id, to: target, enabled: enabled)
    }

    mutating func remove(_ id: String) {
        library.remove(id)
        choose(role)
    }

    mutating func replace(with value: PromptLibrary) {
        library = value
        choose(role)
        previewing = false
    }
}

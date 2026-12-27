import Foundation
import XCTest
@testable import ConductorCore

final class PromptTests: XCTestCase {
    func testSubagentModelPreferenceRespectsCatalogAndOverrides() {
        let large = ModelOption(id: "main", name: "Large", efforts: ["medium", "high"], isDefault: true)
        let small = ModelOption(id: "test-mini", name: "Small", efforts: ["medium", "low"])
        let other = ModelOption(id: "test-spark", name: "Quick", efforts: ["medium"], defaultEffort: "medium")
        var settings = ProjectSettings()
        XCTAssertEqual(settings.selection(for: .subagent, models: [large]), .init())
        XCTAssertEqual(settings.selection(for: .subagent, models: [large, small]), .init(model: small.id, effort: "low"))
        XCTAssertEqual(settings.selection(for: .subagent, models: [other]), .init(model: other.id, effort: "medium"))
        settings.defaultWorker = .init(model: large.id, effort: "medium")
        XCTAssertEqual(settings.selection(for: .subagent, models: [small, large]), settings.defaultWorker)
        settings.defaultSubagent = .init(model: small.id, effort: "medium")
        XCTAssertEqual(settings.selection(for: .subagent, models: [small, large]), settings.defaultSubagent)
        XCTAssertEqual(settings.selection(for: .coordinator, models: [small, large]), settings.defaultWorker)
        XCTAssertEqual(settings.selection(for: .worker, models: [small, large]), settings.defaultWorker)
        XCTAssertEqual(settings.selection(for: .conductor, models: [small, large]), .init())
    }

    func testConcurrentMemoryAppendSurvivesSettingsSaveAndStaleEditsAreRejected() async throws {
        let fixture = try ProjectFixture()
        defer { withExtendedLifetime(fixture) {} }
        let engine = try await ProjectEngine.open(fixture.location)
        let initial = ProjectSettings()
        var edit = initial
        edit.memory = "User note"
        edit.instructions = "Check the tests"
        var peer = initial
        peer.memory = "[/main] Agent note"
        try await engine.configure(peer)
        try await engine.configure(edit, replacing: initial)
        let merged = await engine.snapshot().state.settings
        XCTAssertEqual(merged.memory, "User note\n[/main] Agent note")
        XCTAssertEqual(merged.instructions, edit.instructions)
        do {
            try await engine.configure(initial, replacing: peer)
            XCTFail("A stale edit should fail")
        } catch {}
        let saved = try ProjectJournal(storage: fixture.location.storage, readOnly: true).load()
        XCTAssertEqual(saved.settings, merged)
        await engine.shutdown()
    }

    func testMovingStandingInstructionsAndReusingDefaultsDoesNotOverwriteProjects() throws {
        var settings = ProjectSettings()
        let text = "First paragraph.\n\n  Indentation stays.\n"
        settings.instructions = text
        let id = try XCTUnwrap(settings.moveStandingInstructions(to: .conductor))
        XCTAssertEqual(settings.instructions, "")
        XCTAssertEqual(settings.prompts.prompt(id)?.text, text)
        XCTAssertEqual(settings.prompts.roles(for: id), [.conductor])
        XCTAssertTrue(settings.systemPrompt(for: .conductor).hasSuffix(text))
        XCTAssertFalse(settings.systemPrompt(for: .worker).contains(text))
        XCTAssertNil(settings.moveStandingInstructions(to: .worker))
        let fixture = try ProjectFixture()
        let journal = try ProjectJournal(storage: fixture.location.storage)
        let first = try journal.load(initialPrompts: settings.prompts)
        XCTAssertEqual(first.settings.prompts, settings.prompts)
        try journal.save(first)
        let reopened = try journal.load(initialPrompts: .defaults)
        XCTAssertEqual(reopened.settings.prompts, settings.prompts)
    }

    func testDistinctDefaults() throws {
        let settings = ProjectSettings()
        let texts = AgentRole.allCases.map { settings.systemPrompt(for: $0) }
        XCTAssertEqual(Set(texts).count, 4)
        XCTAssertFalse(texts.contains(""))
        XCTAssertEqual(settings.prompts.roles(for: "supervision"), [.conductor, .coordinator])
        XCTAssertEqual(settings.prompts.roles(for: "worker"), [.worker])
        try settings.prompts.validate()
    }

    func testOnePromptManyRolesWithIndependentOrder() throws {
        var library = PromptLibrary()
        let one = InstructionPrompt(name: "One", text: "Use Swift.")
        var two = InstructionPrompt(name: "Two", text: "Run tests.")
        library.add(one, to: [.worker, .conductor])
        library.add(two, to: [.worker, .conductor, .coordinator])
        library.assign(two.id, to: .conductor)
        library.move(two.id, for: .worker, by: -1)
        library.move(two.id, for: .worker, by: -1)
        XCTAssertEqual(library.systemPrompt(for: .worker), "Run tests.\n\nUse Swift.")
        XCTAssertEqual(library.systemPrompt(for: .subagent), "")
        XCTAssertEqual(library.systemPrompt(for: .conductor, standingInstructions: "Be brief."),
                       "Use Swift.\n\nRun tests.\n\nBe brief.")
        two.text = "Run tests twice.\n    Keep indentation."
        library.update(two)
        XCTAssertEqual(library.systemPrompt(for: .worker), two.text + "\n\nUse Swift.")
        XCTAssertEqual(library.systemPrompt(for: .coordinator), two.text)
        library.assign(two.id, to: .coordinator, enabled: false)
        XCTAssertEqual(library.roles(for: two.id), [.conductor, .worker])
        library.remove(one.id)
        XCTAssertNil(library.prompt(one.id))
        XCTAssertEqual(library.assigned(to: .worker), [two])
        XCTAssertEqual(library.assigned(to: .conductor), [two])
        try library.validate()
    }

    func testStoredLibraryAndMigrationKeepUserSettings() throws {
        let fixture = try ProjectFixture()
        var state = ProjectState()
        state.settings.instructions = "Write in Spanish."
        state.settings.maxWorkers = 3
        let shared = InstructionPrompt(name: "Another", text: "Run tests.")
        state.settings.prompts.add(shared, to: [.worker, .subagent])
        let lastIndex = state.settings.prompts.assigned(to: .subagent).count - 1
        state.settings.prompts.move(shared.id, for: .subagent, by: -lastIndex)
        do {
            let journal = try ProjectJournal(storage: fixture.location.storage)
            try journal.save(state)
        }
        let journal = try ProjectJournal(storage: fixture.location.storage)
        let loaded = try journal.load()
        XCTAssertEqual(loaded.settings, state.settings)
        XCTAssertEqual(loaded.settings.prompts.assigned(to: .subagent).first, shared)
        let encoder = JSONEncoder()
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(state.settings)) as? [String: Any])
        old.removeValue(forKey: "prompts")
        old.removeValue(forKey: "maxCoordinators")
        old.removeValue(forKey: "maxSubagents")
        let migrated = try JSONDecoder().decode(ProjectSettings.self, from: JSONSerialization.data(withJSONObject: old))
        XCTAssertEqual(migrated.prompts, .defaults)
        XCTAssertEqual(migrated.maxWorkers, 3)
        XCTAssertEqual(migrated.maxCoordinators, 4)
        XCTAssertEqual(migrated.maxSubagents, 4)
        XCTAssertTrue(migrated.systemPrompt(for: .worker).hasSuffix("Write in Spanish."))
    }

    func testInvalidLibraryIsRejectedAndUnusedDraftIsAllowed() throws {
        var library = PromptLibrary()
        let draft = InstructionPrompt(name: "Unassigned", text: "")
        library.add(draft)
        try library.validate()
        library.assign(draft.id, to: .worker)
        XCTAssertThrowsError(try library.validate())
        library.remove(draft.id)
        library.add(.init(name: "Blank\nname", text: "Test"), to: [.conductor])
        XCTAssertThrowsError(try library.validate())
    }

    func testRolePromptIsDeveloperLevelAndNeverPartOfUserInput() async throws {
        let fixture = try ProjectFixture()
        let engine = try await ProjectEngine.open(fixture.location)
        var settings = ProjectSettings()
        settings.prompts = PromptLibrary()
        let prompt = InstructionPrompt(name: "Plan", text: "Prioritize legibility.")
        settings.prompts.add(prompt, to: [.conductor, .worker])
        settings.instructions = "Always check the output."
        settings.memory = "Example fact."
        try await engine.configure(settings)
        var agent = Agent.main
        agent.model = ModelSelection(model: "example", effort: "low")
        agent.threadID = "existing-session"
        let message = DispatchMessage("Show status.", origin: .user)
        let input = await engine.prompt(for: message, agent: agent).text
        XCTAssertTrue(input.contains("Example fact."))
        XCTAssertFalse(input.contains(settings.instructions))
        XCTAssertFalse(input.contains(prompt.text))
        let config = try await engine.configuration(for: agent)
        let params = CodexProvider.turnParams(thread: "existing-session", message: message, prompt: input, config: config)
        let instructions = try XCTUnwrap(CodexProvider.openParams(config)["developerInstructions"].string)
        XCTAssertTrue(instructions.hasSuffix("Prioritize legibility.\n\nAlways check the output."))
        XCTAssertEqual(params["effort"], "low")
        XCTAssertEqual(params["model"], "example")
        XCTAssertFalse(params["input"].compact.contains(prompt.text))
        XCTAssertFalse(instructions.contains(settings.memory))
        var edited = prompt
        edited.text = "Look for defects."
        settings.prompts.update(edited)
        try await engine.configure(settings)
        let next = try await engine.configuration(for: agent)
        XCTAssertEqual(next.systemPrompt, "Look for defects.\n\nAlways check the output.")
        XCTAssertEqual(config.systemPrompt, "Prioritize legibility.\n\nAlways check the output.")
        XCTAssertEqual(next.agent.threadID, config.agent.threadID)
        let update = CodexProvider.promptUpdate(thread: "existing-session", prompt: next.systemPrompt ?? "")
        let item = try XCTUnwrap(update["items"].array?.first)
        XCTAssertEqual(item["role"], "developer")
        XCTAssertTrue(item["content"].array?.first?["text"].string?.hasSuffix("Look for defects.\n\nAlways check the output.") == true)
        await engine.shutdown()
        withExtendedLifetime(fixture) {}
    }
}

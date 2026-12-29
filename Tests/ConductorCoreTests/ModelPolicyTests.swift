import Foundation
import XCTest
@testable import ConductorCore

final class ModelPolicyTests: XCTestCase {
    private let old = ModelOption(id: "gpt-6.9-sol", name: "Previous", efforts: ["high"],
                                  defaultEffort: "high", isDefault: true)
    private let latest = ModelOption(id: "gpt-6.10-sol", name: "Latest", efforts: ["medium"], defaultEffort: "medium")
    private let quick = ModelOption(id: "gpt-6-luna", name: "Quick", efforts: ["low"])

    func testAutomaticGroupingPreservesOrderAstraAndUnrecognizedIDs() {
        let ids = ["gpt-6.1-astra", "gpt-6.9-sol", "gpt-6-luna", "gpt-6.10-sol", "gpt-5.6-luna",
                   "GPT-6.3-ASTRA", "gpt-6-sol", "gpt-6.1-terra", "gpt-6.0.12-terra",
                   "gpt-6.1-sol-mini", "gpt-6.1.1-sol-mini", "gpt-6.0-sol-2026-12-12",
                   "gpt-6..1-sol", "other-5-sol", "other-6-sol", "custom"]
        let catalog = ids.map { ModelOption(id: $0, name: $0, efforts: []) }
        XCTAssertEqual(ProjectSettings().enabledModels(from: catalog).map(\.id), [
            "gpt-6.1-astra", "gpt-6-luna", "gpt-6.10-sol", "GPT-6.3-ASTRA", "gpt-6.1-terra",
            "gpt-6.1.1-sol-mini", "gpt-6.0-sol-2026-12-12", "gpt-6..1-sol", "other-5-sol", "other-6-sol", "custom"
        ])
    }

    func testOverridesRoundTripAndLegacySettingsFollowNewCatalogs() throws {
        var settings = ProjectSettings()
        settings.memory = "keep this"
        let data = try JSONEncoder().encode(settings)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "modelOverrides")
        let migrated = try JSONDecoder().decode(ProjectSettings.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertEqual(migrated, settings)
        XCTAssertEqual(migrated.enabledModels(from: [old, latest]), [latest])
        settings.modelOverrides = [latest.id: false, "absent": true]
        XCTAssertEqual(settings.enabledModels(from: [old, latest, quick]), [quick])
        settings.modelOverrides[old.id] = true
        let restored = try JSONDecoder().decode(ProjectSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(restored, settings)
        let newer = ModelOption(id: "gpt-7-sol", name: "Next", efforts: [])
        XCTAssertEqual(restored.enabledModels(from: [old, latest, newer]), [old, newer])
    }

    func testAutomaticUpgradesWithinPreferredFamilyExceptAstraAndExplicitChoices() throws {
        var settings = ProjectSettings()
        settings.modelOverrides[old.id] = true
        let catalog = ModelCatalog([quick, old, latest], settings: settings)
        XCTAssertEqual(ModelOption.automatic(in: catalog.enabled), latest)
        XCTAssertEqual(try catalog.resolved(.init()), .init(model: latest.id, effort: "medium"))
        XCTAssertEqual(try catalog.resolved(.init(model: old.id)), .init(model: old.id, effort: "high"))
        var first = old
        first.isDefault = false
        XCTAssertEqual(ModelOption.automatic(in: [first, quick, latest]), latest)
        XCTAssertEqual(ModelOption.automatic(in: [old, quick]), old)
        let astra = ModelOption(id: "gpt-6-astra", name: "Astra", efforts: [], isDefault: true)
        let next = ModelOption(id: "gpt-6.3-astra", name: "Next", efforts: [])
        XCTAssertEqual(ModelOption.automatic(in: [next, astra]), astra)
    }

    func testAutomaticQuickChoicePrefersNewestEnabledVersionWithinFirstFamily() {
        let older = ModelOption(id: "gpt-5.6-luna", name: "Earlier", efforts: ["low"])
        let mini = ModelOption(id: "gpt-6-mini", name: "Mini", efforts: ["low"])
        var settings = ProjectSettings()
        settings.modelOverrides[older.id] = true
        let options = [older, mini, quick]
        XCTAssertEqual(settings.selection(for: .subagent, models: options).model, quick.id)
        XCTAssertEqual(settings.selection(for: .subagent, models: [quick, older]).model, quick.id)
        settings.defaultSubagent = .init(model: older.id)
        XCTAssertEqual(settings.selection(for: .subagent, models: options).model, older.id)
        settings.defaultSubagent = .init()
        settings.modelOverrides[quick.id] = false
        XCTAssertEqual(settings.selection(for: .subagent, models: options).model, older.id)
    }

    func testRoleFallbackSkipsStaleSelectionsAndUnsupportedEffort() throws {
        var settings = ProjectSettings()
        settings.defaultWorker = .init(model: old.id, effort: "high")
        settings.defaultSubagent = .init(model: "missing")
        let models = [old, latest, quick]
        XCTAssertEqual(settings.selection(for: .worker, models: models), .init())
        XCTAssertEqual(settings.selection(for: .subagent, models: models), .init(model: quick.id, effort: "low"))
        settings.defaultWorker = .init(model: latest.id, effort: "high")
        XCTAssertEqual(settings.selection(for: .subagent, models: models), .init(model: latest.id))
        let catalog = ModelCatalog(models, settings: settings)
        XCTAssertThrowsError(try catalog.validate(.init(effort: "high")))
        XCTAssertEqual(try catalog.resolved(.init(model: old.id, effort: "high")), .init(model: latest.id, effort: "medium"))
        XCTAssertEqual(try catalog.resolved(.init(effort: "high")), .init(model: latest.id, effort: "medium"))
    }

    private func setup(_ options: [ModelOption]) async throws -> (ProjectEngine, TestProvider) {
        let fixture = try ProjectFixture()
        let provider = TestProvider()
        await provider.setModels(options)
        let engine = try ProjectEngine(location: fixture.location, provider: { provider })
        addTeardownBlock {
            await engine.shutdown()
            withExtendedLifetime(fixture) {}
        }
        await engine.connect()
        return (engine, provider)
    }

    func testExplicitSelectionsRespectProposedPolicyAndCannotDisableLastModel() async throws {
        let (engine, _) = try await setup([old, latest])
        var snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.models, [latest])
        XCTAssertEqual(snapshot.allModels, [old, latest])
        let choice = ModelSelection(model: old.id, effort: "high")
        do {
            try await engine.selectModel(choice, for: "main")
            XCTFail("Disabled model selected")
        } catch {}
        do {
            _ = try await engine.delegate(.init(name: "Blocked", prompt: "Check", role: .subagent, model: choice))
            XCTFail("Disabled model dispatched")
        } catch {}
        var settings = snapshot.state.settings
        settings.modelOverrides = [latest.id: false]
        do {
            try await engine.configure(settings)
            XCTFail("Disabled the last model")
        } catch {}
        snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.models, [latest])
        XCTAssertEqual(snapshot.state.agents.count, 1)
        settings.modelOverrides[old.id] = true
        settings.defaultWorker = choice
        try await engine.configure(settings)
        let agent = try await engine.delegate(.init(name: "Review", prompt: "", role: .coordinator))
        XCTAssertEqual(agent.model, choice)
        let stored = try ProjectJournal(storage: engine.location.storage, readOnly: true).load()
        XCTAssertEqual(stored.settings, settings)
    }

    func testRefreshRepairsPreferencesWithoutInterruptingTurnOrRewritingHistory() async throws {
        let (engine, provider) = try await setup([old, quick])
        let choice = ModelSelection(model: old.id, effort: "high")
        var settings = ProjectSettings()
        settings.defaultWorker = choice
        settings.defaultSubagent = choice
        try await engine.configure(settings)
        try await engine.selectModel(choice, for: "main")
        try await engine.submit("First")
        try await eventually { await engine.snapshot().state.conductor.run?.turnID != nil }
        await provider.setModels([old, latest, quick])
        try await engine.refreshAccount()
        let current = await engine.snapshot().state
        XCTAssertEqual(current.settings.defaultWorker, .init())
        XCTAssertEqual(current.settings.defaultSubagent, .init())
        XCTAssertEqual(current.conductor.model, .init())
        XCTAssertEqual(current.conductor.actualModel, old.id)
        XCTAssertEqual(current.conductor.run?.turnID, "turn-0")
        try await provider.complete("main", "Original answer")
        try await eventually { await engine.snapshot().state.conductor.run == nil }
        try await engine.submit("Second")
        try await eventually { await provider.turns.count == 2 }
        let started = await provider.startedModels
        XCTAssertEqual(started, [choice, .init(model: latest.id, effort: "medium")])
        let opened = await provider.openedModels
        XCTAssertEqual(opened, started)
        let turns = await provider.turns
        XCTAssertNotEqual(turns.first?.thread, turns.last?.thread)
        let restored = await provider.receivedPrompts[turns[1].message.id]
        XCTAssertTrue(restored?.contains("Original answer") == true)
        XCTAssertTrue(restored?.contains("First") == true)
        await engine.handle(.threadClosed(turns[0].thread), from: provider)
        let afterClose = await engine.snapshot().state.conductor
        XCTAssertEqual(afterClose.threadID, turns[1].thread)
        XCTAssertEqual(afterClose.run?.turnID, turns[1].turn)
        let history = try await engine.history("main")
        XCTAssertEqual(history.first { $0.text == "Original answer" }?.producingModel, old.id)
    }

    func testPolicyChangeDuringOpenOverridesSessionDefaultAndPromptAtTurnStart() async throws {
        let (engine, provider) = try await setup([old, quick])
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        await provider.delayOpen(until: gate)
        try await engine.submit("Plan")
        try await eventually { await provider.openedModels.count == 1 }
        var settings = ProjectSettings()
        settings.modelOverrides[old.id] = false
        try await engine.configure(settings)
        release.finish()
        try await eventually { await provider.turns.count == 1 }
        let opened = await provider.openedModels
        let started = await provider.startedModels
        let prompts = await provider.receivedPrompts
        let prompt = try XCTUnwrap(prompts.values.first)
        XCTAssertEqual(opened, [.init(model: old.id, effort: "high"), .init(model: quick.id)])
        let retired = await provider.released
        XCTAssertEqual(retired, ["session-main"])
        XCTAssertEqual(started, [.init(model: quick.id)])
        XCTAssertTrue(prompt.contains("\(quick.id) [low]"))
        XCTAssertFalse(prompt.contains(old.id))
        let state = await engine.snapshot().state
        XCTAssertEqual(state.conductor.actualModel, quick.id)
    }

    func testSteeringAndSameModelPromptEffortAndSpeedChangesKeepSession() async throws {
        var model = old
        model.efforts.append("low")
        model.supportsFast = true
        let (engine, provider) = try await setup([model, quick])
        try await engine.submit("First")
        try await eventually { await engine.snapshot().state.conductor.run?.turnID != nil }
        try await engine.selectModel(.init(model: quick.id), for: "main")
        try await engine.submit("Still active")
        try await eventually { await provider.steers.first?.turn == "turn-0" }
        try await provider.complete("main")
        try await eventually { await engine.snapshot().state.conductor.run == nil }
        var settings = ProjectSettings()
        settings.instructions = "Use the updated prompt"
        try await engine.configure(settings)
        let choice = ModelSelection(model: model.id, effort: "low", fastMode: true)
        try await engine.selectModel(choice, for: "main")
        try await engine.submit("Next")
        try await eventually { await provider.turns.count == 2 }
        let threads = await provider.turns.map(\.thread)
        let last = await provider.startedModels.last
        let released = await provider.released
        XCTAssertTrue(released.isEmpty)
        XCTAssertEqual(threads.first, threads.last)
        XCTAssertEqual(last, choice)
    }

    func testEmptyAccountCatalogRejectsDispatchBeforeWorkerCreation() async throws {
        let (engine, _) = try await setup([])
        do {
            _ = try await engine.delegate(.init(name: "Blocked", prompt: "Check", model: .init(model: old.id)))
            XCTFail("Created a worker without an available model")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("No enabled models"))
        }
        let snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.state.agents.count, 1)
        XCTAssertTrue(snapshot.state.workspaces.isEmpty)
        XCTAssertTrue(snapshot.tickets.isEmpty)
    }

    func testUnavailableEnabledCatalogDoesNotFallThroughToProviderDefault() async throws {
        let (engine, provider) = try await setup([old, quick])
        var settings = ProjectSettings()
        settings.modelOverrides[old.id] = false
        try await engine.configure(settings)
        await provider.setModels([old])
        try await engine.refreshAccount()
        try await engine.submit("Do not send")
        try await eventually { await engine.snapshot().state.conductor.failure != nil }
        let opened = await provider.openedModels
        XCTAssertTrue(opened.isEmpty)
        let snapshot = await engine.snapshot()
        XCTAssertTrue(snapshot.models.isEmpty)
        XCTAssertEqual(snapshot.allModels, [old])
        XCTAssertEqual(snapshot.state.conductor.queue.first?.text, "Do not send")
    }
}

import Foundation
import XCTest
@testable import ConductorCore

extension DispatcherTests {
    func testContextSectionsSteerIndependentlyAndClearOnce() async throws {
        let (engine, provider) = try await setup()
        var settings = ProjectSettings()
        settings.sharedFiles = ["../outside.txt"]
        do {
            try await engine.configure(settings)
            XCTFail("A path outside the project must be rejected")
        } catch { XCTAssertTrue(error.localizedDescription.contains("inside the project")) }
        settings.memory = "first note"
        settings.sharedFiles = ["fixture.txt"]
        try await engine.configure(settings)
        try await engine.submit("Start")
        try await eventually { await engine.snapshot().state.conductor.run?.turnID != nil }
        let first = await provider.receivedPrompts.values.first ?? ""
        for value in ["first note", "fixture.txt", "test [low, high]", "concurrent", "Start"] {
            XCTAssertTrue(first.localizedCaseInsensitiveContains(value), first)
        }

        func steer(_ text: String) async throws -> String {
            try await engine.submit(text, files: [engine.location.root.appendingPathComponent("fixture.txt")])
            try await eventually { await provider.steers.last?.message.text == text }
            let id = await provider.steers.last?.message.id
            let prompt = await provider.receivedPrompts[try XCTUnwrap(id)]
            return try XCTUnwrap(prompt)
        }
        settings.maxWorkers = 9
        try await engine.configure(settings)
        let capacity = try await steer("Limit")
        XCTAssertTrue(capacity.contains("9 for workers, 4 for coordinators"))
        XCTAssertFalse(capacity.contains("first note") || capacity.contains("Shared files") || capacity.contains("test ["))
        settings.maxSubagents = 7
        try await engine.configure(settings)
        let helperLimit = try await steer("Helper limit")
        XCTAssertTrue(helperLimit.contains("7 for one-shot subagents and active side chat replies"))
        XCTAssertFalse(helperLimit.contains("first note") || helperLimit.contains("test ["))
        await provider.setModels([.init(id: "test", name: "Test", efforts: ["medium"], isDefault: true)])
        try await engine.refreshAccount()
        let models = try await steer("Catalog")
        XCTAssertTrue(models.contains("test [medium]"))
        XCTAssertFalse(models.contains("Concurrent turn limits") || models.contains("first note"))
        settings.memory = "next note"
        try await engine.configure(settings)
        let notes = try await steer("Notes")
        XCTAssertTrue(notes.hasPrefix("Project notes (reference only):\nnext note\n\nAttached paths:"))
        settings.memory = ""
        settings.sharedFiles = []
        try await engine.configure(settings)
        let cleared = try await steer("Clear")
        XCTAssertTrue(cleared.contains("Project notes cleared.") && cleared.contains("Shared file list cleared."))
        let unchanged = try await steer("Again")
        XCTAssertEqual(unchanged, "Attached paths:\n\(engine.location.root.path)/fixture.txt\n\nUser request:\nAgain")
    }

    func testContextOnlyAdvancesForConfirmedStartsAndSteers() async throws {
        let (engine, provider) = try await setup()
        await provider.set(startFailure: true)
        try await engine.submit("Start")
        try await eventually { await engine.snapshot().state.conductor.failure != nil }
        let failed = await engine.snapshot().state.conductor
        XCTAssertNil(failed.deliveredContext)
        await provider.set(steerFailure: true)
        try await engine.control("main", .resume)
        try await eventually { await engine.snapshot().state.conductor.run?.turnID == "turn-0" }
        let first = await provider.receivedPrompts.values.first
        XCTAssertTrue(first?.contains("test [low, high]") == true)
        var settings = ProjectSettings()
        settings.memory = "new note"
        try await engine.configure(settings)
        try await engine.submit("Follow up")
        try await eventually { await engine.snapshot().state.conductor.run?.turnID == "turn-1" }
        let id = await provider.turns.last?.message.id
        let retry = await provider.receivedPrompts[try XCTUnwrap(id)]
        XCTAssertEqual(retry, "Project notes (reference only):\nnew note\n\nUser request:\nFollow up")
    }

    func testContextSurvivesEarlyCompletionButResetsAfterRestartOrFreshSession() async throws {
        let (engine, provider) = try await setup()
        await provider.set(early: true)
        try await engine.submit("First")
        try await eventually { await engine.snapshot().state.conductor.canStartFreshSession }
        let saved = try ProjectJournal(storage: engine.location.storage, readOnly: true).load().conductor
        XCTAssertNil(saved.threadID)
        XCTAssertNil(saved.deliveredContext)
        let current = await engine.snapshot().state.conductor
        let resumed = await engine.prompt(for: DispatchMessage("Next", origin: .user), agent: current)
        XCTAssertEqual(resumed.text, "User request:\nNext")
        try await engine.startFreshSession("main", replacing: try XCTUnwrap(current.threadID))
        try await engine.submit("Fresh")
        try await eventually { await provider.turns.count == 2 }
        let id = await provider.turns.last?.message.id
        let fresh = await provider.receivedPrompts[try XCTUnwrap(id)]
        XCTAssertTrue(fresh?.contains("test [low, high]") == true)
    }

    func testContextTicketEditsAndNewReportsOnly() async throws {
        let (engine, provider) = try await setup()
        let worker = try await engine.delegate(.init(name: "Build", prompt: "Implement"))
        try await eventually { await engine.snapshot().state.agents[worker.id]?.run?.turnID != nil }
        let state = await engine.snapshot()
        var ticket = try XCTUnwrap(state.tickets.first)
        let active = try XCTUnwrap(state.state.agents[worker.id])
        let message = DispatchMessage("Update?", origin: .user)
        let previous = await engine.prompt(for: message, agent: active)
        XCTAssertEqual(previous.text, "User request:\nUpdate?")
        ticket.details = "New details"
        try await engine.saveTickets([ticket])
        let edited = await engine.prompt(for: message, agent: active)
        XCTAssertTrue(edited.text.hasPrefix("Assigned ticket \(ticket.id): Build\nNew details"))
        let initial = await provider.receivedPrompts.values.first
        XCTAssertTrue(initial?.contains("Assigned ticket \(ticket.id)") == true)
        XCTAssertEqual(initial?.components(separatedBy: "Implement").count, 2)

        _ = try await tool(engine, worker.id, "project_message_user", ["text": "First progress"])
        try await engine.submit("First question")
        try await eventually { await engine.snapshot().state.conductor.run?.turnID != nil }
        let first = await provider.turns.last?.message.id
        let initialReport = await provider.receivedPrompts[try XCTUnwrap(first)]
        XCTAssertTrue(initialReport?.contains("First progress") == true)
        _ = try await tool(engine, worker.id, "project_message_user", ["text": "Second progress"])
        try await eventually { await provider.steers.count == 1 }
        let last = await provider.steers.last?.message.id
        let next = await provider.receivedPrompts[try XCTUnwrap(last)]
        XCTAssertTrue(next?.contains("Second progress") == true)
        XCTAssertFalse(next?.contains("First progress") == true)
    }
}

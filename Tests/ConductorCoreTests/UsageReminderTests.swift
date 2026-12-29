import XCTest
@testable import ConductorCore

extension DispatcherTests {
    private func quota(_ left: Int, slot: String = "primary", expired: Bool = false) -> AccountSummary.UsageWindow {
        .init(id: .init(bucket: "codex", slot: slot), used: 100 - left, duration: 300,
              resets: Date().addingTimeInterval(expired ? -60 : 3600))
    }

    func testUsageToolReportsLimitingWindowAndManagesThresholds() async throws {
        let (engine, provider) = try await setup()
        for role in AgentRole.allCases {
            XCTAssertEqual(ProjectTools.definitions(role).contains { $0.name == "project_usage" }, role == .conductor)
        }
        XCTAssertFalse(ProjectTools.definitions(.conductor, remote: true).contains { $0.name == "project_usage" })
        await provider.setUsage(.init(windows: [quota(75), quota(13, slot: "secondary")]))
        try await engine.submit("Check usage")
        try await eventually { await engine.snapshot().state.conductor.run?.turnID != nil }
        let status = try await tool(engine, "main", "project_usage", ["action": "status"])
        XCTAssertEqual(status["remainingPercent"], 13)
        XCTAssertEqual(status["windows"].array?.count, 2)
        let reached = try await tool(engine, "main", "project_usage", ["action": "set", "remainingPercent": 15])
        XCTAssertEqual(reached["alreadyReached"], true)
        for _ in 0..<2 {
            let result = try await tool(engine, "main", "project_usage", ["action": "set", "remainingPercent": 10])
            XCTAssertEqual(result["reminders"], [10])
        }
        let saved = try ProjectJournal(storage: engine.location.storage, readOnly: true).load()
        XCTAssertEqual(saved.usageReminders, [10])
        let cancelled = try await tool(engine, "main", "project_usage", ["action": "cancel", "remainingPercent": 10])
        XCTAssertEqual(cancelled["reminders"], [])
        do {
            _ = try await engine.usageTool(["action": "set", "remainingPercent": -1], agent: .main)
            XCTFail("Invalid threshold accepted")
        } catch {}
    }

    func testUsageReminderCoalescesOnceAcrossPauseAndIgnoresExpiredWindows() async throws {
        let (engine, provider) = try await setup()
        await engine.setProjectPaused(true)
        for threshold in [20, 10, 5] {
            _ = try await engine.usageTool(["action": "set", "remainingPercent": .int(threshold)], agent: .main)
        }
        await engine.updateLimits([quota(0, expired: true)])
        let before = await engine.snapshot().state
        XCTAssertTrue(before.conductor.queue.isEmpty)
        await engine.updateLimits([quota(9)])
        await engine.updateLimits([quota(8)])
        let state = await engine.snapshot().state
        XCTAssertEqual(state.usageReminders, [5])
        XCTAssertEqual(state.conductor.queue.count, 1)
        let reminder = try XCTUnwrap(state.conductor.queue.first)
        XCTAssertFalse(reminder.isForUser)
        XCTAssertTrue(reminder.text.contains("20%, 10%"))
        XCTAssertTrue(reminder.text.contains("9% remaining"))
        await engine.setProjectPaused(false)
        try await eventually { await provider.turns.first?.message.id == reminder.id }
    }

    func testUsageReminderSteersActiveConductorOnce() async throws {
        let (engine, provider) = try await setup()
        try await engine.submit("Check progress")
        try await eventually { await engine.snapshot().state.conductor.run?.turnID != nil }
        _ = try await tool(engine, "main", "project_usage", ["action": "set", "remainingPercent": 10])
        await engine.updateLimits([quota(10)])
        await engine.updateLimits([quota(9)])
        try await eventually { await provider.steers.count == 1 }
        let sent = await provider.steers
        XCTAssertEqual(sent.first?.message.origin, .conductor)
        XCTAssertFalse(sent.first?.message.isForUser ?? true)
        let remaining = try await tool(engine, "main", "project_usage", ["action": "list"])
        XCTAssertEqual(remaining["reminders"], [])
    }

    func testUsageReminderChecksWithoutSidebar() async throws {
        let (engine, provider) = try await setup()
        await provider.setUsage(.init(windows: [quota(10)]))
        _ = try await engine.usageTool(["action": "set", "remainingPercent": 10], agent: .main)
        await engine.tick(now: Date().addingTimeInterval(301))
        try await eventually { await provider.turns.first?.message.text.contains("10% remaining") == true }
        let flags = await engine.snapshot().state.usageReminders
        XCTAssertEqual(flags, [])
    }
}

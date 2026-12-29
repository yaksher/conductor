import XCTest
@testable import ConductorCore

extension DispatcherTests {
    func testWidgetToolsRequireLocalRevisionAndRevokeOnEdit() async throws {
        let (engine, _) = try await setup()
        for role in AgentRole.allCases {
            XCTAssertEqual(ProjectTools.definitions(role).contains { $0.name == "project_widgets" }, role == .conductor)
        }
        XCTAssertFalse(ProjectTools.definitions(.conductor, remote: true).contains { $0.name == "project_widgets" })
        try await engine.submit("Add a button")
        try await eventually { await engine.snapshot().state.conductor.run?.turnID != nil }
        let result = try await tool(engine, "main", "project_widgets", [
            "action": "install", "name": "Review", "script": "echo hello", "icon": "checkmark.circle"
        ])
        let saved = try ProjectJournal(storage: engine.location.storage, readOnly: true).load()
        let widget = try XCTUnwrap(saved.widgets?.first)
        XCTAssertEqual(result["id"].string, widget.id)
        let run = try await engine.beginWidget(widget)
        let response = try await engine.widgetCall(run, name: "project_batch", args: ["calls": [
            ["tool": "project_memory", "arguments": ["action": "append", "text": "widget note"]],
            ["tool": "project_memory", "arguments": ["action": "read"]]
        ]])
        XCTAssertTrue(response.contains("widget note"))
        _ = try await engine.widgetCall(run, name: "project_message_user", args: ["text": "Widget done"])
        let history = try await engine.history(Agent.mainID)
        XCTAssertEqual(history.last?.text, "Widget done")
        _ = try await engine.widgetTool(["action": "update", "id": .string(widget.id), "name": "Review",
                                         "icon": "checkmark", "script": "echo changed"], agent: .main)
        do {
            _ = try await engine.widgetCall(run, name: "project_settings", args: [:])
            XCTFail("Stale run")
        } catch {}
        do {
            _ = try await engine.beginWidget(widget)
            XCTFail("Stale widget")
        } catch {}
        _ = try await engine.widgetTool(["action": "remove", "id": .string(widget.id)], agent: .main)
        let state = await engine.snapshot().state
        XCTAssertEqual(state.widgets, [])
    }

    func testWidgetGrantExpiresAtEndAndRespectsPause() async throws {
        let (engine, _) = try await setup()
        try await engine.installAppWidget()
        let state = await engine.snapshot().state
        let widget = try XCTUnwrap(state.widgets?.first)
        let run = try await engine.beginWidget(widget)
        await engine.setProjectPaused(true)
        do {
            _ = try await engine.widgetCall(run, name: "project_agents", args: [:])
            XCTFail("Paused widget")
        } catch {}
        await engine.setProjectPaused(false)
        await engine.endWidget(run)
        do {
            _ = try await engine.widgetCall(run, name: "project_agents", args: [:])
            XCTFail("Ended widget")
        } catch {}
    }
}

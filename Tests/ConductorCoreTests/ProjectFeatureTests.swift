import XCTest
@testable import ConductorCore

final class ProjectFeatureTests: XCTestCase {
    func testProjectLookupMatchesRootOnLaterPageAndCreatesOnlyWhenAbsent() async throws {
        let root = URL(fileURLWithPath: "/Users/example/Widget")
        var calls = [String]()
        let row: JSONValue = ["id": "existing", "name": "Custom", "roots": [["path": "/other"], ["path": .string(root.path)]]]
        let found = try await CodexProject.resolve(root) { method, params in
            calls.append(method)
            if params["cursor"] == "next" { return ["data": [row]] }
            return ["data": [["id": "wrong", "name": "Widget", "roots": [["path": "/different/Widget"]]]], "nextCursor": "next"]
        }
        XCTAssertEqual(found, "existing")
        XCTAssertEqual(calls, ["project/list", "project/list"])
        var keys = Set<String>()
        for _ in 0..<2 {
            _ = try await CodexProject.resolve(root) { method, params in
                if method == "project/list" { return ["data": []] }
                XCTAssertEqual(method, "project/create")
                XCTAssertEqual(params["name"], "Widget")
                XCTAssertEqual(params["roots"], [["path": .string(root.path)]])
                keys.insert(try XCTUnwrap(params["idempotencyKey"].string))
                return ["project": row]
            }
        }
        XCTAssertEqual(keys.count, 1)
    }

    func testInvalidLookupCannotCreateProject() async {
        do {
            _ = try await CodexProject.resolve(.temporaryDirectory) { method, _ in
                XCTAssertEqual(method, "project/list")
                return ["data": [], "nextCursor": "loop"]
            }
            XCTFail("Expected cursor error")
        } catch {}
    }

    func testFastCapabilityAndNonStickyTurn() throws {
        XCTAssertTrue(CodexProvider.supportsFast(["serviceTiers": [["id": "priority"]]]))
        XCTAssertTrue(CodexProvider.supportsFast(["additionalSpeedTiers": ["fast"]]))
        XCTAssertFalse(CodexProvider.supportsFast(["serviceTiers": [["id": "ultrafast"]]]))
        let model = ModelOption(id: "quick", name: "Quick", efforts: ["high"], supportsFast: true)
        let catalog = ModelCatalog([model], settings: .init())
        var config = ThreadConfiguration(agent: .main, directory: .temporaryDirectory, instructions: "",
                                         permissions: .init(), tools: [], environment: [:])
        for fast in [true, false, nil] as [Bool?] {
            config.agent.model = try catalog.resolved(.init(effort: "high", fastMode: fast))
            let params = CodexProvider.turnParams(thread: "t", message: .init("go", origin: .user), prompt: "go", config: config)
            XCTAssertEqual(params["serviceTierForTurn"].string, fast.map { $0 ? "priority" : "default" })
            XCTAssertEqual(params["effort"], "high")
        }
        var settings = ProjectSettings()
        settings.defaultWorker = .init(model: "quick", effort: "high")
        let request = try settings.launchSelection(.init(fastMode: true), for: .worker, catalog: catalog)
        XCTAssertEqual(request, .init(model: "quick", effort: "high", fastMode: true))
        let standard = ModelCatalog([.init(id: "basic", name: "Basic", efforts: [])], settings: .init())
        XCTAssertThrowsError(try standard.validate(.init(fastMode: true)))
        XCTAssertNil(try standard.resolved(.init(fastMode: true)).fastMode)
        XCTAssertNil(try JSONDecoder().decode(ModelSelection.self, from: Data("{}".utf8)).fastMode)
    }

    func testLegacyRoutesDecodeAndDiamondIsNotCycle() throws {
        var routes = try JSONDecoder().decode(ReportRouting.self, from: Data(#"{"threads":{"a":"b"},"workspaces":{"w":"b"}}"#.utf8))
        XCTAssertEqual(routes.threads["a"], ["b"])
        routes.threads = ["a": ["b","c"], "b": ["d"], "c": ["d"]]
        XCTAssertFalse(routes.hasCycle(from: "a"))
        routes.threads["c"] = ["d","a"]
        XCTAssertTrue(routes.hasCycle(from: "a"))
        XCTAssertEqual(try JSONDecoder().decode(ReportRouting.self, from: JSONEncoder().encode(routes)).json, routes.json)
    }
}

extension DispatcherTests {
    func testConductorScheduleToolLifecycle() async throws {
        let (engine, _) = try await setup()
        for role in AgentRole.allCases {
            XCTAssertEqual(ProjectTools.definitions(role).contains { $0.name == "project_schedules" }, role == .conductor)
        }
        try await engine.submit("schedule")
        try await eventually { await engine.snapshot().state.conductor.run?.turnID != nil }
        let start = Date()
        let created = try await tool(engine, Agent.mainID, "project_schedules",
                                     ["action": "create", "title": "Review", "prompt": "Check", "intervalMinutes": 3])
        let id = created["id"]
        let snapshot = await engine.snapshot()
        let schedule = try XCTUnwrap(snapshot.state.schedules.first)
        XCTAssertEqual(schedule.nextRun.timeIntervalSince(start), 180, accuracy: 3)
        XCTAssertEqual(schedule.agentID, Agent.mainID)
        let changed = try await tool(engine, Agent.mainID, "project_schedules",
                                     ["action": "update", "id": id, "enabled": false, "intervalMinutes": 7])
        XCTAssertEqual(changed["intervalMinutes"], 7)
        XCTAssertEqual(changed["enabled"], false)
        _ = try await engine.scheduleTool(["action": "delete", "id": id], agent: .main)
        let end = await engine.snapshot()
        XCTAssertTrue(end.state.schedules.isEmpty)
    }

    func testMultipleRecipientsGetOneResultEach() async throws {
        let (engine, provider) = try await setup()
        try await engine.submit("Coordinate")
        let a = try await engine.delegate(.init(name: "A", prompt: "", role: .coordinator))
        let b = try await engine.delegate(.init(name: "B", prompt: "", role: .coordinator))
        let worker = try await engine.delegate(.init(name: "W", prompt: "Go"))
        try await eventually { await engine.snapshot().state.agents[worker.id]?.run?.turnID != nil }
        let recipients: JSONValue = [.string(a.path), .string(b.path), .string(a.id)]
        let route: JSONValue = ["action": "set", "workspace": .string(try XCTUnwrap(worker.workspaceID)), "coordinators": recipients]
        let saved = try await tool(engine, Agent.mainID, "project_settings", ["reportRouting": route])
        XCTAssertEqual(saved["workspaces"][worker.workspaceID!], [.string(a.id), .string(b.id)])
        try await provider.complete(worker.id, "Finished")
        try await eventually {
            let state = await engine.snapshot().state
            return [a,b].allSatisfy { state.agents[$0.id]?.run?.turnID != nil }
        }
        let state = await engine.snapshot().state
        for recipient in [a,b] {
            let agent = try XCTUnwrap(state.agents[recipient.id])
            XCTAssertEqual(agent.run?.message.author?.id, worker.id)
            XCTAssertTrue(agent.run?.message.text.hasSuffix("\nFinished") == true)
            XCTAssertEqual(agent.run?.message.text, state.agents[a.id]?.run?.message.text)
            XCTAssertNil(agent.run?.message.parentAssignmentID)
            XCTAssertTrue(agent.queue.isEmpty)
        }
        XCTAssertNotEqual(state.agents[a.id]?.run?.message.id, state.agents[b.id]?.run?.message.id)
    }
}

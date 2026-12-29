import XCTest
@testable import ConductorCore

extension DispatcherTests {
    func testFrontendDesignToolAndBatch() async throws {
        let name = "project_frontend_design"
        var legacy = Agent.main
        legacy.threadID = "previous"
        legacy.toolsetVersion = 7
        XCTAssertTrue(legacy.hasOlderTools)
        for role in AgentRole.allCases {
            let tools = ProjectTools.definitions(role)
            let tool = try XCTUnwrap(tools.first { $0.name == name })
            XCTAssertEqual(tool.schema["properties"], .object([:]))
            XCTAssertEqual(tool.schema["additionalProperties"], false)
            let batch = try XCTUnwrap(tools.first { $0.name == "project_batch" })
            let names = try XCTUnwrap(batch.schema["properties"]["calls"]["items"]["properties"]["tool"]["enum"].array)
            XCTAssertTrue(names.contains(.string(name)))
            XCTAssertEqual(names.contains("project_dispatch"), role != .subagent)
        }

        let (engine, _) = try await setup()
        let worker = try await engine.delegate(.init(name: "UI", prompt: "Inspect layout"))
        let helper = try await engine.delegate(.init(name: "Review", prompt: "Check labels", role: .subagent,
                                                     parentID: worker.id))
        for agent in [worker, helper] {
            try await eventually { await engine.snapshot().state.agents[agent.id]?.run?.turnID != nil }
            let config = try await engine.configuration(for: agent)
            XCTAssertTrue(config.instructions.contains("Only for frontend work, call project_frontend_design"))
            let direct = try await tool(engine, agent.id, name, [:])
            XCTAssertEqual(direct, .string(ConductorPromptCatalog.frontend(model: config.agent.model.model)))
            let batch = try await tool(engine, agent.id, "project_batch", ["calls": [
                ["tool": .string(name), "arguments": [:]],
                ["tool": .string(name), "arguments": ["model": "other"]]
            ]])
            let replies = try XCTUnwrap(batch.array)
            XCTAssertEqual(replies.first?["result"], direct)
            XCTAssertEqual(replies.last?["ok"], false)
        }
    }

    func testRolePolicyFollowsResolvedModelAndEnabledHelpersWithCustomPrompts() async throws {
        let (engine, provider) = try await setup()
        let astra = "gpt-6.3-astra"
        let luna = "gpt-6-luna"
        let mini = "gpt-5-mini"
        await provider.setModels([astra, luna, mini].map { ModelOption(id: $0, name: $0, efforts: ["low"]) })
        try await engine.refreshAccount()
        var settings = ProjectSettings()
        settings.prompts = PromptLibrary()
        settings.prompts.add(.init(name: "Custom", text: "Check labels."), to: [.worker])
        settings.instructions = "Keep scope narrow."
        settings.defaultSubagent = .init(model: mini)
        try await engine.configure(settings)
        var worker = try await engine.delegate(.init(name: "UI", prompt: ""))
        let saved = "Check labels.\n\nKeep scope narrow."
        let large = try await engine.configuration(for: worker)
        XCTAssertEqual(large.agent.model.model, astra)
        XCTAssertTrue(large.instructions.contains("5 minutes"))
        XCTAssertTrue(large.systemPrompt?.contains("role subagent and model \(mini)") == true)
        XCTAssertTrue(large.systemPrompt?.hasSuffix(saved) == true)
        worker.model = .init(model: luna)
        let small = try await engine.configuration(for: worker)
        XCTAssertEqual(small.systemPrompt, saved)
        worker.model = .init(model: astra)
        settings.modelOverrides[mini] = false
        try await engine.configure(settings)
        let fallback = try await engine.configuration(for: worker)
        XCTAssertTrue(fallback.systemPrompt?.contains("role subagent and model \(luna)") == true)
        settings = await engine.snapshot().state.settings
        settings.modelOverrides[luna] = false
        try await engine.configure(settings)
        let alone = try await engine.configuration(for: worker)
        XCTAssertEqual(alone.systemPrompt, saved)
        for role in [AgentRole.conductor, .coordinator] {
            XCTAssertTrue(RolePolicy.instructions(for: role).contains("Delegate all nontrivial work through project_dispatch"))
        }
        XCTAssertTrue(RolePolicy.instructions(for: .subagent).contains("Do not delegate further"))
    }
}

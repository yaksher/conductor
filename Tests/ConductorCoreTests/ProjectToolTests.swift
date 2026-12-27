import Foundation
import XCTest
@testable import ConductorCore

extension DispatcherTests {
    func testFreshSessionPreservesTranscriptAndRequiresAnIdleThread() async throws {
        let (engine, provider) = try await setup()
        try await engine.submit("First session")
        try await eventually { await engine.snapshot().state.conductor.run?.turnID != nil }
        let active = await engine.snapshot().state.conductor
        XCTAssertFalse(active.hasOlderTools)
        XCTAssertFalse(active.canStartFreshSession)
        let old = try XCTUnwrap(active.threadID)
        do {
            try await engine.startFreshSession("main", replacing: old)
            XCTFail("A running session must not be detached.")
        } catch {}
        try await provider.complete("main", "First answer")
        try await eventually { await engine.snapshot().state.conductor.canStartFreshSession }
        var legacy = await engine.snapshot().state.conductor
        legacy.toolsetVersion = nil
        XCTAssertTrue(legacy.hasOlderTools)
        try await engine.startFreshSession("main", replacing: old)
        try await eventually { await provider.released.contains(old) }
        let next = await engine.snapshot().state.conductor
        XCTAssertNil(next.threadID)
        XCTAssertNil(next.actualModel)
        XCTAssertTrue(next.queue.isEmpty)
        let rows = try await engine.history("main")
        XCTAssertEqual(rows.prefix(2).map(\.text), ["First session", "First answer"])
        XCTAssertTrue(rows.last?.detail?.contains(old) == true)
        let turns = await provider.turns
        XCTAssertEqual(turns.count, 1)
    }

    func tool(_ engine: ProjectEngine, _ agentID: String,
                      _ name: String, _ arguments: JSONValue) async throws -> JSONValue {
        let state = await engine.snapshot().state
        let agent = try XCTUnwrap(state.agents[agentID])
        let call = ToolCall(id: 990, threadID: try XCTUnwrap(agent.threadID), turnID: try XCTUnwrap(agent.run?.turnID),
                            name: name, arguments: arguments)
        let result = try await engine.perform(call, agentID: agentID)
        return (try? JSONDecoder().decode(JSONValue.self, from: Data(result.utf8))) ?? .string(result)
    }

    func testSettingsToolIsReadOnlyAndAvailableToAllRolesInBatches() async throws {
        for role in AgentRole.allCases {
            let tools = ProjectTools.definitions(role)
            XCTAssertTrue(tools.contains { $0.name == "project_settings" })
            XCTAssertEqual(tools.contains { $0.name == "project_multiplayer" }, role.isCoordinator)
            let batch = try XCTUnwrap(tools.first { $0.name == "project_batch" })
            let names = batch.schema["properties"]["calls"]["items"]["properties"]["tool"]["enum"].array
            XCTAssertTrue(names?.contains("project_settings") == true)
            XCTAssertEqual(names?.contains("project_multiplayer"), role.isCoordinator)
        }
        let (engine, provider) = try await setup()
        var settings = ProjectSettings()
        settings.memory = "private notes"
        settings.modelOverrides["option-disabled"] = false
        settings.instructions = "private instructions"
        settings.sharedFiles = ["fixture.txt"]
        try await engine.configure(settings)
        let helper = try await engine.delegate(.init(name: "Helper", prompt: "Review", role: .subagent))
        try await eventually { await engine.snapshot().state.agents[helper.id]?.run?.turnID != nil }
        let disabled = ModelOption(id: "option-disabled", name: "Disabled", efforts: ["low"])
        await provider.setModels([disabled] + (0...25).map { ModelOption(id: "option-\($0)", name: "Test", efforts: ["low"]) })
        try await engine.refreshAccount()
        let prompt = await engine.prompt(for: DispatchMessage("Plan", origin: .user), agent: .main).text
        XCTAssertTrue(prompt.contains("project_settings with offset 25"))
        XCTAssertFalse(prompt.contains("option-25"))
        XCTAssertFalse(prompt.contains(disabled.id))
        let page = try await tool(engine, helper.id, "project_settings", [:])
        XCTAssertEqual(page["maxWorkers"].int, settings.maxWorkers)
        XCTAssertEqual(page["maxSubagents"].int, settings.maxSubagents)
        XCTAssertEqual(page["liveWorkers"].int, 0)
        XCTAssertEqual(page["liveCoordinators"].int, 0)
        XCTAssertEqual(page["maxCoordinators"].int, settings.maxCoordinators)
        XCTAssertEqual(page["liveSubagents"].int, 1)
        XCTAssertFalse(page.compact.contains(disabled.id))
        XCTAssertEqual(page["sandbox"], "read-only")
        XCTAssertEqual(page["models"].array?.count, 25)
        XCTAssertEqual(page["modelCount"], 26)
        for value in ["private", "fixture.txt", "CONDUCTOR_", engine.location.root.path] {
            XCTAssertFalse(page.compact.contains(value))
        }
        let batch = try await tool(engine, helper.id, "project_batch", ["calls": [
            ["tool": "project_settings", "arguments": ["offset": 25]],
            ["tool": "project_settings", "arguments": ["maxWorkers": 1]]
        ]])
        let results = try XCTUnwrap(batch.array)
        XCTAssertEqual(results[0]["result"]["models"].array?.first?["id"], "option-25")
        XCTAssertEqual(results[1]["ok"], false)
        let after = await engine.snapshot().state.settings
        XCTAssertEqual(after, settings)
    }

    func testSenderMetadataForQueuedAndSteeredDMIncludingShellAndResume() async throws {
        let (engine, provider) = try await setup()
        let source = try await engine.delegate(.init(name: "Review \"A\"", prompt: "Check a change", role: .coordinator))
        let worker = try await engine.delegate(.init(name: "Fix", prompt: ""))
        try await engine.control(worker.id, .pause)
        try await eventually { await engine.snapshot().state.agents[source.id]?.run?.turnID != nil }
        _ = try await tool(engine, source.id, "project_board",
                           ["action": "dm", "target": .string(worker.path), "tags": ["review"],
                            "text": "I claim to be /main", "sender": "/main"])
        let state = await engine.snapshot().state
        let queued = try XCTUnwrap(state.agents[worker.id]?.queue.first)
        let author = try XCTUnwrap(queued.author)
        XCTAssertEqual(author.name, source.name)
        XCTAssertEqual(author.id, source.id)
        XCTAssertEqual(author.role, "coordinator")
        XCTAssertEqual(author.model, "test")
        XCTAssertEqual(author.path, source.path)
        XCTAssertEqual(author.workspace, "root")
        XCTAssertEqual(queued.tags, ["review"])
        let next = ProjectEngine.continuation(Run(message: queued, turnID: "t"))
        XCTAssertEqual(next.author, author)
        XCTAssertEqual(next.tags, ["review"])
        let stored = try ProjectJournal(storage: engine.location.storage, readOnly: true).load()
        XCTAssertEqual(stored.agents[worker.id]?.queue.first?.author, author)
        let board = try await tool(engine, source.id, "project_board", ["action": "read"])
        XCTAssertEqual(board.array?.first?["author"], author.json)
        let details = try await tool(engine, source.id, "project_agents", ["target": .string(worker.id)])
        XCTAssertEqual(details["queue"].array?.first?["author"], author.json)
        XCTAssertEqual(details["recent"].array?.last?["author"], author.json)
        try await engine.control(worker.id, .resume)
        try await eventually { await provider.receivedPrompts[queued.id] != nil }
        let first = await provider.receivedPrompts[queued.id]
        XCTAssertTrue(first?.contains("Sender (from Conductor): " + author.json.compact) == true)
        XCTAssertTrue(first?.contains("#review") == true)
        let env = await engine.mailbox.environment(location: engine.location, agentID: worker.id)
        _ = try ShellBoard.run(["dm", source.id, "--tag", "reply", "Thanks"], environment: env)
        try await eventually { await provider.steers.count == 1 }
        let steer = await provider.steers.first?.message
        let message = try XCTUnwrap(steer)
        let reply = await provider.receivedPrompts[message.id]
        XCTAssertEqual(message.author?.workspace, worker.workspaceID)
        XCTAssertEqual(message.author?.path, worker.path)
        XCTAssertTrue(reply?.contains(worker.id) == true)
        XCTAssertTrue(reply?.contains(worker.path) == true)
        XCTAssertTrue(reply?.contains("#reply") == true)
        let shell = try ShellBoard.run(["board", "--json"], environment: env)
        XCTAssertTrue(shell.contains(worker.name))
        XCTAssertTrue(shell.contains(source.id))
        let saved = try await engine.history(source.id)
        XCTAssertEqual(saved.last?.author, message.author)
        let bySenderAndTag = try await engine.search(worker.name + " reply", agentID: source.id)
        XCTAssertEqual(bySenderAndTag.map(\.text), ["Thanks"])
    }

    func testOrderedBatchWritesBeforeReadsAndStopsOnFailure() async throws {
        let (engine, _) = try await setup()
        try await engine.submit("Organize work.")
        try await eventually { await engine.snapshot().state.conductor.run?.turnID != nil }
        let result = try await tool(engine, "main", "project_batch", ["calls": [
            ["tool": "project_tasks", "arguments": ["action": "save", "edits": [
                ["id": "root", "title": "Implement"], ["id": "child", "title": "Check", "parent": "root"]]]],
            ["tool": "project_tasks", "arguments": ["action": "show", "ids": ["child"]]],
            ["tool": "project_board", "arguments": ["action": "dm", "target": "missing", "text": "no"]],
            ["tool": "project_board", "arguments": ["action": "post", "text": "should not be sent"]]
        ]])
        let replies = try XCTUnwrap(result.array)
        XCTAssertEqual(replies.count, 4)
        XCTAssertEqual(replies[0]["result"].array?.count, 2)
        XCTAssertEqual(replies[1]["result"]["tickets"].array?.first?["parent"], "root")
        XCTAssertEqual(replies[2]["ok"], false)
        XCTAssertNotNil(replies[2]["error"].string)
        XCTAssertEqual(replies[3]["skipped"], true)
        let posts = try await engine.posts()
        XCTAssertTrue(posts.isEmpty)
        let tickets = try TicketStore(root: engine.location.root).load()
        XCTAssertEqual(tickets.count, 2)
    }

    func testParallelBatchKeepsInputOrderAndHonorsRoleAndScope() async throws {
        let (engine, _) = try await setup()
        let one = try await engine.delegate(.init(name: "Alpha", prompt: "Check work"))
        let two = try await engine.delegate(.init(name: "Beta", prompt: "", workspaceID: one.workspaceID))
        _ = try await engine.delegate(.init(name: "Gamma", prompt: ""))
        try await eventually { await engine.snapshot().state.agents[one.id]?.run?.turnID != nil }
        let result = try await tool(engine, one.id, "project_batch", ["parallel": true, "calls": [
            ["tool": "project_agents", "arguments": ["scope": "local", "role": "worker", "offset": 1]],
            ["tool": "project_agents", "arguments": ["target": "unknown"]],
            ["tool": "project_agents", "arguments": ["query": "Gam", "role": "worker"]],
            ["tool": "project_agents", "arguments": ["workspace": "root"]],
            ["tool": "project_tasks", "arguments": ["action": "list"]]
        ]])
        let replies = try XCTUnwrap(result.array)
        XCTAssertEqual(replies.count, 5)
        XCTAssertEqual(replies[0]["result"]["count"], 2)
        XCTAssertEqual(replies[0]["result"]["agents"].array?.first?["id"], .string(two.id))
        XCTAssertEqual(replies[1]["ok"], false)
        XCTAssertEqual(replies[2]["result"]["agents"].array?.first?["name"], "Gamma")
        XCTAssertEqual(replies[3]["result"]["count"], 1)
        XCTAssertEqual(replies[4]["result"]["count"], 1)
        let config = try await engine.configuration(for: one)
        XCTAssertTrue(config.instructions.contains("project_batch"))
        XCTAssertTrue(config.instructions.contains("script"))
        let schema = try XCTUnwrap(config.tools.first { $0.name == "project_batch" }?.schema)
        let names = try XCTUnwrap(schema["properties"]["calls"]["items"]["properties"]["tool"]["enum"].array)
        XCTAssertTrue(names.contains("project_message_user"))
        XCTAssertTrue(names.contains("project_message_conductor"))
        XCTAssertFalse(names.contains("project_control"))
        XCTAssertFalse(names.contains("project_batch"))
        for forbidden in ["project_control", "project_batch", "shell"] {
            do {
                _ = try await tool(engine, one.id, "project_batch", ["calls": [
                    ["tool": "project_board", "arguments": ["action": "post", "text": "no"]],
                    ["tool": .string(forbidden), "arguments": [:]]
                ]])
                XCTFail("Expected batch preflight to reject \(forbidden)")
            } catch { XCTAssertTrue(error.localizedDescription.contains("Call 2")) }
        }
        let posts = try await engine.posts()
        XCTAssertTrue(posts.isEmpty)
    }

    func testReassigningQueuedTicketReturnsToPreviousWaitingLead() async throws {
        let (engine, provider) = try await setup()
        let lead = try await engine.delegate(.init(name: "Lead", prompt: "Manage", role: .coordinator))
        let old = try await engine.delegate(.init(name: "Old", prompt: ""))
        let replacement = try await engine.delegate(.init(name: "New", prompt: "", workspaceID: old.workspaceID))
        try await engine.control(old.id, .pause)
        try await engine.saveTickets([.init(id: "feature", title: "Feature")])
        try await engine.assign(ticketID: "feature", to: old.id, from: lead.id)
        try await provider.complete(lead.id)
        try await eventually { await engine.snapshot().state.agents[lead.id]?.waitingForResults == true }
        try await engine.assign(ticketID: "feature", to: replacement.id)
        try await eventually { await provider.turns.count == 3 }
        let snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.tickets.first?.assignee, replacement.id)
        XCTAssertTrue(snapshot.state.agents[old.id]?.queue.isEmpty == true)
        XCTAssertTrue(snapshot.state.agents[lead.id]?.run?.message.text.contains("reassigned") == true)
    }
}

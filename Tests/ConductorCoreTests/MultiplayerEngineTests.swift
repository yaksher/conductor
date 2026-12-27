import Foundation
import XCTest
@testable import ConductorCore

private struct TestNetwork {
    let incoming = AsyncThrowingStream<MultiplayerLink, Error>.makeStream()
    var listener: MultiplayerListener {
        MultiplayerListener(invite: "private-test-value", connections: incoming.stream, close: { incoming.continuation.finish() })
    }

    func connect(_ client: ProjectEngine, name: String = "Client", key: String = "client-key",
                 observe: @escaping @Sendable (Data) async -> Bool = { _ in true }) async throws {
        let up = AsyncThrowingStream<Data, Error>.makeStream()
        let down = AsyncThrowingStream<Data, Error>.makeStream()
        let close: @Sendable () -> Void = { up.continuation.finish(); down.continuation.finish() }
        let server = MultiplayerLink(peerID: key, frames: up.stream, send: { data in
            if await observe(data) { down.continuation.yield(data) } else { close() }
        }, close: close)
        let remote = MultiplayerLink(peerID: "host-key", frames: down.stream, send: { up.continuation.yield($0) }, close: close)
        try await client.prepareJoin(name: name)
        incoming.continuation.yield(server)
        try await client.join(remote)
    }
}

final class MultiplayerEngineTests: XCTestCase {
    private func project(_ fixture: ProjectFixture) async throws -> (ProjectEngine, TestProvider) {
        let provider = TestProvider()
        let engine = try ProjectEngine(location: fixture.location, sideChatReply: { _ in
            try await Task.sleep(for: .seconds(30))
            return "Late answer"
        }, provider: { provider })
        await engine.connect()
        addTeardownBlock {
            await engine.shutdown()
            withExtendedLifetime(fixture) {}
        }
        return (engine, provider)
    }

    private func copy(of host: ProjectFixture) throws -> ProjectFixture {
        let local = try ProjectFixture()
        // Both fixtures start with identical file contents. Copy the actual
        // parent so commit timestamps cannot cause unrelated histories.
        try local.git("fetch", "-q", host.location.root.path, "HEAD")
        try local.git("update-ref", "refs/heads/main", "FETCH_HEAD")
        return local
    }

    private func perform(_ tool: String, _ args: JSONValue, on engine: ProjectEngine, as id: String) async throws -> String {
        let snapshot = await engine.snapshot()
        let agent = try XCTUnwrap(snapshot.state.agents[id])
        let call = ToolCall(id: 2, threadID: try XCTUnwrap(agent.threadID), turnID: try XCTUnwrap(agent.run?.turnID),
                            name: tool, arguments: args)
        return try await engine.perform(call, agentID: id)
    }

    func testHostingStartsPrivateMainWithCurrentToolsAndPreservesLiveContext() async throws {
        let fixture = try ProjectFixture()
        let network = TestNetwork()
        let previous = "previous-codex-session"
        do {
            let journal = try ProjectJournal(storage: fixture.location.storage)
            var state = ProjectState()
            state.agents[Agent.mainID]?.threadID = previous
            state.agents[Agent.mainID]?.toolsetVersion = 1
            try journal.save(state)
        }
        let (host, provider) = try await project(fixture)
        try await host.startHosting(network.listener, name: "Host")
        try await host.submit("Continue on the existing session")
        try await eventually { await host.snapshot().state.conductor.run?.turnID != nil }
        let resumed = await host.snapshot().state.conductor
        XCTAssertFalse(resumed.hasOlderTools)
        XCTAssertNotEqual(resumed.threadID, previous)
        let oldParams = try await host.configuration(for: resumed)
        XCTAssertEqual(CodexProvider.openParams(oldParams)["ephemeral"], true)
        let oldInput = await provider.receivedPrompts.values.first
        XCTAssertTrue(try XCTUnwrap(oldInput).contains("project_multiplayer"))
        try await provider.complete(Agent.mainID)
        try await eventually { await host.snapshot().state.conductor.canStartFreshSession }
        try await host.startFreshSession(Agent.mainID, replacing: try XCTUnwrap(resumed.threadID))
        let reset = await host.snapshot().state.conductor
        let newParams = try await host.configuration(for: reset)
        let names = CodexProvider.openParams(newParams)["dynamicTools"].array?.compactMap { $0["name"].string }
        XCTAssertTrue(names?.contains("project_multiplayer") == true)
        XCTAssertTrue(names?.contains("project_settings") == true)
        try await host.submit("Start a new session")
        try await eventually { await host.snapshot().state.conductor.run?.turnID != nil }
        let fresh = await host.snapshot().state.conductor
        XCTAssertFalse(fresh.hasOlderTools)
        XCTAssertEqual(fresh.toolsetVersion, Agent.currentToolset)
        XCTAssertNotEqual(fresh.threadID, previous)
        XCTAssertTrue(ProjectTools.definitions(for: fresh).contains { $0.name == "project_multiplayer" })
        let turns = await provider.turns
        XCTAssertEqual(turns.map(\.thread), [try XCTUnwrap(resumed.threadID), try XCTUnwrap(fresh.threadID)])
        let prompts = await provider.receivedPrompts
        let first = try XCTUnwrap(prompts[try XCTUnwrap(turns.last?.message.id)])
        XCTAssertTrue(first.contains("project_multiplayer status"))
        XCTAssertFalse(first.contains("private-test-value"))
        let message = DispatchMessage("Again", origin: .user)
        let unchanged = await host.prompt(for: message, agent: fresh)
        XCTAssertEqual(unchanged.text, "User request:\nAgain")
        await host.disconnectMultiplayer()
        let cleared = await host.prompt(for: message, agent: fresh)
        XCTAssertEqual(cleared.text, "Multiplayer disconnected.\n\nUser request:\nAgain")
    }

    func testJoinReviewIsExplicitCompleteAndDurable() async throws {
        let network = TestNetwork()
        let repo = try ProjectFixture()
        let local = try copy(of: repo)
        let (host, _) = try await project(repo)
        var offered = ProjectSettings()
        offered.maxWorkers = 20
        offered.maxCoordinators = 11
        offered.maxSubagents = 10
        offered.modelOverrides = ["host-only": true]
        offered.permissions.mode = .never
        offered.memory = "host notes"
        offered.instructions = "Host instructions"
        let long = String(repeating: "Readable original text\n", count: 2200)
        offered.prompts.add(.init(id: "intro", name: "Full instructions", text: long), to: [.worker])
        offered.prompts.remove("supervision")
        try await host.configure(offered)
        try await host.startHosting(network.listener, name: "Host")
        let localProvider = TestProvider()
        do {
            let client = try ProjectEngine(location: local.location, provider: { localProvider })
            await client.connect()
            var current = ProjectSettings()
            current.maxWorkers = 2
            current.maxCoordinators = 3
            current.maxSubagents = 1
            current.modelOverrides = ["client-only": false]
            current.defaultWorker = .init(model: "test", effort: "low")
            current.sharedFiles = ["fixture.txt"]
            try await client.configure(current)
            try await network.connect(client)
            let proposed = await client.snapshot()
            let review = try XCTUnwrap(proposed.multiplayer.settingsReview)
            XCTAssertEqual(review.changes.first { $0.id == "prompt-text-intro" }?.newValue, long)
            let removed = try XCTUnwrap(review.changes.first { $0.id == "prompt-text-supervision" })
            XCTAssertNotNil(removed.oldValue)
            XCTAssertNil(removed.newValue)
            XCTAssertEqual(proposed.state.settings, current)
            let waiting = await host.snapshot()
            XCTAssertTrue(waiting.multiplayer.peers.isEmpty)
            try await client.resolveMultiplayerSettings(.cancel)
            let cancelled = await client.snapshot()
            XCTAssertEqual(cancelled.multiplayer.mode, .solo)
            XCTAssertEqual(cancelled.state.settings, current)
            try await eventually { await host.multiplayer.channels.isEmpty }
            try await network.connect(client)
            try await client.resolveMultiplayerSettings(.apply)
            let joined = await client.snapshot()
            XCTAssertEqual(joined.multiplayer.mode, .joined)
            XCTAssertTrue(joined.multiplayer.isRemote)
            XCTAssertEqual(joined.state.settings.prompts, offered.prompts)
            XCTAssertEqual(joined.state.settings.instructions, offered.instructions)
            XCTAssertEqual(joined.state.settings.memory, offered.memory)
            XCTAssertEqual(joined.state.settings.maxWorkers, current.maxWorkers)
            XCTAssertEqual(joined.state.settings.maxCoordinators, current.maxCoordinators)
            XCTAssertEqual(joined.state.settings.maxSubagents, current.maxSubagents)
            XCTAssertEqual(joined.state.settings.modelOverrides, current.modelOverrides)
            XCTAssertEqual(joined.state.settings.defaultWorker, current.defaultWorker)
            XCTAssertEqual(joined.state.settings.permissions, current.permissions)
            XCTAssertEqual(joined.state.settings.sharedFiles, current.sharedFiles)
            await client.shutdown()
        }
        try await eventually { await host.multiplayer.channels.isEmpty }
        offered.memory = "Changed after review"
        try await host.configure(offered)
        let (reopened, _) = try await project(local)
        let restored = await reopened.snapshot()
        XCTAssertTrue(restored.multiplayer.isRemote)
        XCTAssertEqual(restored.multiplayer.mode, .disconnected)
        XCTAssertEqual(restored.state.settings.maxSubagents, 1)
        XCTAssertEqual(restored.state.settings.modelOverrides, ["client-only": false])
        try await network.connect(reopened)
        let rejoined = await reopened.snapshot()
        XCTAssertEqual(rejoined.multiplayer.mode, .joined)
        XCTAssertNil(rejoined.multiplayer.settingsReview)
        XCTAssertEqual(rejoined.state.settings.memory, "host notes")
        await reopened.leaveMultiplayer()
        let detached = await reopened.snapshot()
        XCTAssertFalse(detached.multiplayer.isRemote)
        XCTAssertEqual(detached.multiplayer.mode, .solo)
    }

    func testRemoteDispatchUsesLocalCatalogAndKeepsSideChatCapacityPrivate() async throws {
        let repo = try ProjectFixture()
        let network = TestNetwork()
        let (host, _) = try await project(repo)
        let (client, provider) = try await project(try copy(of: repo))
        let disabled = ModelOption(id: "off", name: "Disabled", efforts: ["high"], isDefault: true)
        let enabled = ModelOption(id: "on", name: "Enabled", efforts: ["low"], defaultEffort: "low")
        await provider.setModels([disabled, enabled])
        let limits = CodexEventDecoder.windows(["primary": ["usedPercent": 19]], bucket: "private-limits")
        await provider.setUsage(.init(accountID: "private-account", windows: limits),
                                days: [.init(id: .now, count: 7352982)])
        try await client.refreshAccount()
        await client.refreshDailyUsage()
        var settings = ProjectSettings()
        settings.maxWorkers = 1
        settings.maxSubagents = 1
        settings.modelOverrides = [disabled.id: false]
        try await client.configure(settings)

        let chat = try await client.openSideChat(title: "Local only")
        try await client.sendSideChat(chat, text: "Private question")
        do {
            _ = try await client.prepareJoin(name: "Client")
            XCTFail("Joined during an active side chat reply")
        } catch is ConductorError {}
        await client.cancelSideChat(chat)
        try await eventually { await client.snapshot().activeCount == 0 }
        try await host.startHosting(network.listener, name: "Host")
        try await network.connect(client)
        try await client.resolveMultiplayerSettings(.keepLocal)
        try await eventually { await host.snapshot().multiplayer.peers.first?.connected == true }
        let machine = await client.snapshot().multiplayer.machineID
        do {
            _ = try await host.delegate(.init(name: "Forced", prompt: "Run", model: .init(model: disabled.id)),
                                        machineID: machine)
            XCTFail("The host must not select a client model")
        } catch is ConductorError {}
        let remote = try await host.delegate(.init(name: "Worker", prompt: "Review"), machineID: machine)
        try await eventually { await client.snapshot().state.agents[remote.id]?.run?.turnID != nil }
        let started = await provider.startedModels
        XCTAssertEqual(started, [.init(model: enabled.id, effort: "low")])
        do {
            _ = try await client.delegate(.init(name: "Disabled", prompt: "Review", role: .subagent,
                                                parentID: remote.id, model: .init(model: disabled.id)))
            XCTFail("Disabled model accepted for a remote worker’s helper")
        } catch is ConductorError {}

        let worker = await client.snapshot().state.agents[remote.id]
        let approval = try XCTUnwrap(Approval(id: 12, method: Approval.Kind.command.rawValue, params: [
            "threadId": .string(try XCTUnwrap(worker?.threadID)), "turnId": .string(try XCTUnwrap(worker?.run?.turnID)),
            "command": "git status"
        ]))
        await client.handle(.approval(approval), from: provider)
        let pending = await client.snapshot().approvals
        _ = try await client.askAboutCommand(XCTUnwrap(pending.first))
        let helper = try await client.delegate(.init(name: "Helper", prompt: "Check", role: .subagent, parentID: remote.id))
        let active = await client.snapshot()
        XCTAssertEqual(active.multiplayer.mode, .joined)
        XCTAssertEqual(active.models, [enabled])
        XCTAssertEqual(active.allModels, [disabled, enabled])
        XCTAssertEqual(active.sideChats.map(\.isRunning), [false, true])
        XCTAssertEqual(active.state.liveWorkers, 1)
        XCTAssertEqual(active.liveSubagents, 1)
        XCTAssertEqual(active.activeCount, 2)
        XCTAssertNil(active.state.agents[helper.id]?.run)
        XCTAssertEqual(active.account?.windows.first?.id.bucket, "private-limits")
        let result = try await perform("project_settings", [:], on: client, as: remote.id)
        let local = try JSONDecoder().decode(JSONValue.self, from: Data(result.utf8))
        XCTAssertEqual(local["models"].array?.map { $0["id"] }, ["on"])
        for field in ["liveWorkers", "maxWorkers", "liveSubagents", "maxSubagents"] {
            XCTAssertEqual(local[field], 1)
        }
        do {
            _ = try await perform("project_multiplayer", ["action": "status"], on: client, as: remote.id)
            XCTFail("A remote worker accessed host-only tooling")
        } catch is ConductorError {}
        let presence = await client.localPresence
        let prompts = await provider.receivedPrompts
        let prompt = try XCTUnwrap(prompts.values.first)
        XCTAssertTrue(prompt.contains("remote worker on " + machine))
        XCTAssertFalse(prompt.contains("project_multiplayer"))
        let encoder = JSONEncoder()
        let shared = [try encoder.encode(presence), try encoder.encode(SharedProjectSettings(active.state.settings)),
                      try encoder.encode(active.state)].map { String(decoding: $0, as: UTF8.self) }
        for text in shared + [result, prompt] {
            XCTAssertFalse(text.contains("private-account") || text.contains("private-limits") || text.contains("7352982"))
        }
        try await eventually { await host.snapshot().multiplayer.agent(helper.id) != nil }
        let directory = await host.snapshot()
        XCTAssertEqual(directory.multiplayer.peers.first?.capacity, 1)
        XCTAssertEqual(directory.multiplayer.peers.first?.active, 1)
        XCTAssertTrue(directory.sideChats.isEmpty)
        XCTAssertTrue(directory.approvals.isEmpty)
        await client.shutdown()
        let ended = await client.snapshot()
        XCTAssertTrue(ended.sideChats.isEmpty)
        XCTAssertTrue(ended.approvals.isEmpty)
        XCTAssertEqual(ended.liveSubagents, 0)
        let decisions = await provider.decisions
        XCTAssertEqual(decisions[12], approval.denial)
    }

    func testRemoteToolsTicketApprovalsBoardAndCommittedResult() async throws {
        let repo = try ProjectFixture()
        let fork = try copy(of: repo)
        let network = TestNetwork()
        let (host, lead) = try await project(repo)
        let (client, local) = try await project(fork)
        try await host.startHosting(network.listener, name: "Primary")
        for index in 0..<29 { try await host.post("Earlier update " + String(index)) }
        try await network.connect(client)
        try await client.resolveMultiplayerSettings(.keepLocal)
        try await eventually { await host.snapshot().multiplayer.peers.first?.connected == true }
        let joined = await client.snapshot()
        let machine = joined.multiplayer.machineID
        XCTAssertEqual(machine, MultiplayerRuntime.machineID("client-key"))
        let history = try await client.posts()
        XCTAssertEqual(history.count, 29)
        do { try await client.submit("Start a second conductor"); XCTFail("Remote conductor accepted work") } catch {}
        do { _ = try await client.delegate(.init(name: "Lead", prompt: "Work", role: .coordinator)); XCTFail() } catch {}
        do { _ = try await host.delegate(.init(name: "Lead", prompt: "Work", role: .coordinator), machineID: machine); XCTFail() } catch {}
        try await host.submit("Delegate this")
        try await eventually { await host.snapshot().state.conductor.run?.turnID != nil }
        let status = try await perform("project_multiplayer", ["action": "status"], on: host, as: "main")
        XCTAssertTrue(status.contains(machine))
        XCTAssertFalse(status.contains("private-test-value"))
        let dispatched = try await perform("project_dispatch", ["role": "worker", "machine": .string(machine),
            "name": "Fix issue", "prompt": "Implement the fix"], on: host, as: "main")
        let record = try JSONDecoder().decode(JSONValue.self, from: Data(dispatched.utf8))
        let id = try XCTUnwrap(record["id"].string)
        try await eventually { await client.snapshot().state.agents[id]?.run?.turnID != nil }
        let job = await client.snapshot()
        let worker = try XCTUnwrap(job.state.agents[id])
        let workspace = try XCTUnwrap(job.state.workspace(for: worker))
        let ticket = try XCTUnwrap(job.tickets.first)
        XCTAssertEqual(ticket.assignee, id)
        XCTAssertEqual(ticket.status, .inProgress)
        XCTAssertEqual(workspace.git.base, job.multiplayer.base)
        let before = try await host.posts()
        for name in ["project_message_user", "project_message_conductor"] {
            XCTAssertFalse(ProjectTools.definitions(for: worker).contains { $0.name == name })
            do {
                _ = try await perform(name, ["text": "No public fallback"], on: client, as: id)
                XCTFail("Joined client used a host-local message route")
            } catch is ConductorError {}
        }
        let after = try await host.posts()
        let dormant = await client.snapshot().state.conductor
        let dormantRows = try await client.history("main")
        XCTAssertEqual(before, after)
        XCTAssertTrue(dormant.queue.isEmpty)
        XCTAssertTrue(dormantRows.isEmpty)
        XCTAssertEqual(try TicketStore(root: fork.location.root).load(), [])
        let primary = await host.snapshot()
        XCTAssertNil(primary.state.agents[id])
        XCTAssertEqual(primary.state.workspaces.count, 0)
        do { _ = try await host.delegate(.init(name: "Duplicate", prompt: "Again", ticketID: ticket.id), machineID: machine); XCTFail() } catch {}
        let approval = try XCTUnwrap(Approval(id: 31, method: "item/commandExecution/requestApproval",
            params: ["threadId": .string(try XCTUnwrap(worker.threadID)), "turnId": .string(try XCTUnwrap(worker.run?.turnID)),
                     "command": "git status"]))
        await local.emit(.approval(approval))
        try await eventually { await client.snapshot().approvals.first?.agentID == id }
        let hostApprovals = await host.snapshot().approvals
        XCTAssertTrue(hostApprovals.isEmpty)
        try await client.respond(31, result: approval.denial)
        _ = try await perform("project_board", ["action": "dm", "target": "/main", "text": "Review me"], on: client, as: id)
        try await eventually { await lead.steers.count == 1 }
        let routed = await lead.steers.first?.message
        XCTAssertEqual(routed?.author?.id, id)
        XCTAssertEqual(routed?.author?.machineID, machine)
        _ = try await host.post("Change plans", recipient: id)
        try await eventually { await local.steers.count == 1 }
        let board = try await client.posts()
        let authoritative = try await host.posts()
        XCTAssertEqual(board.map(\.id), authoritative.map(\.id))
        XCTAssertEqual(board.suffix(2).map(\.text), ["Review me", "Change plans"])
        _ = try await perform("project_tasks", ["action": "save", "edits": [
            ["id": .string(ticket.id), "details": "Client update"]]], on: client, as: id)
        XCTAssertEqual(try TicketStore(root: repo.location.root).load().first?.details, "Client update")
        try "Worker result".write(to: workspace.git.path.appendingPathComponent("result.txt"), atomically: true, encoding: .utf8)
        try fork.git("-C", workspace.git.path.path, "add", "result.txt")
        try fork.git("-C", workspace.git.path.path, "commit", "-qm", "Worker change")
        try await local.complete(id, "Fix complete")
        try await eventually(.seconds(15)) { await lead.steers.count == 2 }
        let result = await lead.steers.last?.message
        XCTAssertEqual(result?.origin, .result)
        XCTAssertTrue(result?.text.contains("Fix complete") == true)
        let ended = await host.snapshot()
        XCTAssertEqual(ended.tickets.first?.status, .review)
        let ref = try XCTUnwrap(ended.multiplayer.agent(id)?.ref)
        XCTAssertTrue(try repo.git("show", ref + ":result.txt").hasSuffix("Worker result"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo.location.root.appendingPathComponent("result.txt").path))
        try await host.syncMultiplayer()
        try await host.syncMultiplayer(machineID: machine)
        let localTurns = await local.turns
        XCTAssertEqual(localTurns.map(\.agent), [id])
        let reports = try await host.history("main").filter { $0.kind == .result }
        XCTAssertEqual(reports.count, 1)
        XCTAssertFalse(reports[0].isForUser)
    }

    func testTwoClientsAuthenticateDMsAndRejoinWithoutReplay() async throws {
        let repo = try ProjectFixture()
        let network = TestNetwork()
        let (host, lead) = try await project(repo)
        let (alice, clientA) = try await project(try copy(of: repo))
        let (bob, clientB) = try await project(try copy(of: repo))
        try await host.startHosting(network.listener, name: "Host")
        try await alice.post("Solo history")
        try await network.connect(alice, name: "Twin", key: "A")
        try await alice.resolveMultiplayerSettings(.keepLocal)
        try await network.connect(bob, name: "Twin", key: "B")
        try await bob.resolveMultiplayerSettings(.keepLocal)
        try await eventually { await host.snapshot().multiplayer.peers.count == 2 }
        let first = try await host.delegate(.init(name: "First", prompt: "First job"), machineID: MultiplayerRuntime.machineID("A"))
        let second = try await host.delegate(.init(name: "Second", prompt: "Second job"), machineID: MultiplayerRuntime.machineID("B"))
        try await eventually { await bob.snapshot().state.agents[second.id]?.run?.turnID != nil }
        try await eventually { await alice.snapshot().multiplayer.agent(second.id) != nil }
        let environment = await alice.mailbox.environment(location: alice.location, agentID: first.id)
        XCTAssertTrue(try ShellBoard.run(["agents"], environment: environment).contains(second.path))
        XCTAssertTrue(try ShellBoard.run(["tasks"], environment: environment).contains("Second"))
        _ = try ShellBoard.run(["dm", second.path, "Hello from Twin"], environment: environment)
        try await eventually { await clientB.steers.count == 1 }
        let delivered = await clientB.steers.first?.message.author
        XCTAssertEqual(delivered?.id, first.id)
        XCTAssertEqual(delivered?.machineID, first.machineID)
        XCTAssertNotEqual(first.machineID, second.machineID)
        // Machine A cannot claim machine B's agent, including via raw packets.
        try await alice.send(.submit(id: UUID(), author: second.id, recipient: "/main", text: "Forged", tags: []), to: "host")
        try await eventually { await alice.snapshot().multiplayer.error != nil }
        let shellBoard = try ShellBoard.run(["board"], environment: environment)
        XCTAssertTrue(shellBoard.contains("Hello from Twin"))
        XCTAssertFalse(shellBoard.contains("Solo history"))
        let hostPosts = try await host.posts()
        XCTAssertEqual(hostPosts.map(\.text), ["Hello from Twin"])
        let conductorTurns = await lead.turns
        XCTAssertTrue(conductorTurns.isEmpty)
        await bob.disconnectMultiplayer()
        try await eventually { await bob.snapshot().state.agents[second.id]?.run == nil }
        try await eventually { await host.snapshot().multiplayer.peers.contains { $0.id == second.machineID && !$0.connected } }
        let paused = await bob.snapshot()
        XCTAssertTrue(paused.multiplayer.isRemote)
        XCTAssertEqual(paused.multiplayer.mode, .disconnected)
        XCTAssertEqual(paused.state.agents[second.id]?.paused, true)
        do { _ = try await host.post("Offline", recipient: second.id); XCTFail() } catch {}
        try await host.post("While disconnected")
        try await network.connect(bob, name: "Twin", key: "B")
        let restored = try await bob.posts()
        XCTAssertEqual(restored.map(\.text), ["Hello from Twin", "While disconnected"])
        let held = await clientB.turns
        XCTAssertEqual(held.count, 1)
        try await bob.control(second.id, .resume)
        try await eventually { await clientB.turns.count == 2 }
        let resumed = await clientB.turns
        XCTAssertEqual(resumed.map(\.agent), [second.id, second.id])
        let steers = await clientB.steers
        XCTAssertEqual(steers.count, 1)
        let firstTurns = await clientA.turns
        XCTAssertEqual(firstTurns.map(\.agent), [first.id])
        await bob.leaveMultiplayer()
        try await eventually { await bob.snapshot().state.activeCount == 0 }
        do { try await bob.control(second.id, .resume); XCTFail("Remote work became local") } catch {}
        try await bob.submit("Back to solo")
        try await eventually { await clientB.turns.last?.agent == "main" }
    }

    func testReportRoutingHostUsesReservedRemoteThreadAndLocalCoordinator() async throws {
        let repo = try ProjectFixture()
        let network = TestNetwork()
        let (host, provider) = try await project(repo)
        let (client, remote) = try await project(try copy(of: repo))
        try await host.startHosting(network.listener, name: "Host")
        try await network.connect(client)
        try await client.resolveMultiplayerSettings(.keepLocal)
        try await eventually { await host.snapshot().multiplayer.peers.first?.connected == true }
        try await host.submit("Route remote work")
        let lead = try await host.delegate(.init(name: "Lead", prompt: "", role: .coordinator))
        let worker = try await host.delegate(.init(name: "Remote", prompt: "Check"),
                                             machineID: MultiplayerRuntime.machineID("client-key"))
        try await eventually { await client.snapshot().state.agents[worker.id]?.run?.turnID != nil }
        let checkout = await client.snapshot().state.agents[worker.id]?.workspaceID
        let request: JSONValue = ["reportRouting": ["action": "set", "thread": .string(worker.path),
                                                    "coordinator": .string(lead.id)]]
        do {
            _ = try await perform("project_settings", request, on: client, as: worker.id)
            XCTFail("Client selected its own destination")
        } catch is ConductorError {}
        do {
            _ = try await perform("project_settings", ["reportRouting": ["action": "set",
                "workspace": .string(try XCTUnwrap(checkout)), "coordinator": .string(lead.id)]], on: host, as: "main")
            XCTFail("Host accepted an untrusted workspace ID")
        } catch is ConductorError {}
        _ = try await perform("project_settings", request, on: host, as: "main")
        try await remote.complete(worker.id, "Remote check complete")
        try await eventually(.seconds(15)) { await host.snapshot().state.agents[lead.id]?.run?.turnID != nil }
        let state = await host.snapshot().state
        let report = try XCTUnwrap(state.agents[lead.id]?.run?.message)
        XCTAssertEqual(report.author?.id, worker.id)
        XCTAssertEqual(report.author?.machineID, worker.machineID)
        XCTAssertTrue(report.text.contains("Remote check complete"))
        XCTAssertFalse(report.isForUser)
        XCTAssertNil(state.remoteJobs?[worker.id])
        XCTAssertTrue(state.agents.values.allSatisfy { $0.queue.isEmpty && $0.run?.steering == nil })
        let steers = await provider.steers
        XCTAssertTrue(steers.isEmpty)
        let cleared = try await perform("project_settings", ["reportRouting": ["action": "clear",
            "thread": .string(worker.id)]], on: host, as: "main")
        XCTAssertFalse(cleared.contains(worker.id))
    }

    func testHostCoordinatorWaitsForDependencyGatedRemoteWorker() async throws {
        let repo = try ProjectFixture()
        let network = TestNetwork()
        let (host, provider) = try await project(repo)
        let (client, remote) = try await project(try copy(of: repo))
        try await host.startHosting(network.listener, name: "Host")
        try await network.connect(client)
        try await client.resolveMultiplayerSettings(.keepLocal)
        try await eventually { await host.snapshot().multiplayer.peers.first?.connected == true }
        let lead = try await host.delegate(.init(name: "Local lead", prompt: "Coordinate", role: .coordinator))
        try await eventually { await host.snapshot().state.agents[lead.id]?.run?.turnID != nil }
        let tasks = try await host.saveTickets([Ticket(id: "prereq", title: "Prepare"),
                                                Ticket(id: "follow", title: "Verify", dependencies: ["prereq"])])
        let helper = try await host.delegate(.init(name: "Review", prompt: "", parentID: lead.id, ticketID: "follow"),
                                             machineID: MultiplayerRuntime.machineID("client-key"))
        try await provider.complete(lead.id, "Waiting")
        try await eventually { await host.snapshot().state.agents[lead.id]?.waitingForResults == true }
        let pending = await remote.turns
        XCTAssertTrue(pending.isEmpty)
        var prereq = try XCTUnwrap(tasks.first { $0.id == "prereq" })
        prereq.status = .done
        try await host.saveTickets([prereq])
        try await eventually { await client.snapshot().state.agents[helper.id]?.run?.turnID != nil }
        try await remote.complete(helper.id, "Verified")
        try await eventually { await provider.turns.count == 3 }
        let notice = await provider.turns.first { $0.agent == Agent.mainID }
        XCTAssertEqual(notice?.message.author?.id, helper.id)
        try await provider.complete(Agent.mainID)
        try await eventually { await host.snapshot().state.conductor.run == nil }
        let turns = await provider.turns.filter { $0.agent == lead.id }
        XCTAssertEqual(turns.map(\.agent), [lead.id, lead.id])
        XCTAssertEqual(turns.last?.message.author?.id, helper.id)
        try await provider.complete(lead.id, "Lead summary")
        try await eventually { await provider.turns.last?.message.text == "Lead summary" }
        let clientTurns = await remote.turns
        XCTAssertEqual(clientTurns.map(\.agent), [helper.id])
    }

    func testUnconfirmedRemoteTurnReportsFailureAndReleasesReservationOnce() async throws {
        let repo = try ProjectFixture()
        let network = TestNetwork()
        let (host, main) = try await project(repo)
        let (client, remote) = try await project(try copy(of: repo))
        try await host.startHosting(network.listener, name: "Host")
        try await network.connect(client)
        try await client.resolveMultiplayerSettings(.keepLocal)
        try await eventually { await host.snapshot().multiplayer.peers.first?.connected == true }
        let worker = try await host.delegate(.init(name: "Check", prompt: "Review"),
                                             machineID: MultiplayerRuntime.machineID("client-key"))
        try await eventually { await client.snapshot().state.agents[worker.id]?.run?.turnID != nil }
        let thread = "session-" + worker.id
        await remote.emit(.unconfirmed([thread]))
        await remote.emit(.unconfirmed([thread]))
        try await eventually { await host.snapshot().state.remoteJobs?.isEmpty == true }
        try await eventually { await client.snapshot().state.pendingResults?.isEmpty == true }
        try await eventually { await main.turns.count == 1 }
        let result = await main.turns.first?.message
        XCTAssertEqual(result?.origin, .result)
        XCTAssertTrue(result?.text.contains("delivery could be confirmed") == true)
        let saved = await host.snapshot()
        XCTAssertEqual(saved.tickets.first(where: { $0.assignee == worker.id })?.status, .blocked)
        let paused = await client.snapshot().state.agents[worker.id]
        XCTAssertTrue(paused?.paused == true)
        XCTAssertNil(paused?.multiplayerJob)
        XCTAssertNil(paused?.assignment)
        XCTAssertTrue(paused?.queue.isEmpty == true)
        let steers = await main.steers
        XCTAssertTrue(steers.isEmpty)
    }

    func testCancellingAndStoppingQueuedRemoteTicketsReleasesReservations() async throws {
        let repo = try ProjectFixture()
        let network = TestNetwork()
        let (host, _) = try await project(repo)
        let (client, remote) = try await project(try copy(of: repo))
        try await host.startHosting(network.listener, name: "Host")
        try await network.connect(client)
        try await client.resolveMultiplayerSettings(.keepLocal)
        try await eventually { await host.snapshot().multiplayer.peers.first?.connected == true }
        await client.setProjectPaused(true)
        let machine = MultiplayerRuntime.machineID("client-key")
        let first = try await host.delegate(.init(name: "Queued", prompt: "Never start"), machineID: machine)
        let second = try await host.delegate(.init(name: "Stop", prompt: "Never start either"), machineID: machine)
        let before = await host.snapshot()
        var cancelled = try XCTUnwrap(before.tickets.first { $0.assignee == first.id })
        cancelled.status = .cancelled
        try await host.saveTickets([cancelled])
        try await eventually { await client.snapshot().state.agents[first.id]?.queue.isEmpty == true }
        try await client.control(second.id, .stop)
        try await eventually { await host.snapshot().state.remoteJobs?.isEmpty == true }
        try await eventually { await client.snapshot().state.pendingResults?.isEmpty == true }
        await client.setProjectPaused(false)
        let after = await host.snapshot()
        XCTAssertEqual(after.tickets.first(where: { $0.assignee == second.id })?.status, .blocked)
        XCTAssertEqual(after.tickets.first(where: { $0.assignee == first.id })?.status, .cancelled)
        let turns = await remote.turns
        XCTAssertTrue(turns.isEmpty)
    }
}

private actor ChatWireCapture {
    var frames = [Data]()
    func receive(_ data: Data) -> Bool {
        frames.append(data)
        return true
    }
    func clear() { frames.removeAll() }
}

extension MultiplayerEngineTests {
    private func chatStatus(_ engine: ProjectEngine) async throws -> HumanChatStatus {
        let status = await engine.snapshot().humanChat
        return try XCTUnwrap(status)
    }

    private func denyChat<T>(_ operation: () async throws -> T) async {
        do {
            _ = try await operation()
            XCTFail("Expected chat rejection")
        } catch {}
    }

    func testChatPeerIsolationAndLostAcknowledgement() async throws {
        let repo = try ProjectFixture()
        let network = TestNetwork()
        let (host, _) = try await project(repo)
        let (alice, _) = try await project(try copy(of: repo))
        let (bob, _) = try await project(try copy(of: repo))
        let (carol, _) = try await project(try copy(of: repo))
        try await host.startHosting(network.listener, name: "Host")
        let lost = UUID()
        try await network.connect(alice, name: "Twin", key: "A") { data in
            // Simulate loss after commit, before the sender sees its acknowledgement.
            guard case let .reply(_, value?, _) = try? JSONDecoder().decode(MultiplayerPacket.self, from: data),
                  case let .message(message) = try? JSONDecoder().decode(HumanChatResponse.self, from: Data(value.utf8))
            else { return true }
            return message.id != lost
        }
        try await alice.resolveMultiplayerSettings(.keepLocal)
        try await network.connect(bob, name: "Twin", key: "B")
        try await bob.resolveMultiplayerSettings(.keepLocal)
        let capture = ChatWireCapture()
        try await network.connect(carol, name: "C", key: "C") { await capture.receive($0) }
        try await carol.resolveMultiplayerSettings(.keepLocal)
        try await eventually { await host.snapshot().multiplayer.peers.count == 3 }
        let a = try await chatStatus(alice)
        let b = try await chatStatus(bob)
        let c = try await chatStatus(carol)
        let h = try await chatStatus(host)
        let directory = try await alice.humanChatDirectory(scope: a.scope)
        let dm = try XCTUnwrap(directory.channels.first { $0.participantIDs.contains(b.machineID) })
        let oldLink = await host.multiplayer.channels[a.machineID]?.id
        let stale = try XCTUnwrap(oldLink)
        let before = try await carol.humanChatDirectory(scope: c.scope)
        await capture.clear()
        let text = "participant-only sentinel"
        await denyChat { try await alice.sendHumanChatMessage(scope: a.scope, channelID: dm.id, text: text, id: lost) }
        try await eventually { await alice.snapshot().multiplayer.mode == .disconnected }
        try await eventually { await host.snapshot().multiplayer.peers.contains { $0.id == a.machineID && !$0.connected } }
        try await eventually { try await self.chatStatus(bob).revision > b.revision }
        let received = try await bob.humanChatMessages(scope: b.scope, channelID: dm.id)
        XCTAssertEqual(received.map(\.id), [lost])
        XCTAssertEqual(received.first?.senderID, a.machineID)
        XCTAssertEqual(received.first?.text, text)
        await denyChat { try await carol.humanChatMessages(scope: c.scope, channelID: dm.id) }
        await denyChat { try await carol.sendHumanChatMessage(scope: c.scope, channelID: dm.id, text: "guess") }
        let after = try await carol.humanChatDirectory(scope: c.scope)
        XCTAssertEqual(before.channels, after.channels)
        let third = try await chatStatus(carol)
        XCTAssertEqual(third.revision, c.revision)
        let hostStatus = try await chatStatus(host)
        XCTAssertEqual(hostStatus.revision, h.revision)
        let frames = await capture.frames
        for bytes in frames {
            let frame = String(decoding: bytes, as: UTF8.self)
            XCTAssertFalse(frame.contains(text) || frame.contains(dm.id) || frame.contains(lost.uuidString))
            XCTAssertFalse(frame.contains("humanChatChanged"))
        }
        for index in 2...56 {
            _ = try await bob.sendHumanChatMessage(scope: b.scope, channelID: dm.id, text: "offline \(index)")
        }
        try await network.connect(alice, name: "Twin", key: "A")
        let rejoined = try await chatStatus(alice)
        XCTAssertNotEqual(a.scope, rejoined.scope)
        await denyChat { try await alice.humanChatDirectory(scope: a.scope) }
        await denyChat { try await host.hostHumanChat(.directory, from: a.machineID, link: stale) }
        let retry = try await alice.sendHumanChatMessage(scope: rejoined.scope, channelID: dm.id, text: text, id: lost)
        XCTAssertEqual(retry, received.first)
        let newest = try await alice.humanChatMessages(scope: rejoined.scope, channelID: dm.id, limit: 500)
        XCTAssertEqual(newest.count, 50)
        let cursor = try XCTUnwrap(newest.first?.sequence)
        let older = try await alice.humanChatMessages(scope: rejoined.scope, channelID: dm.id, before: cursor)
        XCTAssertEqual((older + newest).map(\.sequence), Array(Int64(1)...56))
        let channel = try await alice.createHumanChatChannel(scope: rejoined.scope, name: "team")
        await denyChat {
            try await bob.setHumanChatSharing(scope: b.scope, channelID: channel.id, enabled: true, confirmed: true)
        }
        _ = try await host.setHumanChatSharing(scope: h.scope, channelID: channel.id, enabled: true, confirmed: true)
        _ = try await bob.sendHumanChatMessage(scope: b.scope, channelID: channel.id, text: "published")
        try await eventually { try await carol.posts().map(\.text) == ["published"] }
        let publicDirectory = try await carol.humanChatDirectory(scope: c.scope)
        XCTAssertTrue(publicDirectory.channels.contains { $0.id == channel.id && $0.allowsAgents && $0.lastSequence == 1 })
        let foreign = MultiplayerRequest.humanChat(project: UUID().uuidString, request: .send(
            channelID: "general", text: "wrong project", id: UUID()))
        await denyChat { try await alice.request(foreign, from: "host") }
        let general = try await host.humanChatMessages(scope: h.scope, channelID: "general")
        XCTAssertTrue(general.isEmpty)

        // Same client and host identities, different project. Neither a cached
        // directory nor a stale scope may bring the old conversations along.
        await alice.leaveMultiplayer()
        let second = TestNetwork()
        let (otherHost, _) = try await project(try copy(of: repo))
        try await otherHost.startHosting(second.listener, name: "Host")
        try await second.connect(alice, name: "Twin", key: "A")
        try await alice.resolveMultiplayerSettings(.keepLocal)
        let switched = try await chatStatus(alice)
        XCTAssertEqual(switched.machineID, rejoined.machineID)
        XCTAssertNotEqual(switched.scope, rejoined.scope)
        await denyChat { try await alice.humanChatDirectory(scope: rejoined.scope) }
        await denyChat { try await alice.humanChatMessages(scope: switched.scope, channelID: dm.id) }
        let fresh = try await alice.humanChatDirectory(scope: switched.scope)
        XCTAssertEqual(fresh.channels.filter { !$0.isDirect }.map(\.id), ["general"])
        XCTAssertTrue(fresh.channels.allSatisfy { $0.lastSequence == 0 })
    }

    func testChatEscapedPageFitsTransportFrame() throws {
        let text = String(repeating: "\u{1}", count: 16_384)
        let rows = (1...50).map {
            HumanChatMessage(id: UUID(), channelID: "general", senderID: "host", senderName: "Host",
                             text: text, date: Date(), sequence: Int64($0))
        }
        let value = try HumanChatResponse.messages(rows).wireValue()
        let packet = try JSONEncoder().encode(MultiplayerPacket.reply(UUID(), value: value, error: nil))
        XCTAssertLessThanOrEqual(packet.count, MultiplayerTransport.maxFrame)
        guard case let .messages(page) = try JSONDecoder().decode(HumanChatResponse.self, from: Data(value.utf8))
        else { return XCTFail() }
        XCTAssertFalse(page.isEmpty)
        XCTAssertLessThan(page.count, rows.count)
        XCTAssertEqual(page, Array(rows.suffix(page.count)))
    }
}

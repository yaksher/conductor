import Foundation
import XCTest
@testable import ConductorCore

final class PrivateSessionTests: XCTestCase {
    func testOnlyDurableAgentIDsSurviveJournalCheckpoints() throws {
        let fixture = try ProjectFixture()
        let journal = try ProjectJournal(storage: fixture.location.storage)
        var state = ProjectState()
        for role in AgentRole.allCases {
            let id = role == .conductor ? Agent.mainID : role.rawValue
            var agent = Agent(id: id, name: id, path: "/main/" + id, role: role)
            agent.threadID = "session-" + id
            agent.toolsetVersion = Agent.currentToolset
            state.agents[id] = agent
        }
        try journal.save(state)
        let recovered = try journal.load()
        for agent in state.agents.values {
            let saved = try XCTUnwrap(recovered.agents[agent.id])
            XCTAssertNotNil(agent.threadID)
            switch agent.role {
            case .conductor, .subagent:
                XCTAssertNil(saved.threadID)
                XCTAssertNil(saved.toolsetVersion)
            case .coordinator, .worker:
                XCTAssertEqual(saved.threadID, agent.threadID)
                XCTAssertEqual(saved.toolsetVersion, agent.toolsetVersion)
            }
        }
        withExtendedLifetime(fixture) {}
    }

    func testRestoreUsesOnlyUserAudienceAndNeverDuplicatesUndeliveredReports() async throws {
        let fixture = try ProjectFixture()
        defer { withExtendedLifetime(fixture) {} }
        let engine = try ProjectEngine(location: fixture.location, provider: { TestProvider() })
        var main = Agent.main
        var hidden = TranscriptItem(agentID: main.id, kind: .assistant, text: "internal-coordination")
        hidden.audience = .coordination
        await engine.record(hidden)
        for (author, text) in [("worker", "prior-report"), ("main", "own-report"), ("worker", "new-report")] {
            var report = TranscriptItem(agentID: main.id, kind: .report, text: text)
            report.linkedAgent = author
            report.audience = .user
            await engine.record(report)
        }
        let rows = try await engine.history(main.id)
        main.deliveredReport = try XCTUnwrap(rows.first { $0.text == "prior-report" }).sequence
        let restored = try await engine.restoredContext(for: main)
        XCTAssertTrue(restored.contains("prior-report"))
        XCTAssertTrue(restored.contains("own-report"))
        XCTAssertFalse(restored.contains("new-report"))
        XCTAssertFalse(restored.contains("internal-coordination"))
        let prior = try XCTUnwrap(rows.first { $0.text == "prior-report" })
        var followup = DispatchMessage("Explain", origin: .user)
        followup.reply = ReplyReference(prior, in: main)
        main.run = Run(message: followup)
        let resumingReply = try await engine.restoredContext(for: main)
        XCTAssertFalse(resumingReply.contains("prior-report"))
        XCTAssertTrue(resumingReply.contains("own-report"))
        main.contextStartSequence = rows.last?.sequence
        let reset = try await engine.restoredContext(for: main)
        XCTAssertTrue(reset.isEmpty)
        await engine.shutdown()
    }

    func testProviderRequiresEphemeralConfirmationAndKeepsWorkerDurable() async throws {
        // This app-server double uses the real transport without an account.
        let script = #"""
        import json, sys
        calls = []
        starts = 0
        for line in sys.stdin:
            req = json.loads(line)
            method, p = req["method"], req.get("params", {})
            if method == "initialized": continue
            result = {}
            if method == "initialize": result = {"userAgent": "test/1"}
            elif method == "account/read": result = {"account": {"type": "chatgpt"}}
            elif method == "trace": result = calls
            else:
                calls.append([method, p])
                if method in ("thread/start", "thread/resume"):
                    starts += 1
                    thread = {"id": p.get("threadId", "t" + str(starts))}
                    if starts > 1: thread["ephemeral"] = starts > 2 and p.get("ephemeral", False)
                    result = {"modelProvider": "openai", "thread": thread, "cwd": p["cwd"]}
            print(json.dumps({"id": req["id"], "result": result}), flush=True)
        """#
        let transport = CodexTransport(executable: URL(fileURLWithPath: "/usr/bin/python3"),
                                       arguments: ["-I", "-u", "-c", script])
        let provider = CodexProvider(transport: transport)
        try await provider.connect()
        addTeardownBlock { await provider.stop() }
        var config = ThreadConfiguration(agent: .main, directory: .temporaryDirectory, instructions: "Test",
                                         permissions: .init(), tools: ProjectTools.definitions(.conductor), environment: [:])
        config.agent.threadID = "legacy"
        for _ in 0..<2 {
            do {
                _ = try await provider.open(config)
                XCTFail("A missing or false ephemeral flag must fail closed.")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("ephemeral"))
            }
        }
        let session = try await provider.open(config)
        config.agent.threadID = session.id
        let cached = try await provider.open(config)
        XCTAssertEqual(cached, session)
        await provider.release(thread: session.id)
        let replacement = try await provider.open(config)
        XCTAssertNotEqual(replacement.id, session.id)

        config.agent = Agent(id: "w", name: "Worker", path: "/main/w", role: .worker)
        config.tools = ProjectTools.definitions(.worker)
        let worker = try await provider.open(config)
        await provider.release(thread: worker.id)
        config.agent.threadID = worker.id
        let resumed = try await provider.open(config)
        XCTAssertEqual(resumed, worker)
        let trace = try await transport.call("trace", params: [:])
        let calls = try XCTUnwrap(trace.array?.compactMap(\.array))
        XCTAssertEqual(calls.map { $0[0] }, ["thread/start", "thread/unsubscribe", "thread/start", "thread/unsubscribe",
                                            "thread/start", "thread/unsubscribe", "thread/start",
                                            "thread/start", "thread/name/set", "thread/unsubscribe", "thread/resume"])
        for call in calls.prefix(7) where call[0] == "thread/start" {
            XCTAssertEqual(call[1]["ephemeral"], true)
            XCTAssertEqual(call[1]["threadId"], .null)
            XCTAssertEqual(call[1]["sandbox"], "read-only")
            XCTAssertEqual(call[1]["approvalPolicy"], "on-request")
            XCTAssertTrue(call[1]["dynamicTools"].array?.contains { $0["name"] == "project_dispatch" } == true)
        }
        XCTAssertEqual(calls[7][1]["ephemeral"], false)
        XCTAssertEqual(calls[8][1]["name"], "Worker")
        XCTAssertEqual(calls.last?[1]["threadId"].string, worker.id)
    }

    func testRestartRestoresOnlyConfirmedMainChatAndOnlyOnceAfterRetry() async throws {
        let fixture = try ProjectFixture()
        defer { withExtendedLifetime(fixture) {} }
        let first = TestProvider()
        var engine: ProjectEngine? = try ProjectEngine(location: fixture.location, provider: { first })
        await engine?.connect()
        try await engine?.submit("original-question")
        try await eventually { await engine?.snapshot().state.conductor.run?.turnID != nil }
        try await engine?.submit("accepted-steer")
        try await eventually { await first.steers.count == 1 }
        try await first.complete("main", "original-answer")
        try await eventually { await engine?.snapshot().state.conductor.run == nil }
        await engine?.record(.init(agentID: "main", kind: .command, text: "shell-command", detail: "private-output"))
        await engine?.record(.init(agentID: "other", kind: .assistant, text: "other-agent-answer"))
        await engine?.setProjectPaused(true)
        try await engine?.submit("removed-input")
        let pending = await engine?.snapshot().state.conductor.queue.first
        try await engine?.removeQueued(XCTUnwrap(pending).id, from: "main")
        try await engine?.submit("current-input")
        try await engine?.submit("future-input")
        let saved = try ProjectJournal(storage: fixture.location.storage, readOnly: true).load()
        XCTAssertNil(saved.conductor.threadID)
        XCTAssertNil(saved.conductor.toolsetVersion)
        await engine?.shutdown()
        let released = { [weak engine] in engine == nil }
        engine = nil
        try await eventually { released() }

        let next = TestProvider()
        await next.set(startFailure: true)
        let reopened = try ProjectEngine(location: fixture.location, provider: { next })
        await reopened.connect()
        await reopened.setProjectPaused(false)
        try await eventually { await reopened.snapshot().state.conductor.failure != nil }
        await next.set()
        try await reopened.control("main", .resume)
        try await eventually { await next.turns.count == 1 }
        let initial = await next.turns.last!.message
        let firstPrompt = await next.receivedPrompts[initial.id] ?? ""
        for text in ["original-question", "original-answer", "accepted-steer", "current-input"] {
            XCTAssertEqual(firstPrompt.components(separatedBy: text).count, 2, text)
        }
        for text in ["shell-command", "private-output", "other-agent-answer", "removed-input", "future-input"] {
            XCTAssertFalse(firstPrompt.contains(text), text)
        }
        try await next.complete("main", "next-answer")
        try await eventually { await next.turns.count == 2 }
        let second = await next.turns.last!.message
        let secondPrompt = await next.receivedPrompts[second.id] ?? ""
        XCTAssertFalse(secondPrompt.contains("original-answer"))
        XCTAssertTrue(secondPrompt.contains("future-input"))
        let history = try await reopened.history("main")
        XCTAssertTrue(history.contains { $0.text == "removed-input" })
        await reopened.shutdown()
    }

    func testDisconnectCloseAndExplicitReset() async throws {
        let fixture = try ProjectFixture()
        defer { withExtendedLifetime(fixture) {} }
        let engine = try ProjectEngine(location: fixture.location, provider: { TestProvider() })
        await engine.connect()
        let client = await engine.provider as? TestProvider
        let first = try XCTUnwrap(client)
        try await engine.submit("before-disconnect")
        try await eventually { await engine.snapshot().state.conductor.run?.turnID != nil }
        try await first.complete("main", "remember-this")
        try await eventually { await engine.snapshot().state.conductor.canStartFreshSession }
        await first.emit(.disconnected("offline"))
        try await eventually { await engine.snapshot().state.conductor.threadID == nil }
        await engine.connect()
        let newClient = await engine.provider as? TestProvider
        let next = try XCTUnwrap(newClient)
        XCTAssertFalse(first === next)
        try await engine.submit("after-disconnect")
        try await eventually { await next.turns.count == 1 }
        let prompts = await next.receivedPrompts
        XCTAssertTrue(prompts.values.first?.contains("remember-this") == true)
        try await next.complete("main", "after-reconnect")
        try await eventually { await engine.snapshot().state.conductor.canStartFreshSession }
        await next.emit(.threadClosed("session-main"))
        try await eventually { await engine.snapshot().state.conductor.threadID == nil }
        try await engine.submit("after-close")
        try await eventually { await next.turns.count == 2 }
        let message = await next.turns.last!.message
        let prompt = await next.receivedPrompts[message.id]
        XCTAssertTrue(prompt?.contains("after-reconnect") == true)
        try await next.complete("main", "last-answer")
        try await eventually { await engine.snapshot().state.conductor.canStartFreshSession }
        try await engine.startFreshSession("main", replacing: "session-main")
        try await engine.submit("clean-start")
        try await eventually { await next.turns.count == 3 }
        let clean = await next.turns.last!.message
        let cleanPrompt = await next.receivedPrompts[clean.id] ?? ""
        XCTAssertTrue(cleanPrompt.contains("clean-start"))
        XCTAssertFalse(cleanPrompt.contains("last-answer"))
        XCTAssertFalse(cleanPrompt.contains("after-close"))
        await engine.shutdown()
    }
}

extension DispatcherTests {
    func testClosingActiveConductorDiscardsApprovalsAndPreservesOneContinuation() async throws {
        let (engine, provider) = try await setup()
        try await engine.submit("unique-task")
        try await eventually { await engine.snapshot().state.conductor.run?.turnID != nil }
        let params: JSONValue = ["threadId": "session-main", "turnId": "turn-0", "command": "git status"]
        let approval = try XCTUnwrap(Approval(id: 9, method: "item/commandExecution/requestApproval", params: params))
        await provider.emit(.approval(approval))
        try await eventually { await engine.snapshot().approvals.count == 1 }
        await provider.emit(.threadClosed("session-main"))
        try await eventually { await engine.snapshot().state.conductor.paused }
        let snapshot = await engine.snapshot()
        XCTAssertTrue(snapshot.approvals.isEmpty)
        XCTAssertNil(snapshot.state.conductor.threadID)
        XCTAssertEqual(snapshot.state.conductor.queue.map(\.origin), [.continuation])
        await provider.emit(.approval(approval))
        try await eventually { await provider.decisions[9] == approval.denial }
        try await engine.control("main", .resume)
        try await eventually { await provider.turns.count == 2 }
        let message = await provider.turns.last!.message
        let prompt = await provider.receivedPrompts[message.id] ?? ""
        XCTAssertEqual(prompt.components(separatedBy: "unique-task").count, 2)
    }
}

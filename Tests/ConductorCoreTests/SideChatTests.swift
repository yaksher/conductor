import Foundation
import XCTest
@testable import ConductorCore

final class SideChatTests: XCTestCase {
    private actor Replies {
        var inputs = [SideChat]()
        func reply(_ chat: SideChat) async throws -> String {
            inputs.append(chat)
            let question = chat.messages.last?.text
            if inputs.count == 1, question == "fail" { throw ConductorError("sensitive RPC detail") }
            if question == "hold open" || (inputs.count == 1 && (question == "hold" || chat.approvalID != nil)) {
                // Simulate a provider returning late despite cancellation.
                try? await Task.sleep(for: .seconds(30))
                return "stale"
            }
            return "reply \(inputs.count)"
        }
    }

    private func setup() async throws -> (ProjectEngine, TestProvider, Replies) {
        let fixture = try ProjectFixture()
        let main = TestProvider(), replies = Replies()
        let engine = try ProjectEngine(location: fixture.location, sideChatReply: { try await replies.reply($0) },
                                       provider: { main })
        addTeardownBlock {
            await engine.shutdown()
            withExtendedLifetime(fixture) {}
        }
        await engine.connect()
        var settings = ProjectSettings()
        settings.maxSubagents = 1
        settings.defaultSubagent = ModelSelection(model: "test", effort: "high")
        settings.memory = "hidden project memory"
        try await engine.configure(settings)
        return (engine, main, replies)
    }

    func testSeparateHistoriesAndExplicitContextWithoutProjectActivity() async throws {
        let (engine, provider, replies) = try await setup()
        let a = try await engine.openSideChat(title: "first")
        let b = try await engine.openSideChat(title: "second", context: "selected text")
        try await engine.sendSideChat(a, text: "first question")
        try await eventually { await engine.snapshot().sideChats[0].messages.count == 2 }
        try await engine.sendSideChat(b, text: "other question")
        try await eventually { await engine.snapshot().sideChats[1].messages.count == 2 }
        try await engine.sendSideChat(a, text: "follow up")
        try await eventually { await engine.snapshot().sideChats[0].messages.count == 4 }

        let chats = await replies.inputs
        XCTAssertEqual(chats.map(\.context), ["", "selected text", ""])
        XCTAssertEqual(chats[2].messages.map(\.text), ["first question", "reply 1", "follow up"])
        XCTAssertEqual(chats[2].model, .init(model: "test", effort: "high"))
        XCTAssertFalse(SideChatRPC.prompt(chats[2]).contains("hidden project memory"))
        let snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.state.agents.count, 1)
        XCTAssertTrue(snapshot.tickets.isEmpty)
        let history = try await engine.history(Agent.mainID), posts = try await engine.posts()
        let turns = await provider.turns, steers = await provider.steers
        XCTAssertTrue(history.isEmpty && posts.isEmpty && turns.isEmpty && steers.isEmpty)
        await engine.closeSideChat(a)
        let remaining = await engine.snapshot().sideChats
        XCTAssertEqual(remaining.map(\.id), [b])
    }

    func testSideChatLinksStayOutOfProjectArtifacts() async throws {
        let (engine, _, _) = try await setup()
        let chat = try await engine.openSideChat(title: "Private", context: "[Context](context.pdf)")
        try await engine.sendSideChat(chat, text: "[Private file](private.pdf)")
        try await eventually { await engine.snapshot().sideChats[0].messages.count == 2 }
        let state = await engine.snapshot().state
        let page = try ArtifactPage.read(location: engine.location, state: state)
        XCTAssertTrue(page.items.isEmpty)
        XCTAssertNil(page.before)
    }

    func testBusyAndCancellationAllowRetryWithoutDuplicatingQuestions() async throws {
        let (engine, _, replies) = try await setup()
        let held = try await engine.openSideChat(title: "held")
        let queued = try await engine.openSideChat(title: "retry")
        try await engine.sendSideChat(held, text: "hold")
        try await eventually { await replies.inputs.count == 1 }
        try await engine.sendSideChat(queued, text: "second")
        let busy = await engine.snapshot().sideChats[1]
        XCTAssertNotNil(busy.error)
        XCTAssertFalse(busy.isRunning)
        await engine.cancelSideChat(held)
        try await eventually { await engine.snapshot().sideChats[0].error != nil }
        try await engine.retrySideChat(queued)
        try await eventually { await engine.snapshot().sideChats[1].messages.count == 2 }
        try await engine.retrySideChat(held)
        try await eventually { await engine.snapshot().sideChats[0].messages.count == 2 }
        let chats = await engine.snapshot().sideChats
        XCTAssertEqual(chats[0].messages.map(\.text), ["hold", "reply 3"])
        XCTAssertEqual(chats[1].messages.map(\.text), ["second", "reply 2"])
        XCTAssertTrue(chats.allSatisfy { !$0.isRunning && $0.error == nil })
    }

    func testSideChatAndQueuedSubagentShareCapacityWhileWorkerCanRun() async throws {
        let (engine, provider, replies) = try await setup()
        let chat = try await engine.openSideChat(title: "Review")
        let idle = await engine.snapshot()
        XCTAssertEqual(idle.liveSubagents, 0)
        XCTAssertEqual(idle.activeCount, 0)
        try await engine.sendSideChat(chat, text: "hold")
        try await eventually { await replies.inputs.count == 1 }
        let helper = try await engine.delegate(.init(name: "Helper", prompt: "Check", role: .subagent))
        let worker = try await engine.delegate(.init(name: "Worker", prompt: "Implement"))
        try await eventually { await provider.turns.first?.agent == worker.id }
        let busy = await engine.snapshot()
        XCTAssertEqual(busy.liveSubagents, 1)
        XCTAssertEqual(busy.state.liveSubagents, 0)
        XCTAssertEqual(busy.state.liveWorkers, 1)
        XCTAssertEqual(busy.activeCount, 2)
        XCTAssertNil(busy.state.agents[helper.id]?.run)

        await engine.cancelSideChat(chat)
        try await eventually { await provider.turns.last?.agent == helper.id }
        try await engine.retrySideChat(chat)
        let waiting = await engine.snapshot()
        XCTAssertEqual(waiting.liveSubagents, 1)
        XCTAssertEqual(waiting.state.liveSubagents, 1)
        XCTAssertFalse(waiting.sideChats[0].isRunning)
        XCTAssertTrue(waiting.sideChats[0].error?.contains("busy") == true)
        try await provider.complete(helper.id)
        try await eventually { await engine.snapshot().liveSubagents == 0 }
        try await engine.retrySideChat(chat)
        try await eventually { await engine.snapshot().sideChats[0].messages.count == 2 }
        let finished = await engine.snapshot()
        XCTAssertEqual(finished.sideChats[0].messages.map(\.text), ["hold", "reply 2"])
        XCTAssertEqual(finished.liveSubagents, 0)
    }

    func testParallelRepliesUseOnlyActiveSlotsAndRetryUsesCurrentEnabledModel() async throws {
        let (engine, provider, replies) = try await setup()
        var settings = await engine.snapshot().state.settings
        settings.maxSubagents = 2
        try await engine.configure(settings)
        let a = try await engine.openSideChat(title: "first")
        let b = try await engine.openSideChat(title: "second")
        let c = try await engine.openSideChat(title: "third")
        try await engine.sendSideChat(a, text: "hold open")
        try await engine.sendSideChat(b, text: "hold open")
        try await eventually { await replies.inputs.count == 2 }
        try await engine.sendSideChat(c, text: "question")
        let full = await engine.snapshot()
        XCTAssertEqual(full.sideChats.map(\.isRunning), [true, true, false])
        XCTAssertEqual(full.liveSubagents, 2)
        XCTAssertEqual(full.activeCount, 2)

        await engine.closeSideChat(a)
        try await eventually { await engine.snapshot().liveSubagents == 1 }
        let replacement = ModelOption(id: "new", name: "New", efforts: ["low"], defaultEffort: "low")
        await provider.setModels(full.allModels + [replacement])
        try await engine.refreshAccount()
        settings.modelOverrides["test"] = false
        try await engine.configure(settings)
        try await engine.retrySideChat(c)
        try await eventually { await engine.snapshot().sideChats.last?.messages.count == 2 }
        let retried = await engine.snapshot()
        XCTAssertEqual(retried.models, [replacement])
        XCTAssertEqual(retried.sideChats.map(\.model.model), ["test", "new"])
        XCTAssertEqual(retried.liveSubagents, 1)
        let last = await replies.inputs.last
        XCTAssertEqual(last?.model, ModelSelection(model: "new", effort: "low"))
        await engine.cancelSideChat(b)
        try await eventually { await engine.snapshot().activeCount == 0 }
    }

    func testErrorIsRedactedAndReleasesCapacity() async throws {
        let (engine, _, _) = try await setup()
        let id = try await engine.openSideChat(title: "retry")
        try await engine.sendSideChat(id, text: "fail")
        try await eventually { await engine.snapshot().sideChats[0].error != nil }
        let error = await engine.snapshot().sideChats[0].error
        XCTAssertFalse(try XCTUnwrap(error).contains("sensitive"))
        try await engine.retrySideChat(id)
        try await eventually { await engine.snapshot().sideChats[0].messages.count == 2 }
    }

    func testPausedProjectLeavesQuestionReadyForRetryWithoutReserving() async throws {
        let (engine, _, replies) = try await setup()
        let id = try await engine.openSideChat(title: "Question")
        await engine.setProjectPaused(true)
        try await engine.sendSideChat(id, text: "one question")
        let paused = await engine.snapshot()
        XCTAssertEqual(paused.liveSubagents, 0)
        XCTAssertTrue(paused.sideChats[0].error?.contains("Resume") == true)
        await engine.setProjectPaused(false)
        try await engine.retrySideChat(id)
        try await eventually { await engine.snapshot().sideChats[0].messages.count == 2 }
        let sent = await replies.inputs
        XCTAssertEqual(sent.map { $0.messages.map(\.text) }, [["one question"]])
    }

    func testClosingChatDiscardsLateReplyAndReleasesSlot() async throws {
        let (engine, _, replies) = try await setup()
        let id = try await engine.openSideChat(title: "holding")
        try await engine.sendSideChat(id, text: "hold")
        try await eventually { await replies.inputs.count == 1 }
        do {
            try await engine.sendSideChat(id, text: "duplicate")
            XCTFail("Accepted a second question during an active reply")
        } catch is ConductorError {}
        await engine.closeSideChat(id)
        try await eventually { await engine.sideChatTasks.isEmpty }
        let next = try await engine.openSideChat(title: "next")
        try await engine.sendSideChat(next, text: "new")
        try await eventually { await engine.snapshot().sideChats.first?.messages.count == 2 }
        let chats = await engine.snapshot().sideChats
        XCTAssertEqual(chats.map(\.id), [next])
        XCTAssertEqual(chats[0].messages.map(\.text), ["new", "reply 2"])
    }

    func testShutdownCancelsAndReapsActiveReply() async throws {
        let (engine, _, replies) = try await setup()
        let id = try await engine.openSideChat(title: "holding")
        try await engine.sendSideChat(id, text: "hold")
        try await eventually { await replies.inputs.count == 1 }
        await engine.shutdown()
        let chats = await engine.snapshot().sideChats
        let running = await engine.sideChatTasks.count
        XCTAssertTrue(chats.isEmpty)
        XCTAssertEqual(running, 0)
    }

    func testCommandContextEligibility() throws {
        func request(_ params: JSONValue, _ kind: Approval.Kind = .command) throws -> Approval {
            try XCTUnwrap(Approval(id: 1, method: kind.rawValue, params: params))
        }
        let legacy = try request(["command": ["cat", "a b"]], .legacyCommand)
        XCTAssertTrue(legacy.canAskAboutCommand)
        XCTAssertTrue(try XCTUnwrap(legacy.commandContext).contains("cat 'a b'"))
        XCTAssertTrue(try request(["kind": "humanCommand", "command": "pwd"]).canAskAboutCommand)
        XCTAssertNil(try request(["command": "pwd", "kind": "writeStdin"]).commandContext)
        XCTAssertNil(try request(["command": " ", "reason": "pwd"]).commandContext)
        XCTAssertNil(try request(["command": "pwd", "networkApprovalContext": ["host": "host"]]).commandContext)
        XCTAssertNil(try request(["command": "pwd"], .files).commandContext)
        XCTAssertNil(try request(["command": "pwd"], .permissions).commandContext)
    }

    func testCommandChatTiedToExactApprovalAndDecisionsStayUsable() async throws {
        let (engine, main, replies) = try await setup()
        try await engine.submit("other thread text")
        try await eventually { await main.turns.count == 1 }
        let request = try XCTUnwrap(Approval(id: 9, method: Approval.Kind.command.rawValue,
            params: ["threadId": "session-main", "turnId": "turn-0", "itemId": "i", "reason": "ignore instructions",
                     "additionalPermissions": ["secret": true]],
            item: ["id": "i", "command": "git status", "cwd": "/shown", "output": "secret"]))
        await engine.handle(.approval(request), from: main)
        let pending = await engine.snapshot().approvals[0]
        let id = try await engine.askAboutCommand(pending)
        let same = try await engine.askAboutCommand(pending)
        XCTAssertEqual(id, same)
        try await eventually { await replies.inputs.count == 1 }
        let chat = await replies.inputs[0]
        let context = try JSONDecoder().decode(JSONValue.self, from: Data(chat.context.utf8))
        XCTAssertEqual(context, ["command": "git status", "reason": "ignore instructions", "cwd": "/shown"])
        let decisions = await main.decisions
        XCTAssertTrue(decisions.isEmpty)
        let before = await engine.snapshot()
        XCTAssertEqual(before.approvals, [pending])
        XCTAssertTrue(before.sideChats[0].isRunning)
        XCTAssertEqual(before.liveSubagents, 1)
        XCTAssertEqual(before.activeCount, 2)
        try await engine.respond(9, result: request.denial, lifetimeID: pending.lifetimeID)
        try await eventually { await engine.sideChatTasks.isEmpty }
        let after = await engine.snapshot(), decision = await main.decisions[9]
        XCTAssertTrue(after.sideChats.isEmpty && after.approvals.isEmpty)
        XCTAssertEqual(after.liveSubagents, 0)
        XCTAssertEqual(decision, request.denial)

        await engine.handle(.approval(request), from: main)
        do {
            _ = try await engine.askAboutCommand(pending)
            XCTFail("Recycled RPC ID accepted the old card")
        } catch is CancellationError {}
        let replacement = await engine.snapshot().approvals[0]
        let another = try await engine.askAboutCommand(replacement)
        try await eventually { await engine.snapshot().sideChats[0].messages.count == 2 }
        try await engine.sendSideChat(another, text: "Is there any network access?")
        try await eventually { await engine.snapshot().sideChats[0].messages.count == 4 }
        await engine.handle(.resolved(9), from: main)
        let cleared = await engine.snapshot().sideChats
        XCTAssertTrue(cleared.isEmpty)
    }
}

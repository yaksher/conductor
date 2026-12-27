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

    func testModelOverrideIsPerChatAndSurvivesFollowups() async throws {
        let (engine, provider, replies) = try await setup()
        let first = try await engine.openSideChat(title: "First")
        let second = try await engine.openSideChat(title: "Second")
        let choices = try await provider.models()
        await provider.setModels(choices + [.init(id: "other", name: "Other", efforts: ["low"], isDefault: false)])
        try await engine.refreshAccount()
        let pick = ModelSelection(model: "other", effort: "low")
        try await engine.selectSideChatModel(first, selection: pick)
        do {
            try await engine.selectSideChatModel(first, selection: .init(model: "other", effort: "high"))
            XCTFail("Invalid effort accepted")
        } catch {}
        for (index, id) in [first, second, first].enumerated() {
            try await engine.sendSideChat(id, text: "Q")
            try await eventually { await engine.snapshot().liveSubagents == 0 }
            let inputs = await replies.inputs
            XCTAssertEqual(inputs.count, index + 1)
            XCTAssertEqual(inputs.last?.model, id == first ? pick : .init(model: "test", effort: "high"))
        }
        try await engine.selectSideChatModel(first, selection: nil)
        let snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.sideChats.first?.model, snapshot.state.settings.defaultSubagent)
    }

    func testDisabledOverrideRequiresNewChoiceAndDefaultTracksProject() async throws {
        let (engine, provider, replies) = try await setup()
        let choices = try await provider.models()
        let other = ModelOption(id: "other", name: "Other", efforts: ["low"], defaultEffort: "low")
        await provider.setModels(choices + [other])
        try await engine.refreshAccount()
        let id = try await engine.openSideChat(title: "Explicit")
        _ = try await engine.openSideChat(title: "Default")
        let explicit = ModelSelection(model: "test", effort: "high")
        try await engine.selectSideChatModel(id, selection: explicit)
        try await engine.sendSideChat(id, text: "fail")
        try await eventually { await engine.snapshot().sideChats.first?.error != nil }

        var settings = await engine.snapshot().state.settings
        settings.modelOverrides["test"] = false
        settings.defaultSubagent = .init(model: other.id, effort: "low")
        try await engine.configure(settings)
        try await engine.retrySideChat(id)
        let blocked = await engine.snapshot()
        XCTAssertEqual(blocked.liveSubagents, 0)
        XCTAssertNotNil(blocked.sideChats.first?.error)
        XCTAssertEqual(blocked.sideChats.map(\.model), [explicit, settings.defaultSubagent])
        XCTAssertEqual(blocked.sideChats.map(\.usesProjectDefault), [false, true])
        do {
            try await engine.selectSideChatModel(id, selection: explicit)
            XCTFail("Disabled choice accepted")
        } catch is ConductorError {}
        try await engine.selectSideChatModel(id, selection: nil)
        try await engine.retrySideChat(id)
        try await eventually { await engine.snapshot().sideChats.first?.messages.count == 2 }
        let inputs = await replies.inputs
        XCTAssertEqual(inputs.map(\.model), [explicit, settings.defaultSubagent])
        XCTAssertEqual(inputs.last?.messages.map(\.text), ["fail"])
    }

    func testReplyAccessExpiresEvenWhenSameChatRetries() async throws {
        let (engine, _, replies) = try await setup()
        let id = try await engine.openSideChat(title: "Scoped")
        try await engine.sendSideChat(id, text: "hold open")
        try await eventually { await replies.inputs.count == 1 }
        let first = await replies.inputs.first
        let old = try XCTUnwrap(first?.access)
        await engine.cancelSideChat(id)
        try await eventually { await engine.snapshot().liveSubagents == 0 }
        try await engine.retrySideChat(id)
        try await eventually { await replies.inputs.count == 2 }
        let last = await replies.inputs.last
        let current = try XCTUnwrap(last?.access)
        do {
            _ = try await old.read("read_checkout", ["path": "fixture.txt"])
            XCTFail("Access from the cancelled reply remained valid")
        } catch SideChatFailure.isolation {}
        let text = try await current.read("read_checkout", ["path": "fixture.txt"])
        XCTAssertTrue(text.contains("temporary fixture"))
        await engine.cancelSideChat(id)
    }

    func testCheckoutRejectsReplacementsLinksAndBinaryDataAndPagesUTF8() throws {
        let fixture = try ProjectFixture()
        defer { withExtendedLifetime(fixture) {} }
        let fm = FileManager.default
        let root = fixture.folder.appendingPathComponent("checkout", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        let checkout = try XCTUnwrap(SideAccess.Checkout(root))
        func page(_ path: String, _ offset: Int = 0) throws -> JSONValue {
            let text = try SideAccess.read(root: checkout, path: path, offset: offset)
            return try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
        }
        let prefix = String(repeating: "x", count: 16383)
        try Data((prefix + "🌳end").utf8).write(to: root.appendingPathComponent("long.txt"))
        let first = try page("long.txt")
        XCTAssertEqual(first["text"].string, prefix)
        let next = try XCTUnwrap(first["next"].int)
        XCTAssertEqual(try page("long.txt", next)["text"].string, "🌳end")
        try Data([0xff, 0xfe]).write(to: root.appendingPathComponent("binary"))
        try fm.linkItem(at: fixture.location.root.appendingPathComponent("fixture.txt"),
                        to: root.appendingPathComponent("hardlink"))
        XCTAssertThrowsError(try page("binary"))
        XCTAssertThrowsError(try page("hardlink"))
        let original = fixture.folder.appendingPathComponent("previous")
        try fm.moveItem(at: root, to: original)
        try fm.createSymbolicLink(at: root, withDestinationURL: fixture.location.root)
        XCTAssertNil(SideAccess.Checkout(root))
        XCTAssertThrowsError(try page("fixture.txt"))
        try fm.removeItem(at: root)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        XCTAssertThrowsError(try SideAccess.read(root: checkout, path: ".", offset: 0))
    }

    func testAttachedMainScopeFiltersPagesAndExactSequenceReads() async throws {
        let (engine, _, replies) = try await setup()
        await engine.record(.init(agentID: "main", kind: .user, text: "Visible request"))
        await engine.record(.init(agentID: "main", kind: .result, text: "Internal result"))
        let rows = try await engine.history("main")
        let sequence = try XCTUnwrap(rows.last?.sequence)
        for (index, filtered) in [true, false].enumerated() {
            let id = try await engine.openSideChat(title: "Scope", forUserOnly: filtered)
            try await engine.sendSideChat(id, text: "hold open")
            try await eventually { await replies.inputs.count == index + 1 }
            let input = await replies.inputs.last
            let access = try XCTUnwrap(input?.access)
            let page = try await access.read("read_chat", [:])
            XCTAssertTrue(page.contains("Visible request"))
            XCTAssertEqual(page.contains("Internal result"), !filtered)
            do {
                let text = try await access.read("read_chat", ["sequence": .int(Int(sequence))])
                XCTAssertFalse(filtered)
                XCTAssertEqual(text, "Internal result")
            } catch SideChatFailure.isolation {
                XCTAssertTrue(filtered)
            }
            await engine.closeSideChat(id)
            try await eventually { await engine.snapshot().liveSubagents == 0 }
        }
    }

    func testSideChatReadsOnlyAttachedWorkerAndItsLiveFiles() async throws {
        let (engine, provider, replies) = try await setup()
        let worker = try await engine.delegate(Assignment(name: "Attached", prompt: "Worker-only question"))
        try await eventually { await provider.turns.count == 1 }
        try await engine.submit("Main-only question")
        let id = try await engine.openSideChat(title: "Worker", parentID: worker.id)
        try await engine.sendSideChat(id, text: "hold open")
        try await eventually { await replies.inputs.count == 1 }
        let snapshot = await engine.snapshot()
        let root = try XCTUnwrap(snapshot.state.workspace(for: worker)?.git.path)
        try "edited worker file".write(to: root.appendingPathComponent("fixture.txt"), atomically: true, encoding: .utf8)
        let fm = FileManager.default
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("link").path, withDestinationPath: "/tmp")
        let input = await replies.inputs.first
        let access = try XCTUnwrap(input?.access)
        XCTAssertNil(snapshot.sideChats.first?.access)
        let history = try await access.read("read_chat", [:])
        XCTAssertTrue(history.contains("Worker-only question"))
        XCTAssertFalse(history.contains("Main-only question"))
        let main = try await engine.history(Agent.mainID)
        let sequence = try XCTUnwrap(main.last?.sequence)
        for (tool, arguments): (String, JSONValue) in [
            ("read_chat", ["sequence": .int(Int(sequence))]), ("read_chat", ["agentID": "main"]),
            ("read_chat", ["before": 0]), ("read_checkout", ["path": ".", "offset": "0"]),
            ("read_checkout", ["path": ".", "workspace": "root"]), ("project_agents", [:])
        ] {
            do {
                _ = try await access.read(tool, arguments)
                XCTFail("Invalid read accepted")
            } catch SideChatFailure.isolation {}
        }
        for index in 0..<12 {
            let text = index == 0 ? String(repeating: "a", count: 2048) + "tail" : "row \(index)"
            await engine.record(.init(agentID: worker.id, kind: .assistant, text: text, detail: "excluded details"))
        }
        let recent = try await access.read("read_chat", [:])
        XCTAssertFalse(recent.contains("excluded details"))
        let rows = try JSONDecoder().decode(JSONValue.self, from: Data(recent.utf8))
        let oldest = try XCTUnwrap(rows.array?.first)
        XCTAssertEqual(oldest["more"], true)
        let tail = try await access.read("read_chat", ["sequence": oldest["sequence"], "offset": 2048])
        XCTAssertEqual(tail, "tail")
        let earlier = try await access.read("read_chat", ["before": oldest["sequence"]])
        XCTAssertTrue(earlier.contains("Worker-only question"))
        let listing = try await access.read("read_checkout", ["path": "."])
        XCTAssertTrue(listing.contains("fixture.txt"))
        XCTAssertFalse(listing.contains(".git"))
        let text = try await access.read("read_checkout", ["path": "fixture.txt"])
        XCTAssertTrue(text.contains("edited worker file"))
        for path in ["../", "/etc/passwd", ".git", "link", "link/file", "foo/../fixture.txt"] {
            do {
                _ = try await access.read("read_checkout", ["path": .string(path)])
                XCTFail("Accepted \(path)")
            } catch {}
        }
        await engine.closeSideChat(id)
        do {
            _ = try await access.read("read_chat", [:])
            XCTFail("Closed chat still has access")
        } catch {}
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

    func testFirstCommandReviewValidatesChoiceAndKeepsItAcrossBusyRetry() async throws {
        let (engine, provider, replies) = try await setup()
        let options = try await provider.models()
        await provider.setModels(options + [
            .init(id: "other", name: "Other", efforts: ["low"]),
            .init(id: "disabled", name: "Disabled", efforts: ["low"])
        ])
        try await engine.refreshAccount()
        var settings = await engine.snapshot().state.settings
        settings.modelOverrides["disabled"] = false
        try await engine.configure(settings)
        try await engine.submit("Check")
        try await eventually { await provider.turns.count == 1 }
        let request = try XCTUnwrap(Approval(id: 9, method: Approval.Kind.command.rawValue,
            params: ["threadId": "session-main", "turnId": "turn-0", "command": "git status"]))
        await engine.handle(.approval(request), from: provider)
        let pending = await engine.snapshot().approvals[0]
        for invalid in [ModelSelection(model: "disabled"), .init(model: "other", effort: "high")] {
            do {
                _ = try await engine.askAboutCommand(pending, selection: invalid)
                XCTFail("Invalid command review choice accepted")
            } catch is ConductorError {}
        }
        let initial = await engine.snapshot()
        XCTAssertTrue(initial.sideChats.isEmpty)
        XCTAssertEqual(initial.liveSubagents, 0)
        let busy = try await engine.openSideChat(title: "Busy")
        try await engine.sendSideChat(busy, text: "hold")
        try await eventually { await replies.inputs.count == 1 }
        let choice = ModelSelection(model: "other", effort: "low")
        let id = try await engine.askAboutCommand(pending, selection: choice, forUserOnly: false)
        let same = try await engine.askAboutCommand(pending)
        XCTAssertEqual(id, same)
        let blocked = await engine.snapshot().sideChats.last
        XCTAssertNotNil(blocked?.error)
        XCTAssertEqual(blocked?.model, choice)
        await engine.cancelSideChat(busy)
        try await eventually { await engine.snapshot().liveSubagents == 0 }
        try await engine.retrySideChat(id)
        try await eventually { await engine.snapshot().sideChats.last?.messages.count == 2 }
        try await engine.sendSideChat(id, text: "Why?")
        try await eventually { await engine.snapshot().sideChats.last?.messages.count == 4 }
        let inputs = await replies.inputs
        XCTAssertEqual(inputs.map(\.model), [settings.defaultSubagent, choice, choice])
        XCTAssertEqual(inputs.map(\.forUserOnly), [true, false, false])
        XCTAssertFalse(inputs[1].usesProjectDefault)
        let snapshot = await engine.snapshot(), decisions = await provider.decisions
        XCTAssertEqual(snapshot.approvals, [pending])
        XCTAssertTrue(decisions.isEmpty)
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
        XCTAssertTrue(chat.forUserOnly)
        XCTAssertTrue(chat.usesProjectDefault)
        XCTAssertEqual(chat.model, .init(model: "test", effort: "high"))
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

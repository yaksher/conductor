import Foundation
import XCTest
@testable import ConductorCore

actor TestProvider: InferenceProvider {
    nonisolated let events: AsyncStream<ProviderEvent>
    let pipe: AsyncStream<ProviderEvent>.Continuation
    var sessions: [String: String] = [:]
    var turns: [(agent: String, thread: String, turn: String, message: DispatchMessage)] = []
    var steers: [(turn: String, message: DispatchMessage)] = []
    var receivedPrompts = [String: String]()
    private var catalog = [ModelOption(id: "test", name: "Test", efforts: ["low", "high"], isDefault: true)]
    private var openGate: AsyncStream<Void>?
    var openedModels = [ModelSelection]()
    var startedModels = [ModelSelection]()
    func setModels(_ options: [ModelOption]) { catalog = options }
    func delayOpen(until gate: AsyncStream<Void>) { openGate = gate }
    var toolOutputs: [JSONValue: String] = [:]
    var decisions: [JSONValue: JSONValue] = [:]
    var interrupted = [String]()
    var released = [String]()
    var suspended = [String]()
    private var suspensionGate: AsyncStream<Void>?
    func delaySuspension(until gate: AsyncStream<Void>) { suspensionGate = gate }
    func suspend(thread: String) async {
        suspended.append(thread)
        if let gate = suspensionGate {
            suspensionGate = nil
            for await _ in gate { break }
        }
    }
    private var racingAnswer: String?
    func answerDuringNextSteer(_ text: String) { racingAnswer = text }
    var rejectSteering = false
    var rejectStart = false
    var signedIn = true
    var finishBeforeAck = false

    init() { (events, pipe) = AsyncStream.makeStream() }
    func connect() async throws {}
    func account() async throws -> AccountSummary? { signedIn ? AccountSummary(plan: "test") : nil }
    var report = LimitReport(windows: [])
    var limitReads = 0
    private var limitGate: AsyncStream<Void>?
    func delayLimits(until gate: AsyncStream<Void>) { limitGate = gate }
    var tokenReads = 0
    var tokenDays: [DailyTokens]?
    func setUsage(_ report: LimitReport, days: [DailyTokens]? = nil) {
        self.report = report
        tokenDays = days
    }
    func limits() async throws -> LimitReport {
        limitReads += 1
        let snapshot = report
        if let gate = limitGate {
            limitGate = nil
            for await _ in gate { break }
        }
        return snapshot
    }
    func dailyUsage() async throws -> [DailyTokens]? {
        tokenReads += 1
        return tokenDays
    }
    func models() async throws -> [ModelOption] { catalog }
    func login() async throws -> URL { URL(string: "https://example.invalid")! }
    func cancelLogin() async throws {}
    func open(_ config: ThreadConfiguration) async throws -> ThreadSession {
        let initial = "session-\(config.agent.id)"
        let sessionID = config.agent.threadID ?? (released.contains(initial) ? UUID().uuidString : initial)
        sessions[config.agent.id] = sessionID
        openedModels.append(config.agent.model)
        if let gate = openGate {
            openGate = nil
            for await _ in gate { break }
        }
        return .init(id: sessionID, model: config.agent.model.model ?? "test")
    }
    func start(thread: String, message: DispatchMessage, prompt: String, config: ThreadConfiguration) async throws -> String {
        if rejectStart { throw ConductorError("Start rejected") }
        let id = "turn-\(turns.count)"
        receivedPrompts[message.id] = prompt
        startedModels.append(config.agent.model)
        turns.append((config.agent.id, thread, id, message))
        pipe.yield(.started(thread: thread, turn: id))
        if finishBeforeAck {
            pipe.yield(.ended(thread: thread, turn: id, outcome: .success))
            try await Task.sleep(for: .milliseconds(20))
        }
        return id
    }
    func steer(thread: String, turn: String, message: DispatchMessage, prompt: String) async throws {
        receivedPrompts[message.id] = prompt
        steers.append((turn, message))
        if let racingAnswer {
            self.racingAnswer = nil
            pipe.yield(.item(thread: thread, item: .init(agentID: "", turnID: turn, kind: .assistant, text: racingAnswer)))
            try await Task.sleep(for: .milliseconds(20))
        }
        if rejectSteering {
            pipe.yield(.ended(thread: thread, turn: turn, outcome: .success))
            try await Task.sleep(for: .milliseconds(20))
            throw ConductorError("Turn already ended.")
        }
    }
    func interrupt(thread: String, turn: String) async throws {
        interrupted.append(turn)
        pipe.yield(.ended(thread: thread, turn: turn, outcome: .interrupted))
    }
    func respond(_ request: JSONValue, result: JSONValue) async throws { decisions[request] = result }
    func finish(_ call: ToolCall, text: String, success: Bool) async throws {
        toolOutputs[call.id] = success ? text : "ERROR " + text
    }
    func release(thread: String) async { released.append(thread) }
    func stop() async { pipe.finish() }
    func emit(_ event: ProviderEvent) { pipe.yield(event) }
    func set(steerFailure: Bool = false, startFailure: Bool = false, early: Bool = false, signedIn: Bool = true) {
        rejectSteering = steerFailure
        rejectStart = startFailure
        finishBeforeAck = early
        self.signedIn = signedIn
    }
    func complete(_ id: String, _ answer: String = "Ready") throws {
        let turn = try XCTUnwrap(turns.last(where: { $0.agent == id }))
        pipe.yield(.item(thread: turn.thread, item: TranscriptItem(id: "item-\(turn.turn)", agentID: "", turnID: turn.turn,
                                                                    kind: .assistant, text: answer)))
        pipe.yield(.ended(thread: turn.thread, turn: turn.turn, outcome: .success))
    }
}

func eventually(_ timeout: Duration = .seconds(5), file: StaticString = #filePath, line: UInt = #line,
                        _ test: () async throws -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    repeat {
        if try await test() { return }
        try await Task.sleep(for: .milliseconds(10))
    } while ContinuousClock.now < deadline
    XCTFail("Timed out waiting for the project state.", file: file, line: line)
    throw ConductorError("Timed out.")
}

final class DispatcherTests: XCTestCase {
    func setup() async throws -> (ProjectEngine, TestProvider) {
        let fixture = try ProjectFixture()
        let provider = TestProvider()
        let engine = try ProjectEngine(location: fixture.location, provider: { provider })
        addTeardownBlock {
            await engine.shutdown()
            withExtendedLifetime(fixture) {}
        }
        await engine.connect()
        return (engine, provider)
    }


    func testHardCapWithSeparateConductorSlotAndSharedWorktree() async throws {
        let (engine, provider) = try await setup()
        var settings = ProjectSettings()
        settings.maxWorkers = 1
        try await engine.configure(settings)
        let one = try await engine.delegate(Assignment(name: "Backend", prompt: "Implement parser"))
        let two = try await engine.delegate(Assignment(name: "Checks", prompt: "Test parser", workspaceID: one.workspaceID))
        try await engine.submit("Report progress")
        try await eventually { await provider.turns.count == 2 }
        var snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.state.liveWorkers, 1)
        XCTAssertEqual(snapshot.state.workspaces.count, 1)
        XCTAssertEqual(two.workspaceID, one.workspaceID)
        XCTAssertEqual(snapshot.state.agents[two.id]?.queue.count, 1)
        XCTAssertTrue(snapshot.state.agents[one.id]?.run != nil)
        XCTAssertEqual(snapshot.tickets.count, 2)
        try await provider.complete(one.id, "Parser ready")
        try await eventually { await provider.turns.count == 3 }
        try await eventually { await provider.steers.first?.message.text.contains("Parser ready") == true }
        snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.state.liveWorkers, 1)
        XCTAssertEqual(snapshot.tickets.first(where: { $0.assignee == one.id })?.status, .review)
        XCTAssertEqual(snapshot.state.agents[two.id]?.status, "Working")
    }

    func testDependencyReadyAndSingleBatchTicketTool() async throws {
        let (engine, provider) = try await setup()
        try await engine.submit("Plan a feature")
        try await eventually { await provider.turns.count == 1 }
        let args: JSONValue = ["action": "save", "edits": [
            ["id": "epic", "title": "Feature"],
            ["id": "backend", "title": "Backend", "parent": "epic"],
            ["id": "ui", "title": "UI", "parent": "epic", "dependencies": ["backend"]]
        ]]
        let call = ToolCall(id: 91, threadID: "session-main", turnID: "turn-0", name: "project_tasks", arguments: args)
        await provider.emit(.tool(call))
        try await eventually { await provider.toolOutputs[91] != nil }
        let output = await provider.toolOutputs[91]
        XCTAssertTrue(output?.contains("backend") == true, output ?? "")
        let wait = try await engine.delegate(Assignment(name: "UI", prompt: "Build UI", ticketID: "ui"))
        let queued = await engine.snapshot()
        XCTAssertNil(queued.state.agents[wait.id]?.run)
        XCTAssertEqual(queued.state.agents[wait.id]?.queue.count, 1)
        var backend = try XCTUnwrap(queued.tickets.first(where: { $0.id == "backend" }))
        backend.status = .done
        try await engine.saveTickets([backend])
        try await eventually { await provider.turns.last?.agent == wait.id }
        let saved = try TicketStore(root: engine.location.root).load()
        XCTAssertEqual(saved.first(where: { $0.id == "ui" })?.status, .inProgress)
        XCTAssertEqual(saved.first(where: { $0.id == "ui" })?.parentID, "epic")
    }

    func testNestedResultsReleaseWorkerSlotAndReturnToCurrentDelegator() async throws {
        let (engine, provider) = try await setup()
        var settings = ProjectSettings()
        settings.maxWorkers = 1
        settings.maxSubagents = 1
        try await engine.configure(settings)
        let worker = try await engine.delegate(.init(name: "Previously created by main", prompt: ""))
        let lead = try await engine.delegate(.init(name: "Reviewer", prompt: "Own the review", role: .coordinator))
        try await eventually { await provider.turns.count == 1 }
        try await engine.saveTickets([.init(id: "issue", title: "Check behavior")])
        try await engine.assign(ticketID: "issue", to: worker.id, from: lead.id)
        try await provider.complete(lead.id, "Waiting for the worker")
        try await eventually { await provider.turns.count == 2 }
        let a = try await engine.delegate(.init(name: "A", prompt: "Check A", role: .subagent, parentID: worker.id))
        let b = try await engine.delegate(.init(name: "B", prompt: "Check B", role: .subagent, parentID: worker.id))
        try await provider.complete(worker.id, "Waiting for the helpers")
        try await eventually { await provider.turns.count == 4 }
        let waitingNotice = await provider.turns.first { $0.agent == Agent.mainID }
        XCTAssertTrue(waitingNotice?.message.text.contains("Waiting for child results") == true)
        try await provider.complete(Agent.mainID)
        try await eventually { await engine.snapshot().state.conductor.run == nil }
        try await eventually { await engine.snapshot().state.agents[worker.id]?.waitingForResults == true }
        let waiting = await engine.snapshot()
        XCTAssertEqual(waiting.state.liveWorkers, 0)
        XCTAssertEqual(waiting.liveSubagents, 1)
        XCTAssertTrue(waiting.state.agents[worker.id]?.waitingForResults == true)
        XCTAssertTrue(waiting.state.agents[lead.id]?.waitingForResults == true)
        XCTAssertNil(waiting.state.conductor.run)
        XCTAssertEqual(waiting.tickets.first?.status, .inProgress)
        try await provider.complete(a.id, "Findings 1")
        try await eventually { await provider.turns.count == 6 }
        let resumed = await engine.snapshot().state
        XCTAssertNotNil(resumed.agents[worker.id]?.run)
        XCTAssertNotNil(resumed.agents[b.id]?.run)
        try await provider.complete(b.id, "Findings 2")
        try await eventually { await provider.steers.last?.message.text == "Findings 2" }
        try await provider.complete(worker.id, "Verified both")
        try await eventually { await provider.turns.count == 8 }
        let reviewing = await engine.snapshot()
        XCTAssertEqual(reviewing.state.conductor.run?.message.from, worker.id)
        XCTAssertTrue(reviewing.state.conductor.run?.message.text.contains("Verified both") == true)
        try await provider.complete(Agent.mainID)
        try await eventually { await engine.snapshot().state.conductor.run == nil }
        XCTAssertEqual(reviewing.tickets.first?.status, .review)
        XCTAssertEqual(reviewing.state.agents[lead.id]?.run?.message.text, "Ticket issue\nVerified both")
        try await provider.complete(lead.id, "All checks complete")
        try await eventually { await provider.turns.count == 9 }
        let main = try await engine.history("main")
        XCTAssertEqual(main.filter { $0.kind == .result }.map(\.text), ["All checks complete"])
        let all = await provider.turns
        XCTAssertEqual(all.filter { $0.agent == Agent.mainID }.map(\.message.from), [worker.id, worker.id, lead.id])
    }

    func testRepeatedPauseDoesNotAccumulateInstructionsOrLeakOldAnswers() async throws {
        let (engine, provider) = try await setup()
        let worker = try await engine.delegate(.init(name: "Proof", prompt: "Task one"))
        try await eventually { await provider.turns.count == 1 }
        try await provider.complete(worker.id, "Previous answer")
        try await eventually { await provider.turns.count == 2 }
        try await provider.complete("main")
        try await eventually { await engine.snapshot().state.activeCount == 0 }
        try await engine.saveTickets([.init(id: "second", title: "Task two")])
        try await engine.assign(ticketID: "second", to: worker.id)
        try await eventually { await engine.snapshot().state.agents[worker.id]?.run?.turnID != nil }
        for count in 3...4 {
            try await engine.control(worker.id, .pause)
            try await eventually { await engine.snapshot().state.conductor.run?.turnID != nil }
            let notice = await engine.snapshot().state.conductor.run?.message
            XCTAssertEqual(notice?.from, worker.id)
            XCTAssertTrue(notice?.text.contains("Interrupted") == true)
            try await provider.complete(Agent.mainID)
            try await eventually { await engine.snapshot().state.conductor.run == nil }
            try await engine.control(worker.id, .resume)
            try await eventually { await provider.turns.filter { $0.agent == worker.id }.count == count }
        }
        let turns = await provider.turns.filter { $0.agent == worker.id }
        let last = try XCTUnwrap(turns.last)
        XCTAssertEqual(last.message.text, turns[2].message.text)
        XCTAssertEqual(last.message.text.components(separatedBy: "Resume your interrupted task").count, 2)
        await provider.emit(.ended(thread: last.thread, turn: last.turn, outcome: .success))
        try await eventually { await provider.turns.last?.agent == "main" }
        let input = await provider.turns.last?.message.text
        XCTAssertEqual(input, "Ticket second\nFinished without a text summary.")
    }

    func testDirectMessageSteersExactTurnAndAlsoAppearsOnBoard() async throws {
        let (engine, provider) = try await setup()
        try await engine.submit("Work")
        try await eventually { await engine.snapshot().state.conductor.run?.turnID != nil }
        try await engine.post("Change plans", tags: ["#now"], recipient: "/main")
        try await eventually { await provider.steers.count == 1 }
        let target = await provider.steers.first
        XCTAssertEqual(target?.turn, "turn-0")
        XCTAssertEqual(target?.message.text, "Change plans")
        let posts = try await engine.posts()
        XCTAssertEqual(posts.map(\.recipient), ["/main"])
        XCTAssertEqual(posts.first?.tags, ["now"])
        XCTAssertEqual(posts.first?.sender, "/user")
        XCTAssertGreaterThan(posts.first?.sequence ?? 0, 0)
        let tagged = try await engine.posts(query: "#now")
        XCTAssertEqual(tagged.count, 1)
        try await provider.complete("main")
        try await eventually { await engine.snapshot().state.conductor.run == nil }
        let turns = await provider.turns
        XCTAssertEqual(turns.count, 1)
    }

    func testCancellingQueuedTicketAndDroppingRetryReleaseTheirAssignments() async throws {
        let (engine, provider) = try await setup()
        await engine.setProjectPaused(true)
        let worker = try await engine.delegate(.init(name: "Initial", prompt: "Run"))
        let snapshot = await engine.snapshot()
        var ticket = try XCTUnwrap(snapshot.tickets.first)
        ticket.status = .cancelled
        try await engine.saveTickets([ticket])
        let cancelled = await engine.snapshot()
        XCTAssertTrue(cancelled.state.agents[worker.id]?.queue.isEmpty == true)
        await engine.setProjectPaused(false)
        let calls = await provider.turns
        XCTAssertTrue(calls.isEmpty)
        let task = Ticket(id: "second", title: "Replacement")
        try await engine.saveTickets([task])
        try await engine.assign(ticketID: task.id, to: worker.id)
        try await eventually { await engine.snapshot().state.agents[worker.id]?.run?.turnID != nil }
        try await engine.control(worker.id, .pause)
        try await eventually { await engine.snapshot().state.agents[worker.id]?.run == nil }
        let paused = await engine.snapshot().state.agents[worker.id]
        let retry = try XCTUnwrap(paused?.queue.first)
        try await engine.removeQueued(retry.id, from: worker.id)
        let afterRemoval = await engine.snapshot().state.agents[worker.id]
        XCTAssertNil(afterRemoval?.assignment)
        try await engine.assign(ticketID: task.id, to: worker.id)
        try await engine.control(worker.id, .resume)
        try await eventually { await provider.turns.count == 2 }
    }

    func testCancellingAgentWhileWorktreeIsBeingCreatedDoesNotLaunchWorker() async throws {
        let (engine, provider) = try await setup()
        try await engine.submit("Plan")
        try await eventually { await engine.snapshot().state.conductor.run != nil }
        do {
            _ = try await engine.delegate(.init(name: "Stale", prompt: "Stale request"), originatingRun: "old-run")
            XCTFail("A stale request must not create an assignment.")
        } catch { XCTAssertTrue(error.localizedDescription.contains("ended or was paused")) }
        let snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.state.agents.count, 1)
        XCTAssertTrue(snapshot.state.workspaces.isEmpty)
        XCTAssertTrue(snapshot.tickets.isEmpty)
        let turns = await provider.turns
        XCTAssertEqual(turns.count, 1)
    }

    func testStaleTurnSteerFallsBackExactlyOnce() async throws {
        let (engine, provider) = try await setup()
        await provider.set(steerFailure: true)
        try await engine.submit("First")
        try await eventually { await engine.snapshot().state.conductor.run?.turnID == "turn-0" }
        try await engine.submit("Arrives at completion")
        try await eventually { await provider.turns.count == 2 }
        let turns = await provider.turns
        XCTAssertEqual(turns.last?.message.text, "Arrives at completion")
        let history = try await engine.history("main")
        XCTAssertEqual(history.filter { $0.text == "Arrives at completion" }.count, 1)
        await provider.emit(.ended(thread: "session-main", turn: "turn-0", outcome: .success))
        try await Task.sleep(for: .milliseconds(30))
        let state = await engine.snapshot().state
        XCTAssertEqual(state.conductor.run?.turnID, "turn-1")
    }

    func testPauseInterruptsAndHoldsQueuedWorkUntilResume() async throws {
        let (engine, provider) = try await setup()
        try await engine.submit("Hello")
        try await eventually { await engine.snapshot().state.conductor.run?.turnID != nil }
        await engine.setProjectPaused(true)
        try await engine.post("Later", recipient: "main")
        try await eventually { await engine.snapshot().state.conductor.run == nil }
        let paused = await engine.snapshot().state
        XCTAssertTrue(paused.paused)
        XCTAssertEqual(paused.queueCount, 2)
        let count = await provider.turns.count
        XCTAssertEqual(count, 1)
        await engine.setProjectPaused(false)
        try await eventually { await provider.turns.count == 2 }
        let resumed = await provider.turns.last
        XCTAssertEqual(resumed?.message.origin, .continuation)
        let interruptions = await provider.interrupted
        XCTAssertEqual(interruptions, ["turn-0"])
    }


    func testSubagentModelChoicesReachProviderFromManualConductorAndWorkerLaunches() async throws {
        let (engine, provider) = try await setup()
        let options = try await provider.models()
        await provider.setModels(options + [
            .init(id: "review", name: "Review", efforts: ["low", "high"], defaultEffort: "low"),
            .init(id: "other", name: "Other", efforts: ["low", "high"], defaultEffort: "low"),
            .init(id: "disabled", name: "Disabled", efforts: ["low"])
        ])
        try await engine.refreshAccount()
        var settings = ProjectSettings()
        settings.maxSubagents = 10
        settings.defaultWorker = .init(model: "test", effort: "low")
        settings.defaultSubagent = .init(model: "review", effort: "high")
        settings.modelOverrides["disabled"] = false
        try await engine.configure(settings)
        let explicit = ModelSelection(model: "other", effort: "high")
        for (index, choice) in [explicit, ModelSelection()].enumerated() {
            _ = try await engine.delegate(.init(name: "Manual", prompt: "Read", role: .subagent, model: choice))
            try await eventually { await provider.turns.count == index + 1 }
            let started = await provider.startedModels.last
            XCTAssertEqual(started, index == 0 ? explicit : settings.defaultSubagent)
        }
        do {
            _ = try await engine.delegate(.init(name: "Stale picker", prompt: "Read", role: .subagent,
                                                model: .init(model: "disabled")))
            XCTFail("A stale disabled choice was launched")
        } catch is ConductorError {}

        try await engine.submit("Review")
        try await eventually { await engine.snapshot().state.conductor.run?.turnID != nil }
        let worker = try await engine.delegate(.init(name: "Worker", prompt: "Review"))
        try await eventually { await engine.snapshot().state.agents[worker.id]?.run?.turnID != nil }
        let parents = await provider.turns.filter { $0.agent == Agent.mainID || $0.agent == worker.id }
        XCTAssertEqual(parents.count, 2)
        let cases: [([String: JSONValue], ModelSelection?)] = [
            (["model": "other", "effort": "high"], explicit),
            (["effort": "low"], .init(model: "review", effort: "low")),
            (["model": "other"], .init(model: "other", effort: "low")),
            ([:], settings.defaultSubagent),
            (["model": "disabled"], nil),
            (["model": "review", "effort": "unknown"], nil),
            (["model": 17], nil)
        ]
        for parent in parents {
            for (index, example) in cases.enumerated() {
                let (overrides, expected) = example
                let id = JSONValue.string("\(parent.agent)-\(index)")
                let args = overrides.merging(["name": "Child", "role": "subagent", "prompt": "Read"]) { value, _ in value }
                let count = await provider.turns.count
                await provider.emit(.tool(.init(id: id, threadID: parent.thread, turnID: parent.turn,
                                                name: "project_dispatch", arguments: .object(args))))
                try await eventually { await provider.toolOutputs[id] != nil }
                let output = await provider.toolOutputs[id] ?? ""
                XCTAssertEqual(output.hasPrefix("ERROR"), expected == nil, output)
                if let expected {
                    try await eventually { await provider.turns.count == count + 1 }
                    let opened = await provider.openedModels.last, started = await provider.startedModels.last
                    XCTAssertEqual(opened, expected)
                    XCTAssertEqual(started, expected)
                } else {
                    let snapshot = await engine.snapshot()
                    XCTAssertEqual(snapshot.state.agents.count, count)
                }
            }
        }
    }

    func testWorkerSubagentReturnsToParentAndCannotAddressUser() async throws {
        let (engine, provider) = try await setup()
        let lead = try await engine.delegate(.init(name: "Planning", prompt: "", role: .coordinator))
        do {
            _ = try await engine.delegate(.init(name: "Wrong", prompt: "test", role: .subagent, parentID: lead.id))
            XCTFail("Subcoordinators delegate to workers.")
        } catch {}
        let worker = try await engine.delegate(.init(name: "Branch", prompt: ""))
        let helper = try await engine.delegate(.init(name: "Proofread", prompt: "Review spelling", role: .subagent,
                                                     parentID: worker.id, model: .init(model: "test", effort: "low")))
        XCTAssertTrue(helper.path.hasPrefix(worker.path + "/"))
        XCTAssertEqual(helper.workspaceID, worker.workspaceID)
        try await eventually { await provider.turns.count == 1 }
        let tools = ProjectTools.definitions(for: helper).map(\.name)
        XCTAssertFalse(tools.contains("project_message_user"))
        let call = ToolCall(id: 10, threadID: "session-\(helper.id)", turnID: "turn-0",
                            name: "project_message_user", arguments: ["text": "Hidden"])
        await provider.emit(.tool(call))
        try await eventually { await provider.toolOutputs[10]?.hasPrefix("ERROR") == true }
        let main = try await engine.history("main")
        XCTAssertFalse(main.contains { $0.text == "Hidden" })
        try await provider.complete(helper.id, "No errors")
        try await eventually { await provider.turns.count == 2 }
        try await eventually { await provider.released.count == 1 }
        let turns = await provider.turns
        XCTAssertEqual(turns.last?.agent, worker.id)
        XCTAssertEqual(turns.last?.message.text, "No errors")
        let state = await engine.snapshot().state
        XCTAssertTrue(state.agents[helper.id]?.retired == true)
        XCTAssertNil(state.agents[helper.id]?.threadID)
        let messages = try await engine.history(helper.id)
        XCTAssertEqual(messages.last?.text, "No errors")
    }

    func testConductorDirectSubagentReportAndModelLabeledAnswer() async throws {
        let (engine, provider) = try await setup()
        var settings = ProjectSettings()
        settings.permissions.sandbox = .full
        try await engine.configure(settings)
        try await engine.submit("Get a second opinion.")
        try await eventually { await engine.snapshot().state.conductor.run?.turnID == "turn-0" }
        let call = ToolCall(id: 11, threadID: "session-main", turnID: "turn-0", name: "project_dispatch",
                            arguments: ["role": "subagent", "name": "Review", "prompt": "Check this",
                                        "model": "test", "effort": "low"])
        await provider.emit(.tool(call))
        try await eventually { await provider.turns.count == 2 }
        let first = await engine.snapshot()
        XCTAssertTrue(first.state.workspaces.isEmpty)
        XCTAssertTrue(first.tickets.isEmpty)
        let helper = try XCTUnwrap(first.state.agents.values.first { $0.role == .subagent })
        let config = try await engine.configuration(for: helper)
        XCTAssertTrue(helper.isConductorHelper)
        XCTAssertEqual(helper.parentID, "main")
        XCTAssertEqual(config.directory, engine.location.root)
        XCTAssertEqual(CodexProvider.openParams(config)["sandbox"], "read-only")
        var fresh = config
        fresh.agent.threadID = nil
        XCTAssertEqual(CodexProvider.openParams(fresh)["ephemeral"], true)
        XCTAssertTrue(config.tools.contains { $0.name == "project_message_user" })
        XCTAssertFalse(config.tools.contains { $0.name == "project_dispatch" })
        let thread = "session-" + helper.id
        await provider.emit(.rerouted(thread: thread, turn: "turn-1", model: "served-model"))
        await provider.emit(.tool(.init(id: 12, threadID: thread, turnID: "turn-1",
                                       name: "project_message_user", arguments: ["text": "I found a **gap**."])))
        try await eventually { await provider.toolOutputs[12]?.contains("Delivered") == true }
        let progress = try await engine.history("main")
        let report = try XCTUnwrap(progress.first { $0.kind == .report })
        XCTAssertEqual(report.text, "I found a **gap**.")
        XCTAssertEqual(report.producingModel, "served-model")
        XCTAssertEqual(report.linkedAgent, helper.id)
        XCTAssertEqual(report.detail, helper.path)
        let posts = try await engine.posts()
        XCTAssertTrue(posts.isEmpty)
        try await eventually { await provider.steers.count == 1 }
        let steers = await provider.steers
        XCTAssertEqual(steers.first?.message.origin, .reportContext)
        XCTAssertTrue(steers.first?.message.text.contains(report.text) == true)
        XCTAssertTrue(steers.first?.message.text.contains(helper.id) == true)
        let final = String(repeating: "Analysis\n", count: 3_600) + "End of full result"
        try await provider.complete(helper.id, final)
        try await eventually { await provider.steers.count == 2 }
        let all = try await engine.history("main")
        let summary = try XCTUnwrap(all.first { $0.kind == .result })
        XCTAssertEqual(summary.producingModel, "served-model")
        XCTAssertEqual(summary.text, final)
        let retired = await engine.snapshot().state.agents[helper.id]
        XCTAssertTrue(retired?.retired == true)
        let matches = try await engine.search("gap", agentID: "main")
        XCTAssertEqual(matches.map(\.id), [report.id])
    }

    func testCoordinatorReportsWithoutWakingMainAndIdenticalFinalIsNotDuplicated() async throws {
        let (engine, provider) = try await setup()
        let lead = try await engine.delegate(.init(name: "Reviewer", prompt: "Inspect", role: .coordinator))
        try await eventually { await engine.snapshot().state.agents[lead.id]?.run?.turnID != nil }
        let call = ToolCall(id: 13, threadID: "session-\(lead.id)", turnID: "turn-0", name: "project_message_user",
                            arguments: ["text": "Review complete."])
        await provider.emit(.tool(call))
        try await eventually { await provider.toolOutputs[13]?.contains("Delivered") == true }
        let status = await engine.snapshot().state.conductor
        XCTAssertNil(status.run)
        XCTAssertTrue(status.queue.isEmpty)
        XCTAssertTrue(status.hasUnread)
        try await provider.complete(lead.id, "Review complete.")
        try await eventually { await provider.turns.count == 2 }
        let turns = await provider.turns
        let context = await provider.receivedPrompts[turns[1].message.id]
        XCTAssertTrue(context?.contains("Already shown to the user") == true)
        XCTAssertEqual(context?.components(separatedBy: "Review complete.").count, 2)
        let entries = try await engine.history("main")
        XCTAssertEqual(entries.filter { $0.text == "Review complete." }.count, 1)
        XCTAssertEqual(entries.first { $0.kind == .report }?.producingModel, "test")
    }

    func testCLIIdentityBoardAndSteeringWithForgedSenderRejected() async throws {
        let (engine, provider) = try await setup()
        let worker = try await engine.delegate(.init(name: "Data", prompt: ""))
        let box = await engine.mailbox
        let env = box.environment(location: engine.location, agentID: worker.id)
        XCTAssertTrue(try ShellBoard.run(["agents"], environment: env).contains("/main"))
        XCTAssertFalse(try ShellBoard.run(["agents", "--local"], environment: env).contains("/main\t"))
        _ = try ShellBoard.run(["post", "--tag", "build", "-"], environment: env, stdin: { "line 1\nline 2" })
        try await eventually { try await engine.posts().count == 1 }
        let view = try ShellBoard.run(["board"], environment: env)
        XCTAssertTrue(view.contains(worker.path))
        XCTAssertTrue(view.contains("#build"))
        XCTAssertEqual(view.split(separator: "\n").count, 1)
        _ = try ShellBoard.run(["dm", "/main", "Run review"], environment: env)
        try await eventually { await provider.turns.first?.message.text == "Run review" }
        var forged = env
        forged["CONDUCTOR_AGENT"] = "main"
        _ = try ShellBoard.run(["post", "spoof"], environment: forged)
        await engine.consumeShell()
        let posts = try await engine.posts()
        XCTAssertEqual(posts.map(\.sender), [worker.path, worker.path])
        XCTAssertEqual(posts.last?.recipient, "/main")
    }

    func testApprovalRoutingLifecycleAndUnknownThreadDenial() async throws {
        let (engine, provider) = try await setup()
        try await engine.submit("Request access")
        try await eventually { await provider.turns.count == 1 }
        var params: JSONValue = ["threadId": "session-main", "turnId": "turn-0", "command": "git status"]
        let method = "item/commandExecution/requestApproval"
        let prompt = try XCTUnwrap(Approval(id: 18, method: method, params: params))
        await provider.emit(.approval(prompt))
        try await eventually { await engine.snapshot().approvals.first?.agentID == "main" }
        try await engine.respond(18, result: prompt.denial)
        let decision = await provider.decisions[18]
        XCTAssertEqual(decision, prompt.denial)
        params["threadId"] = "outside"
        let outside = try XCTUnwrap(Approval(id: 19, method: method, params: params))
        await provider.emit(.approval(outside))
        try await eventually { await provider.decisions[19] == outside.denial }
        await provider.emit(.approval(prompt))
        await provider.emit(.resolved(18))
        try await provider.complete("main")
        try await eventually { await engine.snapshot().state.conductor.run == nil }
        let snapshot = await engine.snapshot()
        XCTAssertTrue(snapshot.approvals.isEmpty)
    }

    func testFailurePreservesMessageAndDoesNotRetryUntilResumed() async throws {
        let (engine, provider) = try await setup()
        await provider.set(startFailure: true)
        try await engine.submit("Don't lose me")
        try await eventually { await engine.snapshot().state.conductor.failure != nil }
        let paused = await engine.snapshot().state
        XCTAssertEqual(paused.conductor.queue.first?.text, "Don't lose me")
        XCTAssertTrue(paused.conductor.paused)
        await provider.set(early: true)
        try await engine.control("main", .resume)
        try await eventually { await engine.snapshot().state.conductor.run == nil }
        try await Task.sleep(for: .milliseconds(50))
        let done = await engine.snapshot().state
        XCTAssertNil(done.conductor.run)
        XCTAssertEqual(done.queueCount, 0)
    }

    func testScheduledWorkCoalescesMissedRunsAndRespectsPause() async throws {
        let (engine, provider) = try await setup()
        await engine.setProjectPaused(true)
        let time = Date().addingTimeInterval(-300)
        try await engine.schedule(.init(title: "Check", prompt: "Report", nextRun: time, intervalMinutes: 1))
        await engine.tick()
        let before = await provider.turns.count
        XCTAssertEqual(before, 0)
        await engine.setProjectPaused(false)
        try await eventually { await provider.turns.count == 1 }
        let state = await engine.snapshot().state
        XCTAssertTrue(state.schedules[0].nextRun > Date())
        XCTAssertEqual(state.conductor.run?.message.origin, .schedule)
    }

    func testRecoveryHoldsUnfinishedTurnAndPersistsQueue() async throws {
        let fixture = try ProjectFixture()
        let provider = TestProvider()
        var engine: ProjectEngine? = try ProjectEngine(location: fixture.location, provider: { provider })
        await engine?.connect()
        try await engine?.submit("First")
        try await eventually { await engine?.snapshot().state.conductor.run?.turnID != nil }
        try await engine?.submit("Follow up", steer: false)
        await engine?.shutdown()
        let released = { [weak engine] in engine == nil }
        engine = nil
        try await eventually { released() }
        let resumed = TestProvider()
        let restored = try ProjectEngine(location: fixture.location, provider: { resumed })
        let state = await restored.snapshot().state
        XCTAssertTrue(state.conductor.paused)
        XCTAssertEqual(state.conductor.queue.map(\.origin), [.continuation, .user])
        XCTAssertNil(state.conductor.threadID)
        XCTAssertNil(state.conductor.toolsetVersion)
        XCTAssertNil(state.conductor.run)
        let history = try await restored.history("main")
        XCTAssertEqual(history.map(\.text), ["First", "Follow up"])
        await restored.connect()
        try await restored.control("main", .resume)
        try await eventually { await resumed.turns.count == 1 }
        let prompt = await resumed.receivedPrompts.values.first
        XCTAssertTrue(prompt?.contains("Continuation:\nResume your interrupted task.") == true)
        XCTAssertFalse(prompt?.contains("Internal turn.") == true)
        await restored.shutdown()
        withExtendedLifetime(fixture) {}
    }
}

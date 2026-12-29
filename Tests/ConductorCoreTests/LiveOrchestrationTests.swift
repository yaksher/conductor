import Foundation
import XCTest
@testable import ConductorCore

/// Opt-in account-backed test. No project files or prompt defaults from the
/// user's workspace are loaded. Both sessions live only for this test.
final class LiveOrchestrationTests: XCTestCase {
    func testLiveBatchAndSenderIdentity() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["CONDUCTOR_LIVE_BATCH"] == "1" else {
            throw XCTSkip("Set CONDUCTOR_LIVE_BATCH=1 for one read-only batch from an ephemeral helper.")
        }
        let fixture = try ProjectFixture()
        defer { withExtendedLifetime(fixture) {} }
        let engine = try ProjectEngine(location: fixture.location, provider: { CodexProvider(transport: liveCodexTransport()) })
        do {
            try await engine.control(Agent.mainID, .pause)
            await engine.connect()
            let stack = await engine.snapshot()
            let model = try XCTUnwrap(env["CONDUCTOR_TEST_MODEL"] ?? stack.models.first { $0.id.contains("luna") }?.id)
            var settings = ProjectSettings()
            settings.permissions.mode = .never
            try await engine.configure(settings)
            let ticket = "TICKET_" + UUID().uuidString.prefix(8)
            let post = "POST_" + UUID().uuidString.prefix(8)
            try await engine.saveTickets([.init(id: "verify", title: ticket)])
            try await engine.post(post)
            let helper = try await engine.delegate(.init(name: "Batch verification", prompt: """
                This is a disposable test. Use exactly ONE project_batch call with parallel true. Include two calls \
                in it, project_tasks with arguments {"action":"list"} and project_board with arguments {"action":"read"}. \
                Do not use other tools, files, shell or network. Reply with the ticket title, the board post text and \
                the sender path of this assignment, separated by spaces. No other text.
                """, role: .subagent, model: .init(model: model, effort: "low")))
            let deadline = ContinuousClock.now.advanced(by: .seconds(60))
            while ContinuousClock.now < deadline {
                let state = await engine.snapshot().state
                if let error = state.agents[helper.id]?.failure { throw ConductorError(error) }
                if state.agents[helper.id]?.retired == true { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            let entries = try await engine.history(helper.id)
            XCTAssertEqual(entries.filter { $0.kind == .tool }.map(\.text), ["Project batch · 2 calls in parallel"])
            let main = try await engine.history(Agent.mainID)
            let answer = try XCTUnwrap(main.first { $0.kind == .result })
            XCTAssertEqual(answer.author?.id, helper.id)
            XCTAssertTrue(answer.text.contains(ticket) && answer.text.contains(post) && answer.text.contains("/main"),
                          String(answer.text.prefix(180)))
            await engine.shutdown()
        } catch {
            await engine.shutdown()
            throw error
        }
    }

    func testLiveConductorHelperCanSpeakDirectly() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["CONDUCTOR_LIVE_HELPER"] == "1" else {
            throw XCTSkip("Set CONDUCTOR_LIVE_HELPER=1 for one live read-only subagent turn.")
        }
        let fixture = try ProjectFixture()
        defer { withExtendedLifetime(fixture) {} }
        let engine = try ProjectEngine(location: fixture.location, provider: { CodexProvider(transport: liveCodexTransport()) })
        do {
            try await engine.control(Agent.mainID, .pause)
            await engine.connect()
            let initial = await engine.snapshot()
            let option = env["CONDUCTOR_TEST_MODEL"] ?? initial.models.first { $0.id.contains("luna") }?.id
            let model = try XCTUnwrap(option)
            var settings = ProjectSettings()
            settings.permissions.mode = .never
            let marker = String(UUID().uuidString.prefix(8))
            settings.prompts = PromptLibrary()
            settings.prompts.add(.init(name: "Read-only", text: "In this test, the verification code is \(marker)."),
                                 to: [.subagent])
            try await engine.configure(settings)
            let helper = try await engine.delegate(.init(name: "Review", prompt: """
                Call project_message_user once with the text PROGRESS_ followed immediately by your verification \
                code. Then return only DONE_ followed immediately by the same code as your final answer. No other \
                tools or file access. This checks the local harness.
                """, role: .subagent, model: .init(model: model, effort: "low")))
            let deadline = ContinuousClock.now.advanced(by: .seconds(60))
            while ContinuousClock.now < deadline {
                let agent = await engine.snapshot().state.agents[helper.id]
                if let failure = agent?.failure { throw ConductorError(failure) }
                if agent?.retired == true { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            let rows = try await engine.history(Agent.mainID).filter { $0.kind == .report || $0.kind == .result }
            XCTAssertEqual(rows.map(\.text), ["PROGRESS_\(marker)", "DONE_\(marker)"])
            XCTAssertTrue(rows.allSatisfy { $0.producingModel == model && $0.linkedAgent == helper.id })
            let posts = try await engine.posts()
            XCTAssertTrue(posts.isEmpty)
            let final = await engine.snapshot().state
            XCTAssertTrue(final.workspaces.isEmpty)
            XCTAssertNil(final.conductor.run)
            XCTAssertEqual(final.conductor.queue.count, 1)
            await engine.shutdown()
        } catch {
            await engine.shutdown()
            throw error
        }
    }

    func testLiveDelegationAndPromptChange() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["CONDUCTOR_LIVE_PROJECT"] == "1" else {
            throw XCTSkip("Set CONDUCTOR_LIVE_PROJECT=1 to exercise a live conductor and worker.")
        }
        let fixture = try ProjectFixture()
        defer { withExtendedLifetime(fixture) {} }
        let client = CodexProvider(transport: liveCodexTransport())
        let engine = try ProjectEngine(location: fixture.location, provider: { client })
        do {
            await engine.connect()
            let initial = await engine.snapshot()
            XCTAssertEqual(initial.connection, .ready)
            let choice = env["CONDUCTOR_TEST_MODEL"] ?? initial.models.first { $0.id.contains("luna") }?.id
            let model = try XCTUnwrap(choice)
            var settings = ProjectSettings()
            settings.maxWorkers = 1
            settings.defaultWorker = .init(model: model, effort: "low")
            settings.permissions.mode = .never
            settings.permissions.sandbox = .readOnly
            settings.prompts = .init()
            let shared = InstructionPrompt(name: "Scope", text: """
            This is a finite integration test using a temporary local project. Use only the explicitly requested \
            project tools. Do not use shell, web, files, or any other tools. Keep your responses to just one line.
            """)
            settings.prompts.add(shared, to: [.conductor, .worker])
            var lead = InstructionPrompt(name: "Conductor", text: """
            On the first user request call project_tasks save to create a parent ticket id epic titled 'Test' and \
            a child ticket id sample titled 'Sample' with parent epic. Call project_dispatch exactly once with \
            role worker, ticket sample, name Checker, prompt 'Execute your verification instructions.' \
            Leave workspace, target, model and effort unset. End this turn with 'DISPATCHED'. When the worker result \
            arrives reply with 'RECEIVED' followed by the worker result. Do not dispatch any other work.
            """)
            settings.prompts.add(lead, to: [.conductor])
            let token = "VERIFIED_" + String(UUID().uuidString.prefix(8))
            settings.prompts.add(.init(name: "Worker", text: """
            Post the text \(token) to project_board using action post with tag test. End by returning only \(token).
            """), to: [.worker])
            try await engine.configure(settings)
            try await engine.selectModel(settings.defaultWorker, for: Agent.mainID)
            try await engine.submit("""
                Run the delegation check now in this disposable repository. Follow your conductor instructions for \
                project_tasks and project_dispatch, including the exact ticket IDs. Do not edit files, run commands \
                or use any other tools. If you didn't receive these instructions, report MISSING and stop.
                """)
            let first = try await waitForCompletion(engine)
            for agent in first.state.orderedAgents {
                let entries = try await engine.history(agent.id)
                print(agent.role, "events", entries.map { $0.kind.rawValue + ($0.failed ? "!" : "") })
                for entry in entries where entry.kind == .tool && entry.text.hasPrefix("Project ") {
                    print(entry.text, entry.detail?.prefix(500) ?? "")
                }
            }
            print("Ticket IDs", first.tickets.map(\.id))
            let next = "NEW_" + String(UUID().uuidString.prefix(8))
            lead.text = "For the next request return exactly \(next) and do nothing else."
            settings.prompts.update(lead)
            try await engine.configure(settings)
            try await engine.submit("Report your new verification code. If no code was provided, say MISSING. Do not call tools.")
            let second = try await waitForCompletion(engine)
            XCTAssertEqual(second.state.conductor.threadID, first.state.conductor.threadID)
            let answers = try await engine.history(Agent.mainID).filter { $0.kind == .assistant }
            XCTAssertEqual(answers.last?.text.trimmingCharacters(in: .whitespacesAndNewlines), next)
            let worker = try XCTUnwrap(first.state.agents.values.first { $0.role == .worker })
            XCTAssertEqual(first.state.workspaces.count, 1)
            let task = try XCTUnwrap(first.tickets.first { $0.id == "sample" })
            XCTAssertEqual(task.parentID, "epic")
            XCTAssertEqual(task.assignee, worker.id)
            XCTAssertEqual(task.status, .review)
            let posts = try await engine.posts()
            XCTAssertEqual(posts.last?.text, token)
            XCTAssertEqual(posts.last?.sender, worker.path)
            let transcript = try await engine.history(Agent.mainID)
            XCTAssertTrue(transcript.contains { $0.kind == .result && $0.text.contains(token) })
            XCTAssertTrue(transcript.contains { $0.kind == .assistant && $0.text.contains(token) })
            print("Verified local dispatch, a shared prompt, Git-backed child ticket, tagged board post, return to parent and new role prompt on the same thread.")
            await engine.shutdown()
        } catch {
            await engine.shutdown()
            throw error
        }
    }

    private func waitForCompletion(_ engine: ProjectEngine) async throws -> ProjectSnapshot {
        let end = ContinuousClock.now.advanced(by: .seconds(90))
        while ContinuousClock.now < end {
            let snapshot = await engine.snapshot()
            if let failure = snapshot.state.agents.values.compactMap(\.failure).first {
                throw ConductorError("Live test failed. " + failure)
            }
            if snapshot.state.agents.count > 2 || !snapshot.approvals.isEmpty {
                throw ConductorError("Unexpected extra delegation or approval in fixture.")
            }
            if snapshot.state.activeCount == 0 && snapshot.state.queueCount == 0 { return snapshot }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw ConductorError("The live integration check timed out.")
    }
}

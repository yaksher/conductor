import Foundation
import XCTest
@testable import ConductorCore

extension DispatcherTests {
    func testAudienceToolsRespectRolesAndKeepInternalMessagesOffBoard() async throws {
        func names(_ role: AgentRole, helper: Bool = false) -> Set<String> {
            Set(ProjectTools.definitions(role, conductorHelper: helper).map(\.name))
        }
        XCTAssertFalse(names(.conductor).contains("project_message_conductor"))
        XCTAssertTrue(names(.conductor).contains("project_message_user"))
        XCTAssertFalse(names(.subagent).contains("project_message_user"))
        XCTAssertTrue(names(.subagent, helper: true).contains("project_message_user"))
        for role in [AgentRole.worker, .coordinator, .subagent] {
            XCTAssertTrue(names(role).contains("project_message_conductor"))
        }

        let (engine, provider) = try await setup()
        let worker = try await engine.delegate(.init(name: "Checks", prompt: "Inspect"))
        try await eventually { await engine.snapshot().state.agents[worker.id]?.run?.turnID != nil }
        _ = try await tool(engine, worker.id, "project_message_conductor",
                           ["text": "Internal question", "sender": "/user"])
        try await eventually { await engine.snapshot().state.conductor.run?.turnID != nil }
        let main = await engine.snapshot().state.conductor
        XCTAssertFalse(main.hasUnread)
        XCTAssertEqual(main.run?.message.author?.id, worker.id)
        XCTAssertEqual(main.run?.isForUser, false)
        let prompt = await provider.receivedPrompts[try XCTUnwrap(main.run?.message.id)]
        XCTAssertTrue(prompt?.contains("Internal message to conductor from " + worker.path) == true)
        _ = try await tool(engine, "main", "project_message_user", ["text": "Please choose a release."])
        try await provider.complete("main", "Internal response")
        try await eventually { await engine.snapshot().state.conductor.run == nil }
        let rows = try await engine.history("main")
        XCTAssertEqual(rows.first(where: \.isConductorMessage)?.text, "Internal question")
        let visible = try await engine.history("main", forUserOnly: true)
        XCTAssertEqual(visible.map(\.text), ["Please choose a release."])
        XCTAssertEqual(visible.first?.author?.id, Agent.mainID)
        let steers = await provider.steers
        XCTAssertTrue(steers.isEmpty)
        let posts = try await engine.posts()
        XCTAssertTrue(posts.isEmpty)
        _ = try await tool(engine, worker.id, "project_board",
                           ["action": "dm", "target": "/main", "text": "Public question"])
        let publicPosts = try await engine.posts()
        XCTAssertEqual(publicPosts.map(\.text), ["Public question"])
        let latest = try await engine.history("main").last
        XCTAssertEqual(latest?.isConductorMessage, false)
        XCTAssertEqual(latest?.isForUser, false)
    }

    func testAudienceWorkerReportSteersOnceWithoutPromotingInternalTurn() async throws {
        let (engine, provider) = try await setup()
        let worker = try await engine.delegate(.init(name: "Build", prompt: "Inspect"))
        try await eventually { await engine.snapshot().state.agents[worker.id]?.run?.turnID != nil }
        _ = try await tool(engine, worker.id, "project_message_conductor", ["text": "Check results"])
        try await eventually { await engine.snapshot().state.conductor.run?.turnID != nil }
        _ = try await tool(engine, worker.id, "project_message_user", ["text": "Build successful."])
        try await eventually { await engine.snapshot().state.conductor.deliveredReport != nil }
        let steers = await provider.steers
        XCTAssertEqual(steers.map(\.message.origin), [.reportContext])
        XCTAssertTrue(steers[0].message.text.contains(worker.path))
        let state = await engine.snapshot().state.conductor
        XCTAssertEqual(state.run?.isForUser, false)
        try await provider.complete("main", "Further coordination")
        try await eventually { await engine.snapshot().state.conductor.run == nil }
        try await engine.submit("Follow-up")
        try await eventually { await provider.turns.count == 3 }
        let turns = await provider.turns
        let prompt = await provider.receivedPrompts[turns[2].message.id]
        XCTAssertFalse(try XCTUnwrap(prompt).contains("Build successful."))
        let visible = try await engine.history("main", forUserOnly: true)
        XCTAssertEqual(visible.map(\.text), ["Build successful.", "Follow-up"])
        XCTAssertEqual(visible.first?.author?.id, worker.id)
        XCTAssertEqual(visible.first?.producingModel, "test")
        let posts = try await engine.posts()
        XCTAssertTrue(posts.isEmpty)
    }

    func testAudienceRejectedReportUsesNextNaturalTurnExactlyOnce() async throws {
        let (engine, provider) = try await setup()
        let lead = try await engine.delegate(.init(name: "Lead", prompt: "Inspect", role: .coordinator))
        try await eventually { await engine.snapshot().state.agents[lead.id]?.run?.turnID != nil }
        try await engine.submit("Initial request")
        try await eventually { await engine.snapshot().state.conductor.run?.turnID != nil }
        await provider.set(steerFailure: true)
        _ = try await tool(engine, lead.id, "project_message_user", ["text": "Check artifact."])
        try await eventually { await engine.snapshot().state.conductor.run == nil }
        let idle = await engine.snapshot().state.conductor
        XCTAssertTrue(idle.queue.isEmpty)
        XCTAssertTrue(idle.hasPendingReports)
        let count = await provider.turns.count
        XCTAssertEqual(count, 2)
        await provider.set()
        try await engine.submit("Continue")
        try await eventually { await engine.snapshot().state.conductor.deliveredReport != nil }
        let turns = await provider.turns
        let prompt = await provider.receivedPrompts[turns[2].message.id]
        XCTAssertEqual(prompt?.components(separatedBy: "Check artifact.").count, 2)
        let rows = try await engine.history("main", forUserOnly: true)
        XCTAssertEqual(rows.filter { $0.kind == .report }.count, 1)
        let saved = try ProjectJournal(storage: engine.location.storage, readOnly: true).load()
        XCTAssertFalse(saved.conductor.hasPendingReports)
    }

    func testAudienceUserSteeringOnlyPromotesAfterAcceptanceAndSurvivesContinuation() async throws {
        for rejected in [true, false] {
            let (engine, provider) = try await setup()
            try await engine.enqueue(.init("Peer result", origin: .result, from: "peer"), to: "main")
            try await eventually { await engine.snapshot().state.conductor.run?.turnID != nil }
            await provider.set(steerFailure: rejected)
            await provider.answerDuringNextSteer("Racing answer")
            try await engine.submit("User question")
            try await eventually { await engine.snapshot().state.conductor.run?.isForUser == true }
            let state = await engine.snapshot().state.conductor
            let run = try XCTUnwrap(state.run)
            XCTAssertEqual(run.message.origin, rejected ? .user : .result)
            XCTAssertTrue(ProjectEngine.continuation(run).isForUser)
            let visible = try await engine.history("main", forUserOnly: true)
            XCTAssertEqual(visible.map(\.text), rejected ? ["User question"] : ["User question", "Racing answer"])
            let all = try await engine.history("main")
            XCTAssertEqual(all.filter { $0.text == "Racing answer" }.count, 1)
        }
    }

    func testAudienceUserRequestKeepsAnswerThroughPeerSteerAndHidesToolTraffic() async throws {
        let (engine, provider) = try await setup()
        try await engine.submit("Inspect changes")
        try await eventually { await engine.snapshot().state.conductor.run?.turnID != nil }
        let worker = try await engine.delegate(.init(name: "Review", prompt: ""))
        _ = try await engine.sendPost("Check paths", tags: [], from: worker.id, recipient: "main")
        try await eventually { await provider.steers.count == 1 }
        for kind in [TranscriptItem.Kind.tool, .command, .update, .problem] {
            await provider.emit(.item(thread: "session-main", item: .init(agentID: "", turnID: "turn-0",
                                                                          kind: kind, text: kind.rawValue)))
        }
        try await provider.complete("main", "Inspected")
        try await eventually { await engine.snapshot().state.conductor.run == nil }
        let rows = try await engine.history("main", forUserOnly: true)
        XCTAssertEqual(rows.map(\.text), ["Inspect changes", "problem", "Inspected"])

        try await engine.post("Question", recipient: "main")
        try await eventually { await engine.snapshot().state.conductor.run?.turnID != nil }
        _ = try await tool(engine, "main", "project_message_user", ["text": "Just once"])
        try await provider.complete("main", "Just once")
        try await eventually { await engine.snapshot().state.conductor.run == nil }
        let next = try await engine.history("main", forUserOnly: true)
        XCTAssertEqual(next.suffix(2).map(\.text), ["Question", "Just once"])
        XCTAssertEqual(next.filter { $0.text == "Just once" }.count, 1)
    }

    func testAudiencePendingReportsRespectFreshSessionAndStartAcknowledgement() async throws {
        let (engine, provider) = try await setup()
        try await engine.submit("First session")
        try await eventually { await engine.snapshot().state.conductor.run?.turnID != nil }
        try await provider.complete("main")
        try await eventually { await engine.snapshot().state.conductor.canStartFreshSession }
        let lead = try await engine.delegate(.init(name: "Lead", prompt: "Inspect", role: .coordinator))
        try await eventually { await engine.snapshot().state.agents[lead.id]?.run?.turnID != nil }
        _ = try await tool(engine, lead.id, "project_message_user", ["text": "Earlier session"])
        try await engine.startFreshSession("main", replacing: "session-main")
        for i in 0..<10 {
            _ = try await tool(engine, lead.id, "project_message_user", ["text": .string("New report #\(i).")])
        }
        await provider.set(startFailure: true)
        try await engine.submit("Question")
        try await eventually { await engine.snapshot().state.conductor.failure != nil }
        let failed = await engine.snapshot().state.conductor
        XCTAssertTrue(failed.hasPendingReports)
        XCTAssertNil(failed.deliveredReport)
        await provider.set()
        try await engine.control("main", .resume)
        try await eventually { await !engine.snapshot().state.conductor.hasPendingReports }
        let turns = await provider.turns
        XCTAssertEqual(turns.count, 3)
        let inputs = await provider.receivedPrompts.values.joined(separator: "\n")
        XCTAssertFalse(inputs.contains("Earlier session"))
        for i in 0..<10 {
            XCTAssertEqual(inputs.components(separatedBy: "New report #\(i).").count, 2)
        }
    }

    func testAudienceJournalLegacyFallbackSparsePagesAndScopedSearch() throws {
        let fixture = try ProjectFixture()
        defer { withExtendedLifetime(fixture) {} }
        let journal = try ProjectJournal(storage: fixture.location.storage)
        try journal.transaction {
            for kind in [TranscriptItem.Kind.user, .assistant, .report, .problem, .result, .tool, .update] {
                try journal.put(.init(agentID: "main", kind: kind, text: "match " + kind.rawValue))
            }
            for i in 0..<100 {
                var item = TranscriptItem(agentID: "main", kind: .assistant, text: "match internal \(i)")
                item.audience = .coordination
                try journal.put(item)
            }
            try journal.put(.init(agentID: "worker", kind: .tool, text: "match worker"))
        }
        let reader = try ProjectJournal(storage: fixture.location.storage, readOnly: true)
        let recent = try reader.history("main", limit: 2, forUserOnly: true)
        XCTAssertEqual(recent.map(\.kind), [.report, .problem])
        let earlier = try reader.history("main", before: recent[0].sequence, limit: 2, forUserOnly: true)
        XCTAssertEqual(earlier.map(\.kind), [.user, .assistant])
        XCTAssertTrue((earlier + recent).allSatisfy { $0.audience == nil && $0.isForUser })
        let matches = try reader.search("match", limit: 3, forUserOnly: true)
        XCTAssertEqual(matches.map(\.text), ["match worker", "match problem", "match report"])
        XCTAssertEqual(try reader.search("match", agentID: "main", forUserOnly: true).count, 4)
        XCTAssertEqual(try reader.history("main", limit: 200).count, 107)
    }
}

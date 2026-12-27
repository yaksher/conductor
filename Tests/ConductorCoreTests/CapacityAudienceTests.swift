import Foundation
import XCTest
@testable import ConductorCore

extension DispatcherTests {
    private func setupLuna() async throws -> (ProjectEngine, TestProvider) {
        let fixture = try ProjectFixture()
        let provider = TestProvider()
        await provider.setModels([.init(id: CapacityMonitor.model, name: "Luna", efforts: ["low"])])
        let engine = try ProjectEngine(location: fixture.location, sideChatReply: { _ in "Review tickets" }, provider: { provider })
        addTeardownBlock { await engine.shutdown(); withExtendedLifetime(fixture) {} }
        await engine.shortenCapacityDelay()
        await engine.connect()
        return (engine, provider)
    }

    private func capacityWake() async throws -> (ProjectEngine, TestProvider, String) {
        let (engine, provider) = try await setupLuna()
        try await engine.saveTickets([Ticket(id: "ready", title: "Ready to assign")])
        try await eventually { await engine.snapshot().state.conductor.run?.turnID != nil }
        let main = await engine.snapshot().state.conductor
        let run = try XCTUnwrap(main.run)
        XCTAssertEqual(run.message.origin, .capacity)
        XCTAssertFalse(run.isForUser)
        XCTAssertFalse(main.hasUnread)
        return (engine, provider, try XCTUnwrap(run.turnID))
    }

    private func checkAudiences(_ engine: ProjectEngine, forYou: [String], fullStream: [String],
                                file: StaticString = #filePath, line: UInt = #line) async throws {
        let visible = try await engine.history(Agent.mainID, forUserOnly: true)
        let all = try await engine.history(Agent.mainID)
        XCTAssertEqual(visible.map(\.text), forYou, file: file, line: line)
        // The phone omits local dispatch and interruption notices in both views.
        XCTAssertEqual(all.filter { $0.kind != .notice }.map(\.text), fullStream, file: file, line: line)
        let phone = MobileControlSession(engine: engine)
        for audience: MobileRequest.Audience? in [nil, .forYou, .fullStream] {
            let request = MobileRequest(id: UUID().uuidString, action: .history, agentID: Agent.mainID, audience: audience)
            let data = await phone.handle(try JSONEncoder().encode(request))
            let reply = try JSONDecoder().decode(MobileResponse.self, from: data)
            XCTAssertTrue(reply.ok, reply.error ?? "Phone history failed", file: file, line: line)
            XCTAssertEqual(reply.history?.map(\.text), audience == .fullStream ? fullStream : forYou,
                           "Phone audience \(audience?.rawValue ?? "default")", file: file, line: line)
        }
    }

    func testCapacityAudienceWakeAndOrdinaryAnswerStayInternal() async throws {
        let (engine, provider, _) = try await capacityWake()
        let wakeRows = try await engine.history(Agent.mainID)
        XCTAssertTrue(wakeRows.isEmpty)
        try await checkAudiences(engine, forYou: [], fullStream: [])
        try await provider.complete(Agent.mainID, "Internal scheduling decision")
        try await eventually { await engine.snapshot().state.conductor.run == nil }
        try await checkAudiences(engine, forYou: [], fullStream: ["Internal scheduling decision"])
        let main = await engine.snapshot().state.conductor
        XCTAssertFalse(main.hasUnread)
    }

    func testCapacityAudienceOnlyAcceptedUserSteerPromotesRacingAnswer() async throws {
        for rejected in [false, true] {
            let (engine, provider, capacityTurn) = try await capacityWake()
            let thread = await engine.snapshot().state.conductor.threadID
            await provider.emit(.item(thread: try XCTUnwrap(thread), item: .init(
                agentID: "", turnID: capacityTurn, kind: .assistant, text: "Before steering")))
            try await eventually { try await engine.history(Agent.mainID).last?.text == "Before steering" }
            await provider.set(steerFailure: rejected)
            await provider.answerDuringNextSteer("Racing answer")
            try await engine.submit("User question")
            try await eventually {
                let run = await engine.snapshot().state.conductor.run
                return run?.turnID != nil && run?.isForUser == true && run?.steering == nil
            }
            let main = await engine.snapshot().state.conductor
            let run = try XCTUnwrap(main.run)
            XCTAssertEqual(run.turnID == capacityTurn, !rejected)
            XCTAssertEqual(run.message.origin, .user)
            let steers = await provider.steers
            XCTAssertEqual(steers.map(\.turn), [capacityTurn])
            XCTAssertEqual(run.message.id, steers.first?.message.id)
            let turns = await provider.turns
            XCTAssertEqual(turns.map(\.message.origin), rejected ? [.capacity, .user] : [.capacity])
            try await provider.complete(Agent.mainID, "User answer")
            try await eventually { await engine.snapshot().state.conductor.run == nil }
            let answers = ["User question", "Racing answer", "User answer"]
            try await checkAudiences(engine, forYou: rejected ? ["User question", "User answer"] : answers,
                                     fullStream: ["Before steering"] + answers)
        }
    }

    func testCapacityAudienceReportAcknowledgementDoesNotCreateAContinuation() async throws {
        let (engine, provider, turn) = try await capacityWake()
        let lead = try await engine.delegate(.init(name: "Lead", prompt: "Review", role: .coordinator))
        try await eventually { await engine.snapshot().state.agents[lead.id]?.run?.turnID != nil }
        _ = try await tool(engine, lead.id, "project_message_user", ["text": "Peer report"])
        try await eventually { await engine.snapshot().state.conductor.deliveredReport != nil }
        let main = await engine.snapshot().state.conductor
        XCTAssertEqual(main.run?.message.origin, .capacity)
        XCTAssertEqual(main.run?.isForUser, false)
        let steers = await provider.steers
        XCTAssertEqual(steers.map(\.message.origin), [.reportContext])
        XCTAssertEqual(steers.first?.turn, turn)
        try await checkAudiences(engine, forYou: ["Peer report"], fullStream: ["Peer report"])

        try await engine.control(Agent.mainID, .pause)
        try await eventually { await engine.snapshot().state.conductor.run == nil }
        let paused = await engine.snapshot().state.conductor
        XCTAssertTrue(paused.queue.isEmpty)
        XCTAssertFalse(paused.hasPendingReports)
        try await engine.control(Agent.mainID, .resume)
        let pending = await engine.capacity.timer
        XCTAssertNotNil(pending, "Resuming starts a fresh idle period")
        try await engine.submit("Next question")
        try await eventually { await engine.snapshot().state.conductor.run?.turnID != nil }
        let turns = await provider.turns.filter { $0.agent == Agent.mainID }
        XCTAssertEqual(turns.map(\.message.origin), [.capacity, .user])
        let next = try XCTUnwrap(turns.last)
        let input = await provider.receivedPrompts[next.message.id]
        let prompt = try XCTUnwrap(input)
        XCTAssertTrue(prompt.contains("Next question"))
        XCTAssertFalse(prompt.contains("Peer report") || prompt.contains("Running workers:"))
        let after = await provider.steers
        XCTAssertEqual(after.count, 1)
    }

    func testCapacityAudienceInterruptedUserSteerResumesOnlyTheQuestion() async throws {
        let (engine, provider, _) = try await capacityWake()
        try await engine.submit("Review only")
        try await eventually { await engine.snapshot().state.conductor.run?.message.origin == .user }
        try await engine.control(Agent.mainID, .pause)
        try await eventually { await engine.snapshot().state.conductor.run == nil }
        let paused = await engine.snapshot().state.conductor
        XCTAssertEqual(paused.queue.map(\.origin), [.continuation])
        XCTAssertEqual(paused.queue.first?.isForUser, true)
        try await engine.control(Agent.mainID, .resume)
        try await eventually { await engine.snapshot().state.conductor.run?.turnID != nil }
        let turns = await provider.turns
        XCTAssertEqual(turns.map(\.message.origin), [.capacity, .continuation])
        let retry = try XCTUnwrap(turns.last?.message)
        XCTAssertTrue(retry.text.contains("Review only"))
        XCTAssertFalse(retry.text.contains("Running workers:"))
        try await provider.complete(Agent.mainID, "Review complete")
        try await eventually { await engine.snapshot().state.conductor.run == nil }
        let exchange = ["Review only", "Review complete"]
        try await checkAudiences(engine, forYou: exchange, fullStream: exchange)
    }
}

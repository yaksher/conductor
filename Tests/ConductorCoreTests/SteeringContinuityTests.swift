import XCTest
@testable import ConductorCore

private extension ProjectEngine {
    // Run in one actor slice so delivery cannot start partway through the burst.
    func reportBurst(from id: String, userAfterFirst: Bool = false, complete: Bool = false) throws {
        let sender = try XCTUnwrap(state.agents[id])
        let turn = try XCTUnwrap(sender.run?.turnID)
        for i in 0..<8 {
            try messageUser("Progress [\(i)]", from: sender, turn: turn)
            if i == 0 && userAfterFirst { try submit("Change direction") }
        }
        if complete { finish(Agent.mainID, .success) }
    }
}

extension DispatcherTests {
    private func activePair() async throws -> (ProjectEngine, TestProvider, String) {
        let (engine, provider) = try await setup()
        try await engine.submit("Start")
        let worker = try await engine.delegate(.init(name: "Inspect", prompt: "Review"))
        try await eventually {
            let state = await engine.snapshot().state
            return state.conductor.run?.turnID != nil && state.agents[worker.id]?.run?.turnID != nil
        }
        return (engine, provider, worker.id)
    }

    func testSteeringContinuityBurstUsesOneReportPage() async throws {
        let (engine, provider, id) = try await activePair()
        try await engine.reportBurst(from: id)
        try await eventually { await !engine.snapshot().state.conductor.hasPendingReports }
        let steers = await provider.steers
        XCTAssertEqual(steers.map(\.message.origin), [.reportContext])
        XCTAssertEqual(steers.flatMap { $0.message.text.components(separatedBy: "\n") }.filter {
            $0.hasPrefix("Progress")
        }, (0..<8).map { "Progress [\($0)]" })
    }

    func testSteeringContinuityBurstPreservesUserPositionAndOtherTurn() async throws {
        let (engine, provider, id) = try await activePair()
        let before = await engine.snapshot().state
        try await engine.reportBurst(from: id, userAfterFirst: true)
        try await eventually { await !engine.snapshot().state.conductor.hasPendingReports }
        let steers = await provider.steers
        XCTAssertEqual(steers.map(\.message.origin), [.reportContext, .user, .reportContext])
        XCTAssertTrue(steers.allSatisfy { $0.turn == before.conductor.run?.turnID })
        XCTAssertTrue(steers.first?.message.text.hasSuffix("Progress [0]") == true)
        let after = await engine.snapshot().state
        XCTAssertEqual(after.agents[id]?.run?.turnID, before.agents[id]?.run?.turnID)
        let interrupted = await provider.interrupted
        XCTAssertTrue(interrupted.isEmpty)
    }

    func testSteeringContinuityCompletionBeforeDeliveryCarriesReportsToNextStart() async throws {
        let (engine, provider, id) = try await activePair()
        try await engine.reportBurst(from: id, complete: true)
        try await eventually { await engine.snapshot().state.conductor.run == nil }
        let idle = await engine.snapshot().state.conductor
        XCTAssertTrue(idle.hasPendingReports)
        XCTAssertTrue(idle.queue.isEmpty)
        try await engine.submit("Continue")
        try await eventually { await !engine.snapshot().state.conductor.hasPendingReports }
        let turns = await provider.turns
        XCTAssertEqual(turns.count, 3)
        let prompt = await provider.receivedPrompts[try XCTUnwrap(turns.last?.message.id)]
        for i in 0..<8 {
            XCTAssertEqual(prompt?.components(separatedBy: "Progress [\(i)]").count, 2)
        }
        let steers = await provider.steers
        XCTAssertTrue(steers.isEmpty)
    }
}

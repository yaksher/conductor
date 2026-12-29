import Foundation
import XCTest
@testable import ConductorCore

final class ManagedDeliveryTests: XCTestCase {
    private enum Fault: Sendable { case start, steer, rejection, unexpectedReply, disconnect }

    private actor Provider: InferenceProvider {
        let fault: Fault
        let base = TestProvider()
        nonisolated var events: AsyncStream<ProviderEvent> { base.events }

        init(_ fault: Fault) { self.fault = fault }

        func start(thread: String, message: DispatchMessage, prompt: String, config: ThreadConfiguration) async throws -> String {
            if config.agent.name == "Target" {
                switch fault {
                case .rejection: throw CodexTransportError.rpc(code: -1, message: "Rejected input", data: .null)
                case .disconnect: throw CodexTransportError.disconnected("Lost provider")
                default: break
                }
            }
            let turn = try await base.start(thread: thread, message: message, prompt: prompt, config: config)
            if config.agent.name == "Target", fault == .start { throw UnconfirmedDelivery() }
            return turn
        }

        func steer(thread: String, turn: String, message: DispatchMessage, prompt: String) async throws {
            try await base.steer(thread: thread, turn: turn, message: message, prompt: prompt)
            if fault == .steer, message.text == "Uncertain steer" { throw UnconfirmedDelivery() }
        }

        func connect() async throws {}
        func account() async throws -> AccountSummary? { try await base.account() }
        func limits() async throws -> LimitReport { try await base.limits() }
        func dailyUsage() async throws -> [DailyTokens]? { nil }
        func models() async throws -> [ModelOption] { try await base.models() }
        func login() async throws -> URL { throw CancellationError() }
        func cancelLogin() async throws {}
        func open(_ config: ThreadConfiguration) async throws -> ThreadSession { try await base.open(config) }
        func interrupt(thread: String, turn: String) async throws { try await base.interrupt(thread: thread, turn: turn) }
        func respond(_ request: JSONValue, result: JSONValue) async throws {}
        func finish(_ call: ToolCall, text: String, success: Bool) async throws {}
        func suspend(thread: String) async { await base.suspend(thread: thread) }
        func release(thread: String) async { await base.release(thread: thread) }
        func stop() async { await base.stop() }
    }

    private func exercise(_ fault: Fault) async throws {
        let fixture = try ProjectFixture()
        let provider = Provider(fault)
        let service = ManagementProviders { provider }
        let router = HostProviderRouter(local: TestProvider()) { input in
            let request = try DaemonRPC.decode(ProviderRequest.self, from: DaemonRPC.encode(input))
            let reply = try await service.call(request)
            if fault == .unexpectedReply, case .start(_, _, _, let config) = request.operation,
               config.agent.name == "Target" { return .ok }
            return try DaemonRPC.decode(ProviderReply.self, from: DaemonRPC.encode(reply))
        }
        let engine = try ProjectEngine(location: fixture.location, provider: { router })
        addTeardownBlock {
            await engine.shutdown()
            await service.stop()
            withExtendedLifetime(fixture) {}
        }
        await engine.connect()
        let peer = try await engine.delegate(.init(name: "Peer", prompt: "Keep working"))
        try await eventually { await engine.snapshot().state.agents[peer.id]?.run?.turnID != nil }
        let original = await engine.snapshot().state.agents[peer.id]?.run?.turnID
        let target = try await engine.delegate(.init(name: "Target", prompt: "Check"))
        if fault == .steer {
            try await eventually { await engine.snapshot().state.agents[target.id]?.run?.turnID != nil }
            try await engine.submit("Uncertain steer", to: target.id)
        }
        try await eventually { await engine.snapshot().state.agents[target.id]?.paused == true }
        let agents = await engine.snapshot().state.agents
        let failed = try XCTUnwrap(agents[target.id])
        XCTAssertNil(failed.run)
        if fault == .rejection {
            XCTAssertTrue(failed.failure?.contains("Rejected input") == true)
            XCTAssertFalse(failed.queue.isEmpty)
        } else {
            XCTAssertEqual(failed.failure, UnconfirmedDelivery().localizedDescription)
            XCTAssertTrue(failed.queue.isEmpty)
            XCTAssertNil(failed.assignment)
        }
        if fault == .disconnect || fault == .unexpectedReply {
            try await eventually { await engine.snapshot().state.agents[peer.id]?.paused == true }
            let paused = await engine.snapshot().state.agents[peer.id]
            XCTAssertEqual(paused?.failure, UnconfirmedDelivery().localizedDescription)
            XCTAssertNil(paused?.run)
            return
        }
        XCTAssertEqual(agents[peer.id]?.run?.turnID, original)
        if fault != .rejection { try await engine.control(target.id, .resume) }
        try await engine.submit("Continue", to: peer.id)
        try await eventually { await provider.base.steers.contains { $0.turn == original && $0.message.text == "Continue" } }
        let starts = await provider.base.turns.filter { $0.agent == target.id }
        let steers = await provider.base.steers.filter { $0.message.text == "Uncertain steer" }
        XCTAssertEqual(starts.count, fault == .rejection ? 0 : 1)
        XCTAssertEqual(steers.count, fault == .steer ? 1 : 0)
    }

    func testUnconfirmedStartIsScoped() async throws { try await exercise(.start) }
    func testUnconfirmedSteerIsScoped() async throws { try await exercise(.steer) }
    func testRPCRejectionRetainsInput() async throws { try await exercise(.rejection) }
    func testUnexpectedReplyRetiresGeneration() async throws { try await exercise(.unexpectedReply) }
    func testDisconnectRetiresGeneration() async throws { try await exercise(.disconnect) }
}

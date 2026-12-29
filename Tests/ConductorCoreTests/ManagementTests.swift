import Foundation
import XCTest
@testable import ConductorCore

final class ManagementTests: XCTestCase {
    /// Use real dispatcher and RPC serialization in both directions, replacing
    /// only the app-servers and local socket with in-memory test doubles.
    private enum LostReply: Sendable { case start, steer }

    private func setup(losing: LostReply? = nil) async throws -> (ProjectEngine, TestProvider, TestProvider) {
        let fixture = try ProjectFixture()
        let main = TestProvider()
        let delegated = TestProvider()
        let service = ManagementProviders { delegated }
        let router = HostProviderRouter(local: main) { input in
            let request = try DaemonRPC.decode(ProviderRequest.self, from: DaemonRPC.encode(input))
            let reply = try await service.call(request)
            switch (losing, request.operation) {
            case (.start?, .start):
                throw DaemonTransportError.disconnected
            case (.steer?, .steer):
                // The turn can end while the host waits for a steer reply.
                if let agent = await delegated.turns.first?.agent { try await delegated.complete(agent) }
                try await Task.sleep(for: .milliseconds(25))
                return try DaemonRPC.decode(ProviderReply.self, from: Data("bad reply".utf8))
            default: break
            }
            return try DaemonRPC.decode(ProviderReply.self, from: DaemonRPC.encode(reply))
        }
        let engine = try ProjectEngine(location: fixture.location, provider: { router })
        addTeardownBlock {
            await engine.shutdown()
            await service.stop()
            withExtendedLifetime(fixture) {}
        }
        await engine.connect()
        return (engine, main, delegated)
    }

    func testParkedCoordinatorSwitchesModelThroughManagement() async throws {
        let (engine, main, delegated) = try await setup()
        await main.setModels([.init(id: "test", name: "Test", efforts: [], isDefault: true),
                              .init(id: "other", name: "Other", efforts: [])])
        try await engine.refreshAccount()
        let lead = try await engine.delegate(.init(name: "Lead", prompt: "Plan", role: .coordinator))
        try await eventually { await delegated.turns.count == 1 }
        try await delegated.complete(lead.id, "Prior plan")
        try await eventually { await delegated.suspended.count == 1 }
        try await engine.selectModel(.init(model: "other"), for: lead.id)
        try await engine.submit("Continue", to: lead.id)
        try await eventually { await delegated.turns.count == 2 }
        let turns = await delegated.turns
        let released = await delegated.released
        let last = await delegated.startedModels.last
        let prompt = await delegated.receivedPrompts[turns[1].message.id]
        XCTAssertEqual(released, [turns[0].thread])
        XCTAssertNotEqual(turns[0].thread, turns[1].thread)
        XCTAssertEqual(last?.model, "other")
        XCTAssertTrue(prompt?.contains("Prior plan") == true)
    }

    func testNestedResultsCoordinatorResumeAndInterrupt() async throws {
        let (engine, main, delegated) = try await setup()
        try await engine.submit("Plan")
        let lead = try await engine.delegate(.init(name: "Lead", prompt: "Oversee", role: .coordinator))
        let worker = try await engine.delegate(.init(name: "Worker", prompt: "Check", parentID: lead.id))
        let helper = try await engine.delegate(.init(name: "Helper", prompt: "Investigate",
                                                      role: .subagent, parentID: worker.id))
        try await eventually { await delegated.turns.count == 3 }
        try await eventually { await main.turns.count == 1 }
        let mainIDs = await main.turns.map(\.agent)
        let otherIDs = await delegated.turns.map(\.agent)
        XCTAssertEqual(mainIDs, [Agent.mainID])
        XCTAssertEqual(Set(otherIDs), [lead.id, worker.id, helper.id])

        try await delegated.complete(lead.id, "Waiting")
        try await eventually { await delegated.suspended == ["session-" + lead.id] }
        try await delegated.complete(helper.id, "Found the cause")
        try await eventually { await delegated.released == ["session-" + helper.id] }
        try await eventually { await delegated.steers.last?.message.text.contains("Found the cause") == true }
        try await delegated.complete(worker.id, "Verified")
        try await eventually { await delegated.turns.count == 4 }
        let resumed = await delegated.turns.last
        XCTAssertEqual(resumed?.agent, lead.id)
        XCTAssertEqual(resumed?.thread, "session-" + lead.id)
        XCTAssertTrue(resumed?.message.text.contains("Verified") == true)
        try await engine.control(lead.id, .stop)
        try await eventually { await delegated.interrupted.first == resumed?.turn }
        let interrupts = await main.interrupted
        XCTAssertTrue(interrupts.isEmpty)
    }

    func testCollidingRequestIDsAndCrossProviderCallbacks() async throws {
        let (engine, main, delegated) = try await setup()
        try await engine.submit("Plan")
        let worker = try await engine.delegate(.init(name: "Worker", prompt: "Check"))
        try await eventually { await engine.snapshot().state.conductor.run?.turnID != nil }
        try await eventually { await engine.snapshot().state.agents[worker.id]?.run?.turnID != nil }

        func approval(_ agent: String, _ id: JSONValue) throws -> Approval {
            try XCTUnwrap(Approval(id: id, method: Approval.Kind.command.rawValue, params: [
                "threadId": .string("session-" + agent), "turnId": "turn-0", "command": "git status"
            ]))
        }
        let host = try approval(Agent.mainID, 7)
        let remote = try approval(worker.id, 7)
        await main.emit(.approval(host))
        await delegated.emit(.approval(remote))
        await delegated.emit(.approval(try approval(worker.id, "7")))
        try await eventually { await engine.snapshot().approvals.count == 3 }
        let approvals = await engine.snapshot().approvals
        XCTAssertEqual(Set(approvals.map(\.id)).count, 3)
        await delegated.emit(.resolved("7"))
        try await eventually { await engine.snapshot().approvals.count == 2 }
        let active = await engine.snapshot().approvals
        let workerRequest = try XCTUnwrap(active.first { $0.agentID == worker.id })
        let mainRequest = try XCTUnwrap(active.first { $0.agentID == Agent.mainID })
        let accept: JSONValue = ["decision": "accept"]
        try await engine.respond(workerRequest.id, result: accept, lifetimeID: workerRequest.lifetimeID)
        try await engine.respond(mainRequest.id, result: host.denial, lifetimeID: mainRequest.lifetimeID)
        let mainDecisions = await main.decisions
        let remoteDecisions = await delegated.decisions
        XCTAssertEqual(mainDecisions, [7: host.denial])
        XCTAssertEqual(remoteDecisions, [7: accept])

        let outside = try approval(Agent.mainID, 17)
        await delegated.emit(.approval(outside))
        try await eventually { await delegated.decisions[17] == outside.denial }
        let call = ToolCall(id: 18, threadID: "session-main", turnID: "turn-0", name: "project_agents", arguments: [:])
        await delegated.emit(.tool(call))
        try await eventually { await delegated.toolOutputs[18]?.hasPrefix("ERROR") == true }
        await main.emit(.tool(call))
        var other = call
        other.id = 19
        other.threadID = "session-" + worker.id
        await delegated.emit(.tool(other))
        try await eventually { await main.toolOutputs[18]?.contains(worker.id) == true }
        try await eventually { await delegated.toolOutputs[19]?.contains(worker.id) == true }
    }

    func testLostDelegatedProviderDoesNotLoseConductorOrReplay() async throws {
        let (engine, main, delegated) = try await setup()
        try await engine.submit("Plan")
        let worker = try await engine.delegate(.init(name: "Worker", prompt: "Check"))
        try await eventually { await engine.snapshot().state.conductor.run?.turnID != nil }
        try await eventually { await engine.snapshot().state.agents[worker.id]?.run?.turnID != nil }
        await delegated.emit(.disconnected("Provider went away"))
        try await eventually { await engine.snapshot().state.agents[worker.id]?.failure != nil }
        let snapshot = await engine.snapshot()
        XCTAssertNotNil(snapshot.state.conductor.run)
        XCTAssertEqual(snapshot.connection, .ready)
        XCTAssertTrue(snapshot.state.agents[worker.id]?.paused == true)
        let turns = await delegated.turns
        XCTAssertEqual(turns.count, 1)
        try await main.complete(Agent.mainID, "Still here")
    }

    func testLostStartOrSteerReplyPausesWithoutReplayingInput() async throws {
        for operation in [LostReply.start, .steer] {
            let (engine, _, delegated) = try await setup(losing: operation)
            let worker = try await engine.delegate(.init(name: "Worker", prompt: "Check"))
            if operation == .steer {
                try await eventually { await engine.snapshot().state.agents[worker.id]?.run?.turnID != nil }
                try await engine.submit("Also check this", to: worker.id)
            }
            try await eventually { await engine.snapshot().state.agents[worker.id]?.paused == true }
            let paused = await engine.snapshot().state.agents[worker.id]
            XCTAssertTrue(paused?.failure?.contains("delivery could be confirmed") == true)
            XCTAssertTrue(paused?.queue.isEmpty == true)
            XCTAssertNil(paused?.assignment)
            XCTAssertNil(paused?.run)
            try await engine.control(worker.id, .resume)
            let resumed = await engine.snapshot().state.agents[worker.id]
            XCTAssertNil(resumed?.run)
            XCTAssertFalse(resumed?.waitingForResults == true)
            await engine.setProjectPaused(true)
            let tickets = await engine.snapshot().tickets
            let ticket = try XCTUnwrap(tickets.first { $0.assignee == worker.id })
            try await engine.assign(ticketID: ticket.id, to: worker.id, prompt: "Reviewed, continue")
            let queued = await engine.snapshot().state.agents[worker.id]?.queue
            XCTAssertEqual(queued?.map(\.text), ["Reviewed, continue"])
            let turns = await delegated.turns
            let steers = await delegated.steers
            XCTAssertEqual(turns.count, 1)
            XCTAssertEqual(steers.count, operation == .steer ? 1 : 0)
        }
    }

    func testDelegatedAccountChangeInvalidatesPhoneAndIsolatesUsage() async throws {
        let (engine, main, delegated) = try await setup()
        let worker = try await engine.delegate(.init(name: "Worker", prompt: "Check"))
        try await eventually { await engine.snapshot().state.agents[worker.id]?.run?.turnID != nil }
        let phone = MobileControlSession(engine: engine)
        XCTAssertTrue(phone.valid)
        let reads = await main.limitReads
        let window = AccountSummary.UsageWindow(id: .init(bucket: "foreign", slot: "primary"), used: 70)
        await delegated.emit(.limits([window]))
        // A later event on the same ordered stream is a processing barrier.
        await delegated.emit(.usage(thread: "session-" + worker.id, turn: "turn-0", tokens: 42))
        try await eventually { await engine.snapshot().state.agents[worker.id]?.run?.tokenCount == 42 }
        let account = await engine.snapshot().account
        XCTAssertTrue(account?.windows.isEmpty == true)
        await delegated.emit(.accountChanged)
        try await eventually { !phone.valid }
        try await eventually { await main.limitReads > reads }
        try await eventually { await engine.snapshot().state.agents[worker.id]?.paused == true }
    }

    @MainActor
    func testHostLossRetiresActiveProviderBeforeAdmittingReplacement() async throws {
        let first = TestProvider(), second = TestProvider()
        var generations = [first, second].makeIterator()
        let services = ManagementServices {
            let provider = generations.next()!
            return .init(providers: ManagementProviders { provider })
        }
        let leases = DaemonLeases(.management, onHostDetach: { await services.retire(stopping: false) })
        let owner = DaemonIdentity(peer: .host, audit: Data([1]))
        let replacement = DaemonIdentity(peer: .host, audit: Data([2]))
        let session = UUID()
        func invoke(_ owner: DaemonIdentity, id: UUID, _ operation: ProviderRequest.Operation) async throws {
            let request = ProviderRequest(session: id, operation: operation)
            _ = try await leases.perform("provider.call", DaemonRPC.encode(request), from: owner) { method, payload in
                try await services.handle(method, payload)
            }
        }
        let config = ThreadConfiguration(agent: .init(id: "worker", name: "Worker", path: "/worker", role: .worker),
                                         directory: .temporaryDirectory, instructions: "Test", permissions: .init(),
                                         tools: [], environment: [:])
        let principal = ProviderPrincipal(AccountSummary(plan: "test"))
        try await leases.attachHost(owner)
        try await invoke(owner, id: session, .connect(principal))
        try await invoke(owner, id: session, .open(config))
        try await invoke(owner, id: session, .start("session-worker", .init("Test", origin: .user), "Test", config))
        let prior = await first.turns
        XCTAssertEqual(prior.count, 1)
        await leases.detachHost(owner)
        guard case .terminated = first.pipe.yield(.accountChanged) else {
            return XCTFail("Previous host's provider remained alive after detachment")
        }
        try await leases.attachHost(replacement)
        do {
            try await invoke(replacement, id: session, .interrupt("session-worker", "turn-0"))
            XCTFail("Replacement host inherited the old session")
        } catch {}
        try await invoke(replacement, id: UUID(), .connect(principal))
        await services.retire(stopping: true)
        guard case .terminated = second.pipe.yield(.accountChanged) else {
            return XCTFail("The replacement provider remained alive on shutdown")
        }
    }

    func testHostRefusesUnissuedRevokedOrRotatedPhoneCapabilities() async throws {
        let (engine, _, _) = try await setup()
        let host = HostMobileRPC(engine: engine)
        let listener = UUID()
        let id = UUID()
        let body = Data(#"{"action":"snapshot","id":"phone"}"#.utf8)
        func send(_ action: HostMobileRequest.Action) async throws -> Data {
            try await host.call(.init(projectID: engine.location.id, listener: listener, action: action))
        }
        func assertDenied() async {
            do {
                _ = try await send(.request(id, body, images: false))
                XCTFail("Accepted an unbound or expired capability")
            } catch {}
        }
        _ = try await send(.begin(approvals: false))
        await assertDenied()
        _ = try await send(.issue(id))
        let valid = try await send(.request(id, body, images: false))
        XCTAssertTrue(try JSONDecoder().decode(MobileResponse.self, from: valid).ok)
        _ = try await send(.revoke(id))
        await assertDenied()
        _ = try await send(.issue(id))
        await engine.disconnectMultiplayer()
        await assertDenied()
    }
}

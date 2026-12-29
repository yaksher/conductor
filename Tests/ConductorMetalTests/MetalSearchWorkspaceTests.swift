import XCTest
@testable import ConductorCore
@testable import ConductorMetal

final class MetalSearchWorkspaceTests: XCTestCase {
    func testCurrentThreadsAndTicketDetailsHaveIndependentLimits() async throws {
        var snapshot = ProjectSnapshot(tickets: (0..<12).map {
            Ticket(id: "t-\($0)", title: "Task", details: "Needle in details")
        })
        for i in 0..<12 {
            let id = "worker-\(i)"
            var agent = Agent(id: id, name: id, path: "/needle/\(i)", role: .worker)
            if i == 0 { agent.multiplayerSession = "old" }
            snapshot.state.agents[id] = agent
        }
        let matches = try await MetalSearchMatches.find("NEEDLE", in: snapshot)
        XCTAssertEqual(matches.agents.count, 8)
        XCTAssertFalse(matches.agents.contains { $0.id == "worker-0" })
        XCTAssertEqual(matches.tickets.map(\.id), (0..<10).map { "t-\($0)" })
        let empty = try await MetalSearchMatches.find("", in: snapshot)
        XCTAssertTrue(empty.tickets.isEmpty)
    }

    func testSearchVisibilityAndLocalActionsWhileJoining() async throws {
        var snapshot = ProjectSnapshot(tickets: [Ticket(id: "main", title: "Main")])
        let internalRow = TranscriptItem(agentID: Agent.mainID, kind: .tool, text: "Internal")
        XCTAssertTrue(snapshot.localWorkspaceAccess)
        XCTAssertTrue(snapshot.permitsSearch(internalRow, filtered: false))
        XCTAssertFalse(snapshot.permitsSearch(internalRow, filtered: true))
        snapshot.multiplayer.mode = .joining
        XCTAssertFalse(snapshot.localWorkspaceAccess)
        XCTAssertFalse(snapshot.permitsSearch(internalRow, filtered: false))
        let result = try await MetalSearchMatches.find("main", in: snapshot)
        XCTAssertTrue(result.agents.isEmpty)
        XCTAssertTrue(result.tickets.isEmpty)
        snapshot.multiplayer.mode = .joined
        snapshot.multiplayer.isRemote = true
        XCTAssertFalse(snapshot.localWorkspaceAccess)
        XCTAssertFalse(snapshot.permitsSearch(in: Agent.mainID))
    }

    @MainActor func testEarlierJumpPreservesInterveningMessages() async {
        let transcript = Transcript()
        let rows = (1...230).map { index in
            var row = TranscriptItem(id: "row-\(index)", agentID: Agent.mainID, kind: .user, text: "Repeated")
            row.sequence = Int64(index)
            return row
        }
        transcript.reset(Array(rows.suffix(100)), earlier: true)
        XCTAssertFalse(transcript.jump(to: "row-7"))
        var reads = 0
        let found = await transcript.seekMessage("row-7", sequence: 7, current: { true }) {
            reads += 1
            transcript.prepend(Array(rows.filter { $0.sequence < transcript.firstSequence }.suffix(100)))
        }
        XCTAssertTrue(found)
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(transcript.items.map(\.sequence), rows.map(\.sequence))
    }

    @MainActor func testStaleAndUnproductivePageReadsStop() async {
        let transcript = Transcript()
        var last = TranscriptItem(id: "last", agentID: Agent.mainID, kind: .user, text: "Latest")
        last.sequence = 100
        transcript.reset([last], earlier: true)
        var reads = 0
        let stale = await transcript.seekMessage("missing", sequence: 2, current: { false }) { reads += 1 }
        XCTAssertFalse(stale)
        XCTAssertEqual(reads, 0)
        let missing = await transcript.seekMessage("missing", sequence: nil, current: { true }) { reads += 1 }
        XCTAssertFalse(missing)
        XCTAssertEqual(reads, 1)
    }
}

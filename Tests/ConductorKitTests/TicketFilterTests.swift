import XCTest
@testable import ConductorCore
@testable import ConductorKit

final class TicketFilterTests: XCTestCase {
    private let tickets = [
        Ticket(id: "parent", title: "Release", status: .done),
        Ticket(id: "child", title: "Build", status: .inProgress, parentID: "parent"),
        Ticket(id: "review", title: "Check", status: .review, parentID: "child", labels: ["mac"]),
        Ticket(id: "blocked", title: "Sign", status: .blocked, parentID: "parent"),
        Ticket(id: "other", title: "Mac release", status: .cancelled),
        Ticket(id: "waiting", title: "Publish")
    ]

    func testStatusesMatchIndependentlyKeepingOnlyRelevantAncestors() {
        let statuses: Set<TicketStatus> = [.blocked, .review]
        let both = TaskOutline(tickets: tickets, query: "", statuses: statuses, collapsed: [])
        XCTAssertEqual(both.matching, 2)
        XCTAssertEqual(both.rows.map(\.id), ["parent", "child", "review", "blocked"])
        XCTAssertEqual(both.rows.map(\.depth), [0, 1, 2, 1])
        XCTAssertEqual(both.rows.map(\.hasChildren), [true, true, false, false])

        let folded = TaskOutline(tickets: tickets, query: "", statuses: statuses, collapsed: ["child"])
        XCTAssertEqual(folded.rows.map(\.id), ["parent", "child", "blocked"])
        XCTAssertEqual(folded.matching, 2)

        let search = TaskOutline(tickets: tickets, query: "MAC", statuses: statuses, collapsed: [])
        XCTAssertEqual(search.matching, 1)
        XCTAssertEqual(search.rows.map(\.id), ["parent", "child", "review"])
        let parent = TaskOutline(tickets: tickets, query: "", statuses: [.done], collapsed: [])
        XCTAssertEqual(parent.rows.map(\.hasChildren), [false])
    }

    func testClearAllAndSelectAllWithAndWithoutSearch() {
        for query in ["", "mac"] {
            let empty = TaskOutline(tickets: tickets, query: query, statuses: [], collapsed: [])
            XCTAssertTrue(empty.rows.isEmpty)
            XCTAssertEqual(empty.matching, 0)
            let all = TaskOutline(tickets: tickets, query: query, statuses: Set(TicketStatus.allCases), collapsed: [])
            XCTAssertEqual(all.matching, query.isEmpty ? tickets.count : 2)
            XCTAssertEqual(all.rows.map(\.id), query.isEmpty ? tickets.map(\.id) : ["parent", "child", "review", "other"])
        }
    }

    func testRunningWorkerCountTracksRunsIndependentlyOfSlotUsage() {
        var state = ProjectState()
        let work = DispatchMessage("Check", origin: .user)
        let run = Run(message: work, turnID: "turn")
        state.agents[Agent.mainID]?.run = run
        state.agents["lead"] = Agent(id: "lead", name: "Lead", path: "/main/lead", role: .coordinator, run: run)
        state.agents["helper"] = Agent(id: "helper", name: "Helper", path: "/main/helper", role: .subagent, run: run)
        for id in ["one", "two", "queued", "paused", "retired", "stopping", "idle"] {
            state.agents[id] = Agent(id: id, name: id, path: "/main/\(id)", role: .worker, parentID: "lead")
        }
        state.agents["queued"]?.queue = [work]
        state.agents["paused"]?.run = run
        state.agents["paused"]?.paused = true
        state.agents["retired"]?.run = run
        state.agents["retired"]?.retired = true
        state.agents["stopping"]?.run = run
        state.agents["stopping"]?.run?.interrupting = true
        XCTAssertEqual(state.runningWorkerCount, 0)

        state.agents["one"]?.run = run
        state.agents["one"]?.queue = [work]
        state.agents["two"]?.run = Run(message: work)
        XCTAssertEqual(state.runningWorkerCount, 2)
        state.agents["one"]?.run = nil
        XCTAssertEqual(state.runningWorkerCount, 1)
        state.paused = true
        XCTAssertEqual(state.runningWorkerCount, 0)
    }
}

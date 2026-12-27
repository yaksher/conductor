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

    @MainActor
    func testWindowStartsWithOpenTicketsAndCanResetAfterCustomFilters() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let location = ProjectLocation(root: root, storage: root.appendingPathComponent("state"))
        try location.requiredSetup()?.initialize()
        let engine = try await ProjectEngine.open(location)
        let project = ProjectWindow(engine: engine, initial: .init(tickets: tickets))
        func outline() -> TaskOutline {
            TaskOutline(tickets: project.tickets, query: "", statuses: project.ticketStatuses, collapsed: [])
        }
        XCTAssertEqual(project.ticketStatuses, [.todo, .inProgress, .blocked, .review])
        let initial = outline()
        XCTAssertEqual(initial.matching, 4)
        XCTAssertEqual(initial.rows.map(\.id), ["child", "review", "blocked", "waiting"])
        XCTAssertEqual(initial.rows.map(\.depth), [0, 1, 0, 0])

        project.ticketStatuses = [.cancelled]
        XCTAssertEqual(outline().rows.map(\.id), ["other"])
        project.ticketStatuses = [.done]
        XCTAssertEqual(outline().rows.map(\.id), ["parent"])
        project.ticketStatuses = Set(TicketStatus.allCases)
        XCTAssertEqual(outline().rows.map(\.id), tickets.map(\.id))
        project.ticketStatuses = TaskOutline.defaultStatuses
        XCTAssertEqual(outline().rows.map(\.id), initial.rows.map(\.id))
        await engine.shutdown()
    }

    func testDefaultPreservesOrderDepthAndFoldingAcrossMixedClosedAncestors() {
        let tree = [
            Ticket(id: "root", title: "Root"),
            Ticket(id: "before", title: "Before", parentID: "root"),
            Ticket(id: "hidden", title: "Hidden", status: .done, parentID: "root"),
            Ticket(id: "after", title: "After", parentID: "root"),
            Ticket(id: "nested", title: "Nested", status: .cancelled, parentID: "hidden"),
            Ticket(id: "leaf", title: "Target", parentID: "nested"),
            Ticket(id: "finished", title: "Finished", status: .done, parentID: "after")
        ]
        func outline(_ query: String = "", collapsed: Set<String> = []) -> TaskOutline {
            TaskOutline(tickets: tree, query: query, statuses: TaskOutline.defaultStatuses, collapsed: collapsed)
        }
        let expanded = outline(collapsed: ["hidden", "nested"])
        XCTAssertEqual(expanded.matching, 4)
        XCTAssertEqual(expanded.rows.map(\.id), ["root", "before", "leaf", "after"])
        XCTAssertEqual(expanded.rows.map(\.depth), [0, 1, 1, 1])
        XCTAssertEqual(expanded.rows.map(\.hasChildren), [true, false, false, false])
        let folded = outline(collapsed: ["root"])
        XCTAssertEqual(folded.rows.map(\.id), ["root"])
        XCTAssertEqual(folded.matching, 4)
        let search = outline("Target")
        XCTAssertEqual(search.matching, 1)
        XCTAssertEqual(search.rows.map(\.id), ["root", "leaf"])
        XCTAssertEqual(search.rows.map(\.hasChildren), [true, false])
        XCTAssertTrue(outline("Finished").rows.isEmpty)
    }

    func testAllClosedIsEmptyUntilStatusesAreSelected() {
        let completed = [
            Ticket(id: "parent", title: "Parent", status: .done),
            Ticket(id: "child", title: "Child", status: .cancelled, parentID: "parent")
        ]
        var statuses = TaskOutline.defaultStatuses
        let hidden = TaskOutline(tickets: completed, query: "", statuses: statuses, collapsed: [])
        XCTAssertTrue(hidden.rows.isEmpty)
        XCTAssertEqual(hidden.matching, 0)
        statuses.insert(.done)
        let done = TaskOutline(tickets: completed, query: "", statuses: statuses, collapsed: [])
        XCTAssertEqual(done.rows.map(\.id), ["parent"])
        statuses.insert(.cancelled)
        let shown = TaskOutline(tickets: completed, query: "", statuses: statuses, collapsed: [])
        XCTAssertEqual(shown.matching, 2)
        XCTAssertEqual(shown.rows.map(\.id), ["parent", "child"])
        XCTAssertEqual(shown.rows.map(\.depth), [0, 1])
    }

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

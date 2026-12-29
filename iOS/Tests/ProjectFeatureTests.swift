import XCTest
@testable import ConductorMobile

final class ProjectFeatureTests: XCTestCase {
    private func project(_ actions: [MobileRequest.Action], paused: Bool = false) -> MobileSnapshot {
        let worker = MobileThread(id: "a", name: "Example", role: "worker", status: "Idle",
                                  revision: "thread", paused: false, running: false, queued: 0, actions: [])
        return MobileSnapshot(project: "Fixture", ready: true, paused: paused, threads: [worker],
                              tickets: [], approvals: [], truncated: false, revision: "project", actions: actions)
    }

    func testProjectPauseHonorsOfferedActionAndRevision() {
        XCTAssertNil(ProjectCommand.toggle(project([.resumeProject])))
        XCTAssertEqual(ProjectCommand.toggle(project([.resumeProject], paused: true))?.action, .resumeProject)
        let command = ProjectCommand.toggle(project([.pauseProject]))
        XCTAssertEqual(command?.revision, "project")
        XCTAssertNil(command?.agentID)
        XCTAssertEqual(command?.action, .pauseProject)
    }

    func testTicketSearchAndDirectLookup() {
        let done = MobileTicket(id: "issue", title: "Test", status: "done", assignee: nil)
        let cancelled = MobileTicket(id: "next", title: "Search", status: "cancelled", assignee: "Ada")
        XCTAssertFalse(TicketDraft.matches(done, query: "", showCompleted: false))
        XCTAssertTrue(TicketDraft.matches(done, query: "test", showCompleted: true))
        XCTAssertTrue(TicketDraft.matches(cancelled, query: "ada", showCompleted: false))
        XCTAssertTrue(TicketDraft.validID("case-01_B"))
        for invalid in ["", "_start", "id\n", "a/b", "é", String(repeating: "x", count: 81)] {
            XCTAssertFalse(TicketDraft.validID(invalid))
        }
    }

    func testTicketChangesOnlySendEditedFields() throws {
        let detail = MobileTicket(id: "a", title: "Title", status: "todo", assignee: nil, details: "body",
                                  parentID: "p", dependencies: ["other"], labels: ["a, b"])
        var draft = TicketDraft(ticket: detail, revision: "detail")
        let snapshot = project([.editTicket])
        XCTAssertNil(draft.request(for: snapshot))
        draft.status = "cancelled"
        draft.dependencies = ""
        draft.parent = ""
        let request = try XCTUnwrap(draft.request(for: snapshot))
        XCTAssertEqual(request.revision, "detail")
        XCTAssertEqual(request.action, .editTicket)
        XCTAssertEqual(request.status, "cancelled")
        XCTAssertEqual(request.dependencies, [])
        XCTAssertEqual(request.parentID, "")
        XCTAssertNil(request.details)
        XCTAssertNil(request.title)
        XCTAssertNil(request.labels)
        XCTAssertNil(draft.request(for: project([])))
    }

    func testCreateAndTruncatedRead() throws {
        var draft = TicketDraft()
        draft.id = "new"
        draft.title = "Title"
        draft.labels = "first label\nsecond"
        let request = try XCTUnwrap(draft.request(for: project([.createTicket])))
        XCTAssertEqual(request.revision, "project")
        XCTAssertEqual(request.labels, ["first label", "second"])
        let clipped = MobileTicket(id: "id", title: "Example", status: "todo", assignee: nil, truncated: true)
        var edit = TicketDraft(ticket: clipped, revision: "detail")
        edit.title = "Changed"
        XCTAssertNil(edit.request(for: project([.editTicket])))
    }

    func testBoardReplyAndPublicDM() throws {
        let post = MobilePost(id: "42", sender: "/main", recipient: nil, tags: ["tag"],
                              text: "Example", timestamp: 0, truncated: false)
        var draft = BoardDraft(scope: UUID(), reply: post)
        let snapshot = project([.post, .dm])
        XCTAssertNil(draft.request(for: snapshot))
        draft.text = " Hello "
        draft.tags = "#team, #build"
        let reply = try XCTUnwrap(draft.request(for: snapshot))
        XCTAssertEqual(reply.text, "Re #42 (/main)\nHello")
        XCTAssertEqual(reply.tags, ["team", "build"])
        XCTAssertNil(reply.agentID)
        draft.tags = "bad!"
        XCTAssertNil(draft.request(for: snapshot))
        draft.recipient = "/main"
        XCTAssertNil(draft.request(for: snapshot))
        draft.recipient = "a"
        let dm = try XCTUnwrap(draft.request(for: snapshot))
        XCTAssertEqual(dm.action, .dm)
        XCTAssertEqual(dm.agentID, "a")
        XCTAssertNil(dm.tags)
        XCTAssertEqual(dm.revision, "project")
        XCTAssertNil(draft.request(for: project([.post])))
        draft.text = String(repeating: "é", count: 4096)
        XCTAssertNil(draft.request(for: snapshot))
    }
}

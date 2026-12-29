import XCTest
@testable import ConductorMobile

final class ReviewTests: XCTestCase {
    private let scope = UUID()
    private func item(_ command: String = "echo café", id: String = "request", agent: String = "agent",
                      cwd: String? = "/work", reason: String? = "Check output") -> MobileApproval {
        MobileApproval(id: id, agentID: agent, command: command, cwd: cwd, reason: reason)
    }

    private func snapshot(_ approvals: [MobileApproval], revision: String = "first",
                          actions: [MobileRequest.Action] = [.approve, .decline],
                          ready: Bool = true, paused: Bool = false) -> MobileSnapshot {
        let agent = MobileThread(id: "agent", name: "Agent", role: "worker", status: "running",
                                 revision: revision, paused: false, running: true, queued: 0, actions: actions)
        return MobileSnapshot(project: "Example", ready: ready, paused: paused, threads: [agent],
                              tickets: [], approvals: approvals, truncated: false)
    }

    func testDecisionMustBeOfferedAtOpenAndAtTap() throws {
        let original = snapshot([item()], actions: [.decline, .send])
        let review = try XCTUnwrap(CommandReview(scope: scope, snapshot: original, approval: item()))
        XCTAssertTrue(review.allows(.decline, scope: scope, snapshot: original))
        XCTAssertFalse(review.allows(.send, scope: scope, snapshot: original))
        XCTAssertFalse(review.allows(.approve, scope: scope, snapshot: snapshot([item()])))
        XCTAssertFalse(review.allows(.decline, scope: scope, snapshot: snapshot([item()], actions: [.approve])))
    }

    func testInvalidatesChangedAuthorityOrContent() throws {
        let original = snapshot([item()])
        let review = try XCTUnwrap(CommandReview(scope: scope, snapshot: original, approval: item()))
        XCTAssertTrue(review.allows(.approve, scope: scope, snapshot: original))
        XCTAssertFalse(review.allows(.approve, scope: UUID(), snapshot: original))
        XCTAssertFalse(review.allows(.approve, scope: scope, snapshot: nil))
        for changed in [
            snapshot([]), snapshot([item(), item()]), snapshot([item()], revision: "second"),
            snapshot([item()], ready: false), snapshot([item()], paused: true),
            snapshot([item(id: "other")]), snapshot([item(agent: "other")]),
            snapshot([item("echo cafe\u{301}")]), snapshot([item(cwd: "/other")]), snapshot([item(reason: nil)])
        ] {
            XCTAssertFalse(review.allows(.approve, scope: scope, snapshot: changed))
            XCTAssertFalse(review.allows(.decline, scope: scope, snapshot: changed))
        }
    }

    func testControlEscapingAndVerbatimMultilineText() throws {
        let command = "  printf '\\n'\tfoo\n" + String(repeating: "x", count: 4000) + " end  "
        XCTAssertEqual(CommandReview.display(command), command)
        XCTAssertEqual(CommandReview.display("\u{1b}\r\u{85}\u{202e}\u{200b}\u{2067}\u{feff}\u{2028}"),
                       #"\u{1b}\u{d}\u{85}\u{202e}\u{200b}\u{2067}\u{feff}\u{2028}"#)
        for unsafe in [item("echo\u{0}"), item(cwd: "/\u{202e}"), item(reason: "\u{1b}[31m")] {
            let state = snapshot([unsafe])
            let review = try XCTUnwrap(CommandReview(scope: scope, snapshot: state, approval: unsafe))
            XCTAssertFalse(review.allows(.approve, scope: scope, snapshot: state))
        }
    }
}

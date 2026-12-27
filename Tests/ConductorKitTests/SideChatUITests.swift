import XCTest
@testable import ConductorCore
@testable import ConductorKit

final class SideChatUITests: XCTestCase {
    func testContextCopiesRawTextOnlyAndTruncatesOnUTF8Boundaries() {
        var row = TranscriptItem(agentID: "worker", kind: .user, text: " **Selected** \n", detail: "private details")
        row.files = [URL(fileURLWithPath: "/private/elsewhere")]
        XCTAssertEqual(row.sideChatContext, row.text)
        row.text = String(repeating: "a", count: SideChat.maxContextBytes)
        XCTAssertEqual(row.sideChatContext, row.text)
        row.text = String(repeating: "🍏", count: SideChat.maxContextBytes)
        XCTAssertLessThanOrEqual(row.sideChatContext.utf8.count, SideChat.maxContextBytes)
        XCTAssertFalse(row.sideChatContext.contains("�"))
        XCTAssertTrue(row.sideChatContext.contains("truncated"))
    }

    @MainActor
    func testPendingSelectionAndDraftSurviveLateSnapshotsUntilRemoval() throws {
        let first = SideChat(title: "Message", context: "original", approvalID: nil, model: .init())
        let second = SideChat(title: "Command", context: "pwd", approvalID: UUID(), model: .init())
        let sessions = SideChatSessions()
        sessions.show(first.id)
        let firstDraft = try XCTUnwrap(sessions.drafts[first.id])
        firstDraft.text = "first question"
        sessions.show(second.id)
        sessions.reconcile([], with: [first])
        XCTAssertEqual(sessions.selectedID, second.id)
        let secondDraft = try XCTUnwrap(sessions.drafts[second.id])
        secondDraft.text = "second question"
        sessions.reconcile([first], with: [first, second])
        sessions.visible = false
        sessions.show(first.id)
        XCTAssertTrue(sessions.drafts[first.id] === firstDraft)
        XCTAssertEqual(firstDraft.text, "first question")
        sessions.reconcile([first, second], with: [first])
        XCTAssertNil(sessions.drafts[second.id])
        XCTAssertEqual(sessions.selectedID, first.id)
        XCTAssertTrue(sessions.visible)
        sessions.reconcile([first], with: [])
        XCTAssertFalse(sessions.visible)
        XCTAssertNil(sessions.selectedID)
        XCTAssertTrue(sessions.drafts.isEmpty)
    }
}

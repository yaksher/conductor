import XCTest
@testable import ConductorMobile

final class ChatTests: XCTestCase {
    private let thread = MobileThread(id: "a", name: "Réal", role: "worker", status: "Active",
                                      revision: "thread", paused: false, running: true, queued: 2,
                                      actions: [.selectModel, .editQueued, .removeQueued])

    func testSearchOnlyUsesThreadMetadata() {
        XCTAssertTrue(thread.matchesChatSearch("  RÉAL "))
        XCTAssertTrue(thread.matchesChatSearch("worker"))
        XCTAssertTrue(thread.matchesChatSearch("running"))
        XCTAssertFalse(thread.matchesChatSearch("private message"))
    }

    func testFencesPreserveIndentationDuringStreaming() {
        XCTAssertEqual(ChatBlock.parse("Hello\n```swift\n  print(1)\n"), [
            .prose("Hello"), .code("  print(1)\n", language: "swift")
        ])
        XCTAssertEqual(ChatBlock.parse("~~~~\n~~~\n~~~~\nDone"), [
            .code("~~~", language: ""), .prose("Done")
        ])
    }

    func testMarkdownDropsLocalLinks() {
        let rendered = ChatBlock.markdown("[a](file:///private/test) **ok** [b](https://example.org)")
        XCTAssertEqual(rendered.runs.compactMap { $0.link?.scheme }, ["https"])
        XCTAssertEqual(String(rendered.characters), "a ok b")
    }

    func testQueueUsesDetailRevisionAndRejectsPartialRows() throws {
        let form = ChatForm(scope: UUID(), revision: thread.revision, thread: thread, queue: true)
        let full = MobileQueued(id: "1", text: "a", editable: true)
        let partial = MobileQueued(id: "2", text: "b", editable: false)
        XCTAssertNil(form.queueRequest(row: partial, revision: "detail", replacement: "c"))
        XCTAssertNil(form.queueRequest(row: full, revision: "detail", replacement: " "))
        let change = try XCTUnwrap(form.queueRequest(row: full, revision: "detail", replacement: "new"))
        XCTAssertEqual(change.action, .editQueued)
        XCTAssertEqual(change.agentID, thread.id)
        XCTAssertEqual(change.queueID, full.id)
        XCTAssertEqual(change.revision, "detail")
        let removal = try XCTUnwrap(form.queueRequest(row: full, revision: "detail", replacement: nil))
        XCTAssertEqual(removal.action, .removeQueued)
        XCTAssertNil(removal.text)
        XCTAssertNotEqual(change.id, removal.id)
    }

    func testDispatchClearsHiddenTicketAndUnsupportedModelOptions() throws {
        let form = ChatForm(scope: UUID(), revision: "project", thread: nil)
        let model = MobileModel(id: "m", name: "Model", efforts: ["low"], defaultEffort: "low", supportsFast: false)
        let request = try XCTUnwrap(form.request(name: "  Example ", role: "subagent", prompt: "Check",
                                                 ticket: "hidden", model: model, effort: "high", fast: true))
        XCTAssertEqual(request.action, .dispatch)
        XCTAssertEqual(request.revision, "project")
        XCTAssertNil(request.agentID)
        XCTAssertNil(request.ticketID)
        XCTAssertNil(request.fastMode)
        XCTAssertEqual(request.effort, "low")
        XCTAssertEqual(request.name, "Example")
        XCTAssertFalse(ChatForm.validText(String(repeating: "é", count: 4097)))
        XCTAssertTrue(ChatForm.validText(String(repeating: "é", count: 4096)))
    }

    func testConfigurationUsesThreadRevisionAndOmitsAssignment() throws {
        let form = ChatForm(scope: UUID(), revision: thread.revision, thread: thread)
        let model = MobileModel(id: "m", name: "Model", efforts: ["high"], defaultEffort: nil, supportsFast: true)
        let command = try XCTUnwrap(form.request(name: "", role: "worker", prompt: "", ticket: "old",
                                                 model: model, effort: "high", fast: true))
        XCTAssertEqual(command.action, .selectModel)
        XCTAssertEqual(command.fastMode, true)
        XCTAssertEqual(command.agentID, thread.id)
        XCTAssertEqual(command.revision, thread.revision)
        XCTAssertNil(command.role)
        XCTAssertNil(command.text)
        XCTAssertNil(command.ticketID)
    }
}

import MetalKit
import XCTest
@testable import ConductorCore
@testable import ConductorMetal

final class MetalSideChatTests: XCTestCase {
    func testQuotePreservesUnicodeAtByteBoundary() {
        let text = String(repeating: "🫐", count: SideChat.maxContextBytes)
        let quote = SideChat.quoted(text)
        XCTAssertLessThanOrEqual(quote.utf8.count, SideChat.maxContextBytes)
        XCTAssertTrue(quote.hasSuffix(SideChat.truncation))
        XCTAssertFalse(quote.contains("�"))
        XCTAssertEqual(SideChat.quoted("short"), "short")
    }

    @MainActor func testDraftIsolationAndPanelLifecycle() throws {
        _ = NSApplication.shared
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let view = Surface(canvas: try Canvas(device))
        view.input.string = "main draft"
        let state = view.sideChat
        let first = SideChat(title: "Message", context: "hello", approvalID: nil, model: .init())
        let second = SideChat(title: "Review", context: "pwd", approvalID: UUID(), model: .init())
        view.inspectorVisible = true
        state.show(first.id, in: view)
        XCTAssertFalse(view.inspectorVisible)
        state.editor.string = "private draft"
        state.reconcile([], with: [], in: view)
        XCTAssertEqual(state.selected, first.id)
        state.show(second.id, in: view)
        XCTAssertFalse(state.canSend)
        state.editor.string = String(repeating: "🫐", count: SideChat.maxMessageBytes / 4)
        XCTAssertTrue(state.canSend)
        state.editor.string += "!"
        XCTAssertFalse(state.canSend)
        state.show(first.id, in: view)
        XCTAssertEqual(state.editor.string, "private draft")
        state.hide(in: view)
        XCTAssertTrue(view.inspectorVisible)
        view.inspectorVisible = false
        state.show(first.id, in: view)
        XCTAssertEqual(state.editor.string, "private draft")
        state.reconcile([first, second], with: [second], in: view)
        XCTAssertNil(state.selected)
        XCTAssertFalse(view.sideChatVisible)
        XCTAssertFalse(view.inspectorVisible)
        XCTAssertEqual(state.editor.string, "")
        XCTAssertEqual(view.input.string, "main draft")
    }
}

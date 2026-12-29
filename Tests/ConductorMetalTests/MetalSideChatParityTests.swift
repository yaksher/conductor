import MetalKit
import XCTest
@testable import ConductorCore
@testable import ConductorMetal

final class MetalSideChatParityTests: XCTestCase {
    func testSwitchingModelKeepsOnlyCompatiblePreferences() {
        let chat = SideChat(title: "", context: "", approvalID: nil,
                            model: .init(model: "old", effort: "high", fastMode: true))
        let fast = ModelOption(id: "quick", name: "Quick", efforts: ["high", "low"],
                               defaultEffort: "low", supportsFast: true)
        XCTAssertEqual(chat.selection(for: fast), .init(model: "quick", effort: "high", fastMode: true))
        let basic = ModelOption(id: "basic", name: "Basic", efforts: ["medium"], defaultEffort: "medium")
        XCTAssertEqual(chat.selection(for: basic), .init(model: "basic", effort: "medium"))
    }

    func testReviewResponseIsLiteralAndEscaped() {
        let review = SideChat(title: "Command review", context: "pwd", approvalID: UUID(), model: .init())
        let text = "**bold**\u{202e}[link](https://example.invalid)"
        let response = SideChat.Message(isUser: false, text: text)
        XCTAssertFalse(review.allowsMarkdown(response))
        XCTAssertEqual(review.displayedText(response), "**bold**\\u{202e}[link](https://example.invalid)")
        XCTAssertTrue(review.allowsMarkdown(.init(isUser: true, text: text)))
        let ordinary = SideChat(title: "", context: "", approvalID: nil, model: .init())
        XCTAssertTrue(ordinary.allowsMarkdown(response))
        XCTAssertEqual(ordinary.displayedText(response), text)
    }

    func testLocalConductorChatIsExcludedDuringJoinAndRemoteSessions() {
        var snapshot = ProjectSnapshot()
        let chat = SideChat(title: "local", context: "", approvalID: nil, model: .init())
        snapshot.sideChats = [chat]
        XCTAssertEqual(snapshot.visibleSideChats, [chat])
        snapshot.multiplayer.mode = .joining
        XCTAssertTrue(snapshot.visibleSideChats.isEmpty)
        snapshot.multiplayer.mode = .joined
        snapshot.multiplayer.isRemote = true
        XCTAssertTrue(snapshot.visibleSideChats.isEmpty)
    }

    @MainActor func testDraftEditorsAndUndoAreWindowLocalAndContextScrollIsIndependent() throws {
        _ = NSApplication.shared
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let surface = Surface(canvas: try Canvas(device))
        let state = surface.sideChat
        let a = SideChat(title: "a", context: "source", approvalID: nil, model: .init())
        let b = SideChat(title: "b", context: "", approvalID: nil, model: .init())
        state.show(a.id, in: surface)
        let first = state.editor
        first.string = "secret"
        let firstUndo = try XCTUnwrap(state.undoManager(for: first))
        state.show(b.id, in: surface)
        XCTAssertFalse(first === state.editor)
        XCTAssertFalse(firstUndo === state.undoManager(for: state.editor))
        XCTAssertEqual(state.unsentDraftCount, 1)
        state.editor.string = "second"
        state.hide(in: surface)
        XCTAssertEqual(state.unsentDraftCount, 2)
        state.show(a.id, in: surface)
        XCTAssertTrue(first === state.editor)
        XCTAssertTrue(firstUndo === state.undoManager(for: state.editor))
        state.contextFrame = CGRect(x: 10, y: 10, width: 60, height: 60)
        state.contextLimit = 20
        surface.sideChatLimit = 80
        surface.scrollSideChat(at: CGPoint(x: 20, y: 20), delta: -45)
        XCTAssertEqual(state.contextOffset, 20)
        XCTAssertEqual(surface.sideChatScroll, 0)
        state.reconcile([a,b], with: [], in: surface)
        XCTAssertFalse(state.hasDrafts)
    }
}

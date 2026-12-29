import AppKit
import XCTest
import ConductorCore
@testable import ConductorMetal

final class MetalDialogTests: XCTestCase {
    func testReviewNeverSubstitutesParentCommandForTerminalWrite() throws {
        let request = try XCTUnwrap(Approval(id: 8, method: Approval.Kind.command.rawValue,
            params: ["kind": "writeStdin", "itemId": "terminal"],
            item: ["id": "terminal", "command": "parent"]))
        XCTAssertNil(request.reviewDestination)
        XCTAssertFalse(request.hasReviewContext)
        XCTAssertFalse(request.canAskAboutCommand)
    }

    func testNetworkReviewEscapesDirectionOverridesAndPrioritizesDestination() throws {
        let request = try XCTUnwrap(Approval(id: 9, method: Approval.Kind.command.rawValue,
            params: ["command": "unrelated", "networkApprovalContext": [
                "host": "test\u{202e}.invalid", "protocol": "https"]]))
        XCTAssertEqual(request.reviewIcon, "globe")
        XCTAssertEqual(request.reviewDestination, "https • test\\u{202e}.invalid")
    }

    @MainActor func testSynchronousSheetReturnsOriginalIndexAndCanReopen() async {
        _ = NSApplication.shared
        let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 660),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let dialog = Dialog("Review")
        let field = dialog.field("Answer", "retained")
        for index in [1, 0] {
            let click = Timer(timeInterval: 0.05, repeats: false) { _ in
                MainActor.assumeIsolated {
                    XCTAssertTrue(parent.attachedSheet === dialog.panel)
                    XCTAssertEqual(dialog.buttons.first?.keyEquivalent, "\r")
                    dialog.buttons[index].performClick(nil)
                }
            }
            let timeout = Timer(timeInterval: 3, repeats: false) { _ in
                MainActor.assumeIsolated { NSApp.abortModal() }
            }
            RunLoop.main.add(click, forMode: .modalPanel)
            RunLoop.main.add(timeout, forMode: .modalPanel)
            let result = dialog.show(["Apply", "Details"], parent: parent)
            timeout.invalidate()
            click.invalidate()
            XCTAssertEqual(result, index)
            XCTAssertEqual(field.stringValue, "retained")
        }
    }

    @MainActor func testCautiousSheetKeepsInvalidFormAndProtectsDismissal() async throws {
        _ = NSApplication.shared
        let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 660),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let dialog = Dialog("Review")
        let answer = dialog.field("Answer", "draft", secure: true)
        let picker = dialog.picker(["Same", "Same"], selected: 1)
        XCTAssertEqual(picker.indexOfSelectedItem, 1)
        XCTAssertTrue(dialog.focus === answer)
        XCTAssertTrue(answer is NSSecureTextField)
        let custom = NSView()
        dialog.custom(custom, height: 4000)
        XCTAssertEqual(custom.frame.width, dialog.width)
        dialog.validate = { _ in "Correct this answer" }
        var attempts = 0
        dialog.shouldClose = { _ in attempts += 1; return false }
        let ended = expectation(description: "sheet ended")
        dialog.present(["Allow"], cautious: true, parent: parent) { index in
            XCTAssertNil(index)
            ended.fulfill()
        }
        XCTAssertTrue(parent.attachedSheet === dialog.panel)
        XCTAssertEqual(dialog.buttons.first?.keyEquivalent, "")
        XCTAssertEqual(dialog.buttons.last?.keyEquivalent, "\u{1b}")
        XCTAssertTrue(custom.enclosingScrollView?.hasVerticalScroller == true)
        XCTAssertNil(dialog.buttons.first?.enclosingScrollView)
        dialog.buttons.first?.performClick(nil)
        XCTAssertEqual(attempts, 0)
        XCTAssertEqual(answer.stringValue, "draft")
        dialog.busy = true
        dialog.panel.cancelOperation(nil)
        XCTAssertEqual(attempts, 0)
        dialog.busy = false
        dialog.panel.cancelOperation(nil)
        XCTAssertEqual(attempts, 1)
        dialog.dismiss()
        await fulfillment(of: [ended], timeout: 3)
        XCTAssertEqual(attempts, 1)
    }
}

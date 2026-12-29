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

    @MainActor private func fixtureWindow() -> NSWindow {
        _ = NSApplication.shared
        let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 660),
                              styleMask: [.titled], backing: .buffered, defer: false)
        parent.alphaValue = 0
        parent.orderFront(nil)
        return parent
    }

    @MainActor private static func press(_ key: String, in panel: NSPanel) -> Bool {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                          windowNumber: panel.windowNumber, context: nil, characters: key,
                                          charactersIgnoringModifiers: key, isARepeat: false,
                                          keyCode: key == "\r" ? 36 : 53) else {
            XCTFail("Could not construct test key event")
            return false
        }
        return panel.performKeyEquivalent(with: event)
    }

    @MainActor func testSynchronousSheetReturnsOriginalIndexAndCanReopen() async {
        let parent = fixtureWindow()
        defer { parent.orderOut(nil) }
        let dialog = Dialog("Review")
        let field = dialog.field("Answer", "retained")
        for index: Int? in [1, nil, 0] {
            let click = Timer(timeInterval: 0.3, repeats: false) { _ in
                MainActor.assumeIsolated {
                    XCTAssertTrue(parent.attachedSheet === dialog.panel)
                    if let index {
                        XCTAssertTrue(dialog.panel.defaultButtonCell === dialog.buttons.first?.cell)
                        if index == 0 { XCTAssertTrue(Self.press("\r", in: dialog.panel)) }
                        else { dialog.buttons[index].performClick(nil) }
                    } else {
                        XCTAssertFalse(Self.press("\r", in: dialog.panel))
                        XCTAssertTrue(Self.press("\u{1b}", in: dialog.panel))
                    }
                }
            }
            let timeout = Timer(timeInterval: 3, repeats: false) { _ in
                MainActor.assumeIsolated { NSApp.abortModal() }
            }
            RunLoop.main.add(click, forMode: .modalPanel)
            RunLoop.main.add(timeout, forMode: .modalPanel)
            let result = dialog.show(["Apply", "Details"], cautious: index == nil, parent: parent)
            timeout.invalidate()
            click.invalidate()
            XCTAssertEqual(result, index)
            XCTAssertEqual(field.stringValue, "retained")
        }
    }

    @MainActor func testCautiousSheetKeepsInvalidFormAndProtectsDismissal() async throws {
        let parent = fixtureWindow()
        defer { parent.orderOut(nil) }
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
        XCTAssertFalse(dialog.panel.defaultButtonCell === dialog.buttons.first?.cell)
        XCTAssertFalse(Self.press("\r", in: dialog.panel))
        XCTAssertTrue(parent.attachedSheet === dialog.panel)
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
        XCTAssertTrue(Self.press("\u{1b}", in: dialog.panel))
        XCTAssertEqual(attempts, 1)
        dialog.dismiss()
        await fulfillment(of: [ended], timeout: 3)
        XCTAssertEqual(attempts, 1)
    }
}

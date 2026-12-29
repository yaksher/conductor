import AppKit
import XCTest
@testable import ConductorKit

final class ComposerMarkdownTests: XCTestCase {
    @MainActor
    func testSourceRangesPreserveSelectionAndLiteralCode() throws {
        _ = NSApplication.shared
        let editor = ComposerEditor.Editor(frame: .zero)
        editor.isRichText = false
        let text = """
        # Title

        - 👩🏽‍💻 **bold** *italic* ~~gone~~ `**raw**` [label](url)

        | Name | Qty |
        | --- | --- |
        | Tea | 2 |

        ```swift
        **literal**
        ```
        """
        editor.string = text
        func range(_ word: String) -> NSRange { (text as NSString).range(of: word) }
        let storage = try XCTUnwrap(editor.textStorage)
        func attributes(_ word: String) -> [NSAttributedString.Key: Any] {
            storage.attributes(at: range(word).location, effectiveRange: nil)
        }
        func font(_ word: String) throws -> NSFont { try XCTUnwrap(attributes(word)[.font] as? NSFont) }
        editor.setSelectedRange(range("bold"))
        ComposerMarkdown.refresh(editor)
        XCTAssertEqual(editor.string, text)
        XCTAssertEqual(editor.selectedRange(), range("bold"))
        XCTAssertGreaterThan(try font("Title").pointSize, ComposerMarkdown.font.pointSize)
        XCTAssertTrue(try font("bold").fontDescriptor.symbolicTraits.contains(.bold))
        XCTAssertTrue(try font("italic").fontDescriptor.symbolicTraits.contains(.italic))
        XCTAssertNotNil(attributes("gone")[.strikethroughStyle])
        XCTAssertNotNil(attributes("label")[.underlineStyle])
        XCTAssertNil(attributes("label")[.link])
        XCTAssertEqual(attributes("- ")[.foregroundColor] as? NSColor, .secondaryLabelColor)
        for word in ["raw", "literal", "Tea", "Name", "| ---"] {
            XCTAssertTrue(try font(word).isFixedPitch, word)
        }
        for word in ["raw", "literal"] {
            XCTAssertNotNil(attributes(word)[.backgroundColor])
            XCTAssertFalse(try font(word).fontDescriptor.symbolicTraits.contains(.bold))
        }
    }

    @MainActor
    func testTypingUndoAndRedoUpdateRawDraft() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 80),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let draft = Draft()
        let coordinator = ComposerEditor(draft: draft, placeholder: "", height: .constant(45)) { _ in }.makeCoordinator()
        let editor = ComposerEditor.Editor(frame: .zero)
        editor.isRichText = false
        editor.allowsUndo = true
        editor.delegate = coordinator
        coordinator.view = editor
        window.contentView = editor
        window.makeFirstResponder(editor)
        let undo = try XCTUnwrap(editor.undoManager)
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        editor.insertText("~~hello~~", replacementRange: NSRange(location: 0, length: 0))
        editor.breakUndoCoalescing()
        undo.endUndoGrouping()
        undo.beginUndoGrouping()
        XCTAssertEqual(draft.text, "~~hello~~")
        let storage = try XCTUnwrap(editor.textStorage)
        XCTAssertNotNil(storage.attribute(.strikethroughStyle, at: 3, effectiveRange: nil))
        editor.deleteBackward(nil)
        editor.deleteBackward(nil)
        XCTAssertNil(storage.attribute(.strikethroughStyle, at: 3, effectiveRange: nil))
        undo.endUndoGrouping()
        undo.undo()
        XCTAssertEqual(draft.text, "~~hello~~")
        undo.redo()
        XCTAssertEqual(draft.text, "~~hello")
    }

    @MainActor
    func testEmptyUpArrowOpensEditorOnce() throws {
        _ = NSApplication.shared
        let editor = ComposerEditor.Editor(frame: .zero)
        var calls = 0
        editor.editLast = { calls += 1 }
        let up = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.function],
            timestamp: 0, windowNumber: 0, context: nil, characters: "\u{f700}", charactersIgnoringModifiers: "\u{f700}",
            isARepeat: false, keyCode: 126))
        editor.keyDown(with: up)
        editor.string = "draft"
        editor.keyDown(with: up)
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(editor.string, "draft")
    }

    @MainActor
    func testReturnShortcutsKeepTheirActions() throws {
        _ = NSApplication.shared
        let editor = ComposerEditor.Editor(frame: .zero)
        editor.isRichText = false
        editor.string = "**draft**"
        editor.setSelectedRange(NSRange(location: 9, length: 0))
        ComposerMarkdown.refresh(editor)
        var submissions: [Bool] = []
        editor.submit = { submissions.append($0) }
        for flags: NSEvent.ModifierFlags in [[], .command, .shift] {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: 0, windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                isARepeat: false, keyCode: 36))
            editor.keyDown(with: event)
        }
        XCTAssertEqual(submissions, [true, false])
        XCTAssertEqual(editor.string, "**draft**\n")
    }
}

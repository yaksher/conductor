import AppKit
import XCTest
@testable import ConductorKit

final class ComposerSpacingTests: XCTestCase {
    @MainActor
    func testProseSpacesKeepTheirWidthAsTypingContinues() throws {
        _ = NSApplication.shared
        let editor = NSTextView(frame: .zero)
        editor.isRichText = false
        let storage = try XCTUnwrap(editor.textStorage)
        for (prefix, suffix) in [("Hello ", ""), ("👋🏽 hello   ", ""), ("**bold** ", ""), ("first\nsecond ", "\nnext line")] {
            editor.string = prefix + suffix
            ComposerMarkdown.refresh(editor)
            let spaces = (prefix as NSString).range(of: " +$", options: .regularExpression)
            let before = storage.attributedSubstring(from: spaces)
            editor.insertText("x", replacementRange: NSRange(location: NSMaxRange(spaces), length: 0))
            ComposerMarkdown.refresh(editor)
            let after = storage.attributedSubstring(from: spaces)
            XCTAssertEqual(before.size().width, after.size().width, accuracy: 0.001, prefix)
            for index in 0..<spaces.length {
                XCTAssertEqual(before.attribute(.font, at: index, effectiveRange: nil) as? NSFont,
                               ComposerMarkdown.font, prefix)
            }
        }
    }
}

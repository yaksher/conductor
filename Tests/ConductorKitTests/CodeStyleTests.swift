import AppKit
import XCTest
@testable import ConductorKit

final class CodeStyleTests: XCTestCase {
    private func color(_ text: NSAttributedString, _ token: String) throws -> NSColor {
        let range = try XCTUnwrap(text.string.range(of: token))
        let position = NSRange(range, in: text.string).location
        return try XCTUnwrap(text.attribute(.foregroundColor, at: position, effectiveRange: nil) as? NSColor)
    }

    func testLanguageKeywordsAliasesAndThemes() throws {
        for (language, keyword, ordinary) in [
            ("SWIFT", "func", "def"), ("py", "def", "func"), ("python3", "True", "true"),
            ("js", "const", "interface"), ("javascript", "function", "def"),
            ("tsx", "interface", "func"), ("typescript", "readonly", "def"),
            ("json", "null", "let"), ("sh", "echo", "func"), ("bash", "fi", "def")
        ] {
            let source = "\(keyword) \(ordinary) \"👋🏽\" 42  "
            let light = CodeStyle.format(source, language: language, dark: false)
            let dark = CodeStyle.format(source, language: language, dark: true)
            XCTAssertEqual(light.string, source)
            XCTAssertNotEqual(try color(light, keyword), try color(dark, keyword), language)
            XCTAssertEqual(try color(light, ordinary), .labelColor, language)
            XCTAssertNotEqual(try color(light, "👋🏽"), try color(light, "42"), language)
        }
    }

    func testTranscriptPreservesCommentsAndEscapedStrings() throws {
        let source = #"const a = "a\" // b"; /* return"# + "\ntrue */ 42  "
        let blocks = MarkdownDocument("```js example\n\(source)\n```", dark: false).blocks
        guard case let .code(_, body)? = blocks.first else { return XCTFail("Expected code") }
        XCTAssertEqual(body.string, source)
        XCTAssertEqual(try color(body, "//"), try color(body, "\"a"))
        XCTAssertEqual(try color(body, "true"), .secondaryLabelColor)
        XCTAssertNotEqual(try color(body, "42"), .secondaryLabelColor)
    }

    func testPlainFallback() throws {
        for (language, source) in [("unsupported", "let x = 42"), ("", "let x = 42"),
                                   ("swift", "let " + String(repeating: "x", count: 64_000)),
                                   ("py", String(repeating: "def ", count: 4097))] {
            let body = CodeStyle.format(source, language: language, dark: false)
            XCTAssertEqual(body.string, source)
            var range = NSRange()
            XCTAssertEqual(body.attribute(.foregroundColor, at: 0, effectiveRange: &range) as? NSColor, .labelColor)
            XCTAssertEqual(range.length, body.length)
        }
    }

    @MainActor
    func testComposerProjectsColorsWithoutChangingSourceOrSelection() throws {
        _ = NSApplication.shared
        let editor = NSTextView(frame: .zero)
        let storage = try XCTUnwrap(editor.textStorage)
        for ending in ["", "\n```\n\n`def`"] {
            let source = "👋🏽\n```py extra\ndef foo(): # comment  " + ending
            editor.string = source
            let selection = (source as NSString).range(of: "foo")
            editor.setSelectedRange(selection)
            ComposerMarkdown.refresh(editor)
            XCTAssertEqual(editor.string, source)
            XCTAssertEqual(editor.selectedRange(), selection)
            XCTAssertNotEqual(try color(storage, "def"), try color(storage, "foo"))
            XCTAssertEqual(try color(storage, "py"), .labelColor)
            XCTAssertNotNil(storage.attribute(.backgroundColor, at: selection.location, effectiveRange: nil))
            let spaces = (source as NSString).range(of: "  ")
            XCTAssertTrue(try XCTUnwrap(storage.attribute(.font, at: spaces.location, effectiveRange: nil) as? NSFont).isFixedPitch)
        }
    }
}

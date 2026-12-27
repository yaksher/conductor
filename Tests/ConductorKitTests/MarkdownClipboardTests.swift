import AppKit
import XCTest
@testable import ConductorKit

final class MarkdownClipboardTests: XCTestCase {
    func testSpreadsheetRoundTrip() throws {
        let grid = "Name\tQty\tNotes\r\nTea\t\tA|B\r\n🥐\t3\t**fresh**\r\n"
        let markdown = try XCTUnwrap(MarkdownTableClipboard.markdown(grid, explicit: false))
        guard case let .table(body, columns)? = MarkdownDocument(markdown, dark: false).blocks.first else {
            return XCTFail("Missing rendered table")
        }
        XCTAssertEqual(columns, 3)
        XCTAssertEqual(MarkdownTableClipboard.tabularText(body, columns: columns),
                       "Name\tQty\tNotes\nTea\t\tA|B\n🥐\t3\t**fresh**")
    }

    func testQuotedCellsAndPlainTextFallback() {
        XCTAssertEqual(MarkdownTableClipboard.markdown("A\t\"quoted \"\"text\"\"\nnext\"", explicit: true),
                       "| A | quoted \"text\" next |\n| --- | --- |")
        for source in ["a\tb", "\tfirst\n\tsecond", "a\tb\nc", "a\tb\nc\t\"missing", "plain"] {
            XCTAssertNil(MarkdownTableClipboard.markdown(source, explicit: false), source)
        }
    }

    @MainActor
    func testInsertTableReplacesOnlyTheSelectedText() throws {
        _ = NSApplication.shared
        let editor = ComposerEditor.Editor(frame: .zero)
        editor.isRichText = false
        editor.string = "Before📋After"
        editor.setSelectedRange((editor.string as NSString).range(of: "📋"))
        let table = try XCTUnwrap(MarkdownTableClipboard.markdown("Title\tValue\nOne\t1", explicit: true))
        editor.insertTable(table)
        XCTAssertEqual(editor.string, "Before\n\n" + table + "\n\nAfter")
    }

    @MainActor
    func testOnlyExplicitShellLanguagesAreEligible() {
        for language in ["bash", "ZSH", "sh", "shell"] {
            XCTAssertTrue(TranscriptMarkdown.canReviewShell(language: language, source: "echo ok"))
        }
        for language in ["", "Code", "console", "swift", "python", "bash-script"] {
            XCTAssertFalse(TranscriptMarkdown.canReviewShell(language: language, source: "echo ok"))
        }
        XCTAssertFalse(TranscriptMarkdown.canReviewShell(language: "sh", source: " \n"))
    }
}

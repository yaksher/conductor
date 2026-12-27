import XCTest
import AppKit
import SwiftUI
@testable import ConductorCore
@testable import ConductorKit

final class RenderingTests: XCTestCase {
    private func prose(_ markdown: String) throws -> NSAttributedString {
        let document = MarkdownDocument(markdown, dark: false)
        guard case let .prose(body)? = document.blocks.first else {
            XCTFail("Expected native prose")
            return NSAttributedString()
        }
        return body
    }

    func testHeadingsStylesLinksAndNestedLists() throws {
        let value = try prose("""
        # Title

        **Bold** *italic* ~~gone~~ `let x`

        - [x] Done
        - [ ] Review
          1. Nested

        [Open](https://example.com/)
        """)
        let string = value.string as NSString
        func attribute<T>(_ name: NSAttributedString.Key, _ text: String, _: T.Type) throws -> T {
            let i = string.range(of: text).location
            guard i != NSNotFound else { throw NSError(domain: "Missing \(text)", code: 1) }
            return try XCTUnwrap(value.attribute(name, at: i, effectiveRange: nil) as? T)
        }
        XCTAssertEqual(try attribute(.font, "Title", NSFont.self).pointSize, 21)
        XCTAssertEqual(try attribute(.font, "Bold", NSFont.self).pointSize, 14)
        XCTAssertTrue(try attribute(.font, "italic", NSFont.self).fontDescriptor.symbolicTraits.contains(.italic))
        XCTAssertTrue(try attribute(.font, "let x", NSFont.self).isFixedPitch)
        XCTAssertEqual(try attribute(.strikethroughStyle, "gone", Int.self), 1)
        XCTAssertTrue(value.string.contains("☑\tDone"))
        XCTAssertTrue(value.string.contains("☐\tReview"))
        XCTAssertTrue(value.string.contains("1.\tNested"))
        XCTAssertGreaterThan(try attribute(.paragraphStyle, "Nested", NSParagraphStyle.self).headIndent,
                             try attribute(.paragraphStyle, "Review", NSParagraphStyle.self).headIndent)
        XCTAssertEqual(try attribute(.link, "Open", URL.self).host, "example.com")
        let quote = MarkdownDocument("> A quote", dark: true)
        guard case let .quote(text)? = quote.blocks.first else { return XCTFail("Missing quote") }
        XCTAssertEqual(text.string, "A quote")
    }

    func testLinksAreRoutedWithoutFetchingOrOpeningUnexpectedSchemes() throws {
        for value in ["file:///tmp/a%20b.html?query=12#L2", "file://localhost/tmp/a%20b.html"] {
            XCTAssertEqual(TranscriptLink(try XCTUnwrap(URL(string: value))), .local("/tmp/a b.html"))
        }
        XCTAssertEqual(TranscriptLink(try XCTUnwrap(URL(string: "demo/index.html#section"))), .local("demo/index.html"))
        for value in ["https://example.com/", "http://example.org", "mailto:test@example.org"] {
            let url = try XCTUnwrap(URL(string: value))
            XCTAssertEqual(TranscriptLink(url), .external(url))
        }
        for value in ["file://remote.example/a", "//remote.example/a", "javascript:run()",
                      "data:text/plain,secret", "unrecognized://path", "a%00b", "a%0Ab"] {
            XCTAssertNil(TranscriptLink(try XCTUnwrap(URL(string: value))), value)
        }
        let body = try prose("[unsafe](javascript:run) ![caption](https://example.org/pic.svg)")
        XCTAssertNil(body.attribute(.link, at: 0, effectiveRange: nil))
        XCTAssertTrue(body.string.contains("caption"))
        XCTAssertNil(body.attribute(.attachment, at: body.length - 1, effectiveRange: nil))
    }

    func testCurrencyEscapesCodeAndUnfinishedMath() throws {
        let text = #"""
        Cost $5 and $10. Escaped \$x\$ and `$A$`. Emoji 🛶 and private .
        """#
        let value = try prose(text)
        XCTAssertEqual(value.string, "Cost $5 and $10. Escaped $x$ and $A$. Emoji 🛶 and private .")
        let unfinished = try prose(#"Streaming \(x_{unfinished"#)
        XCTAssertEqual(unfinished.string, #"Streaming \(x_{unfinished"#)
        let invalid = try prose(#"Bogus $\notARealCommand{x}$."#)
        XCTAssertEqual(invalid.string, #"Bogus $\notARealCommand{x}$."#)
    }

    func testInlineCopyAndDisplayEquations() throws {
        let inline = #"a $x_1^2$ or \(\frac{\alpha}{\sqrt{2}}\) and $z$."#
        let body = try prose(inline)
        XCTAssertEqual(body.plainTranscript, inline)
        XCTAssertEqual(body.string.filter { $0 == "\u{fffc}" }.count, 3)
        let nsRange = (body.string as NSString).range(of: "\u{fffc}")
        let attachment = try XCTUnwrap(body.attribute(.attachment, at: nsRange.location, effectiveRange: nil) as? NSTextAttachment)
        XCTAssertGreaterThan(attachment.bounds.height, 10)
        XCTAssertLessThan(attachment.bounds.minY, 0)

        let formulas = [
            #"$$\int_0^1 f(x)\,dx = \sum_{i=1}^{n} \sqrt{i}$$"#,
            #"\[\begin{pmatrix} 1 & 2 \\ 3 & 4 \end{pmatrix}\]"#,
            "$$\n\\frac{a_1}{b_2}\n$$"
        ]
        for formula in formulas {
            let blocks = MarkdownDocument(formula, dark: true).blocks
            guard case let .equation(image, source)? = blocks.first else { return XCTFail(formula) }
            XCTAssertEqual(source, formula)
            XCTAssertGreaterThan(image.image.size.width, 10)
            XCTAssertGreaterThan(image.image.size.height, 16)
        }
    }

    func testCodeAndTableBlocks() throws {
        let input = #"""
        | Name | Result |
        |---|---:|
        | **One** | $x_2$ |
        | Two | OK |

        ---

        ```swift
        let price = "$5" // $x$ stays code

        print(price)
        ```
        """#
        let blocks = MarkdownDocument(input, dark: false).blocks
        XCTAssertEqual(blocks.count, 3)
        guard case let .table(table, columns)? = blocks.first,
              case .divider = blocks[1],
              case let .code(language, code) = blocks[2] else { return XCTFail("Missing table, rule or code") }
        XCTAssertEqual(columns, 2)
        XCTAssertEqual(table.plainTranscript, "Name\nResult\nOne\n$x_2$\nTwo\nOK")
        let first = try XCTUnwrap(table.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        XCTAssertTrue(first.textBlocks.first is NSTextTableBlock)
        XCTAssertEqual(language, "swift")
        XCTAssertEqual(code.string, "let price = \"$5\" // $x$ stays code\n\nprint(price)")
        let firstColor = code.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        let lastColor = code.attribute(.foregroundColor, at: code.length - 1, effectiveRange: nil) as? NSColor
        XCTAssertNotEqual(firstColor, lastColor)
    }

    func testNativeSizingSelectionAndLocalLinkClick() async throws {
        try await MainActor.run {
            let view = TranscriptTextView()
            let source = String(repeating: "Reflow **text** as space changes. ", count: 8)
            let body = try prose(source)
            view.display(body)
            XCTAssertTrue(view.isSelectable)
            XCTAssertFalse(view.isEditable)
            let narrow = view.measuredHeight(width: 160)
            let wide = view.measuredHeight(width: 600)
            XCTAssertGreaterThan(narrow, wide)
            XCTAssertGreaterThan(wide, 24)
            XCTAssertEqual(view.measuredHeight(width: 160), narrow)
            view.setSelectedRange(NSRange(location: 0, length: 6))
            let updated = try prose(source + "another word")
            view.display(updated)
            XCTAssertEqual(view.selectedRange(), NSRange(location: 0, length: 6))
            XCTAssertEqual(view.string, updated.string)
            var clicked: String?
            view.onLocalLink = { clicked = $0 }
            view.clicked(onLink: try XCTUnwrap(URL(string: "demo/test%20page.html#top")), at: 0)
            XCTAssertEqual(clicked, "demo/test page.html")
        }
    }

    @MainActor
    func testUserRowRendersCompactMarkdownAndWrapsWithinItsBubble() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let git = try GitCommand(root: root)
        try git.run(["init", "-q"])
        try git.run(["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                     "commit", "-q", "--allow-empty", "-m", "Fixture"])
        let engine = try await ProjectEngine.open(ProjectLocation(root: root, storage: root.appendingPathComponent("state")))
        let workspace = root.appendingPathComponent("checkout", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
        let demo = workspace.appendingPathComponent("demo page.html")
        try Data().write(to: demo)
        var state = await engine.snapshot().state
        let tree = Workspace(id: "wt", name: "Checkout",
                             git: GitWorkspace(path: workspace, branch: "test", base: "fixture", clonedFiles: 0))
        let worker = Agent(id: "worker", name: "Worker", path: "/main/wt/worker", role: .worker, workspaceID: tree.id)
        state.agents[worker.id] = worker
        state.workspaces.append(tree)
        let project = ProjectWindow(engine: engine, initial: ProjectSnapshot(state: state, tickets: []))
        project.lastConversation = worker.id

        var row = TranscriptItem(agentID: worker.id, kind: .user, text: "**Try** [demo](demo%20page.html#top)")
        let width: CGFloat = 420
        let host = NSHostingView(rootView: MessageRow(project: project, row: row).frame(width: width))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.isReleasedWhenClosed = false
        defer { window.close() }

        func renderedText(in view: NSView, matching expected: String) -> TranscriptTextView? {
            if let text = view as? TranscriptTextView, text.string == expected { return text }
            return view.subviews.lazy.compactMap { renderedText(in: $0, matching: expected) }.first
        }
        func waitForText(_ expected: String) async throws -> TranscriptTextView {
            let deadline = ContinuousClock.now + .seconds(3)
            repeat {
                host.layoutSubtreeIfNeeded()
                if let text = renderedText(in: host, matching: expected), text.bounds.width > 0 { return text }
                try await Task.sleep(for: .milliseconds(10))
            } while ContinuousClock.now < deadline
            return try XCTUnwrap(renderedText(in: host, matching: expected))
        }

        let short = try await waitForText("Try demo")
        XCTAssertTrue(short.isSelectable)
        XCTAssertFalse(short.isEditable)
        XCTAssertLessThan(short.bounds.width, width / 2)
        XCTAssertLessThan(short.bounds.height, 28)
        XCTAssertEqual(host.convert(short.bounds, from: short).maxX, width - 15, accuracy: 1)
        let storage = try XCTUnwrap(short.textStorage)
        let font = try XCTUnwrap(storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        XCTAssertTrue(font.fontDescriptor.symbolicTraits.contains(.bold))
        let link = try XCTUnwrap(storage.attribute(.link, at: 4, effectiveRange: nil) as? URL)
        short.clicked(onLink: link, at: 4)
        guard case let .preview(file, checkout)? = project.sheet else { return XCTFail("Expected a checkout preview") }
        XCTAssertEqual(file.path, demo.path)
        XCTAssertEqual(checkout, workspace)
        XCTAssertNil(project.error)
        project.sheet = nil
        try Data().write(to: root.appendingPathComponent("outside.html"))
        short.clicked(onLink: try XCTUnwrap(URL(string: "../outside.html")), at: 4)
        XCTAssertNil(project.sheet)
        XCTAssertNotNil(project.error)

        let shortHeight = short.bounds.height
        let sentence = "Wrap this message inside its bubble."
        row.text = Array(repeating: "**\(sentence)**", count: 12).joined(separator: " ")
        row.files = [workspace.appendingPathComponent("notes.txt")]
        host.rootView = MessageRow(project: project, row: row).frame(width: width)
        let long = try await waitForText(Array(repeating: sentence, count: 12).joined(separator: " "))
        XCTAssertGreaterThan(long.bounds.height, shortHeight * 2)
        XCTAssertGreaterThan(long.bounds.width, width / 2)
        XCTAssertLessThanOrEqual(long.bounds.width, width - 38 - 30)
        XCTAssertEqual(host.convert(long.bounds, from: long).maxX, width - 15, accuracy: 1)
        XCTAssertEqual(try XCTUnwrap(long.textContainer).size.width, long.bounds.width, accuracy: 1)
    }

    func testBlankTableCellsAndMultilineListItemsStayAligned() throws {
        let sparse = MarkdownDocument("|a||c|\n|-|-|-|\n|A||C|\n|X|Y||", dark: false)
        guard case let .table(table, columns)? = sparse.blocks.first else { return XCTFail("Missing table") }
        XCTAssertEqual(columns, 3)
        XCTAssertEqual(table.string, "a\n \nc\nA\n \nC\nX\nY\n ")
        let items = try prose("2. alpha\n3. beta\n\n    next\n\n    5. nested\n\n   rest")
        XCTAssertEqual(items.string, "2.\talpha\n3.\tbeta\nnext\n5.\tnested\nrest")
    }

    func testCacheKeepsCompleteDocumentsButSeparatesAppearance() async {
        let renderer = MarkdownRenderer()
        let text = String(repeating: "Small **paragraph** with a list.\n\n- 🥝\n- 🫐\n\n", count: 80)
        let first = await renderer.render(text, dark: true, streaming: false)
        let again = await renderer.render(text, dark: true, streaming: false)
        let light = await renderer.render(text, dark: false, streaming: false)
        XCTAssertTrue(first === again)
        XCTAssertFalse(first === light)
    }

    func testLongStreamsReuseFinishedProseWithoutSplittingCodeOrMath() async throws {
        let renderer = MarkdownRenderer()
        let paragraph = String(repeating: "Testing **current** state.\n\n", count: 200)
        let code = String(repeating: "print('hello')\n\n", count: 350)
        let expression = #"\[\frac{a}{b}\]"#
        let input = paragraph + "~~~python\n" + code + "~~~\n\n" + expression + "\n\nLast"
        let original = await renderer.render(input, dark: false, streaming: true)
        let revision = await renderer.render(input + " line", dark: false, streaming: true)
        guard case let .prose(first)? = original.blocks.first,
              case let .prose(next)? = revision.blocks.first,
              case let .prose(tail)? = revision.blocks.last else { return XCTFail("Missing text") }
        XCTAssertTrue(first === next)
        XCTAssertTrue(tail.string.hasSuffix("Last line"))
        let codeBlocks = revision.blocks.compactMap { block -> String? in
            if case let .code(_, body) = block { return body.string }
            return nil
        }
        XCTAssertEqual(codeBlocks, [String(code.dropLast())])
        let formulas = revision.blocks.compactMap { block -> String? in
            if case let .equation(_, source) = block { return source }
            return nil
        }
        XCTAssertEqual(formulas, [expression])
    }
}

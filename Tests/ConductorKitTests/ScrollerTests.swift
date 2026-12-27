import AppKit
import SwiftUI
import XCTest
@testable import ConductorKit

@MainActor private struct EditorFixture: View {
    let draft: Draft
    @State private var height: CGFloat = 45

    var body: some View {
        @Bindable var draft = draft
        VStack(spacing: 0) {
            PlainTextEditor(text: $draft.text).frame(height: 90)
            ComposerEditor(draft: draft, placeholder: "Message", height: $height) { _ in }
                .frame(height: height)
            OverflowScrollView {
                Text(verbatim: draft.text).frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: 90)
            Spacer(minLength: 0)
        }
    }
}

final class ScrollerTests: XCTestCase {
    @MainActor
    func testLegacyScrollbarsOnlyAppearWithOverflow() async throws {
        _ = NSApplication.shared
        let draft = Draft()
        let host = NSHostingView(rootView: EditorFixture(draft: draft))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 410, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.isReleasedWhenClosed = false
        defer { window.close() }
        func allScrollViews(_ view: NSView) -> [NSScrollView] {
            if let scroll = view as? NSScrollView { return [scroll] }
            return view.subviews.flatMap { allScrollViews($0) }
        }
        func layout() async throws {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
        }
        try await layout()
        let scrolls = allScrollViews(host)
        XCTAssertGreaterThanOrEqual(scrolls.count, 2)
        for scroll in scrolls { scroll.scrollerStyle = .legacy }
        let composer = try XCTUnwrap(scrolls.first { $0.documentView is ComposerEditor.Editor })
        let context = try XCTUnwrap(scrolls.first { $0.documentView is NSTextView && $0 !== composer })
        func check(_ scrolling: Bool, file: StaticString = #filePath, line: UInt = #line) {
            for scroll in scrolls {
                let visibleTrack = scroll.hasVerticalScroller && scroll.verticalScroller?.isHidden == false
                let name = String(describing: type(of: scroll.documentView ?? scroll))
                XCTAssertEqual(visibleTrack, scrolling, name, file: file, line: line)
            }
            XCTAssertEqual(composer.hasVerticalScroller, scrolling, file: file, line: line)
            XCTAssertTrue(context.autohidesScrollers, file: file, line: line)
        }
        try await layout()
        check(false)
        draft.text = "A short line"
        try await layout()
        check(false)
        draft.text = String(repeating: "A line of text\n", count: 200)
        try await layout()
        check(true)
        XCTAssertTrue(composer.documentView!.bounds.height > composer.contentSize.height)
        draft.text = ""
        try await layout()
        check(false)
    }
}

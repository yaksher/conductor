import AppKit
import SwiftUI

/// Let macOS use its normal indicators on axes that can scroll. A legacy
/// (always-visible) scrollbar otherwise leaves an empty gutter on short pages.
struct OverflowScrollView<Content: View>: View {
    private var axes: Axis.Set
    private var content: Content
    @State private var overflow: Axis.Set = []

    init(_ axes: Axis.Set = .vertical, @ViewBuilder content: () -> Content) {
        self.axes = axes
        self.content = content()
    }

    var body: some View {
        if #available(macOS 15, *) {
            ScrollView(axes) { content }
                .scrollBounceBehavior(.basedOnSize, axes: axes)
                .scrollIndicators(overflow.contains(.vertical) ? .automatic : .hidden, axes: .vertical)
                .scrollIndicators(overflow.contains(.horizontal) ? .automatic : .hidden, axes: .horizontal)
                .onScrollGeometryChange(for: Axis.Set.self) { geometry in
                    var result: Axis.Set = []
                    if geometry.contentSize.height > geometry.containerSize.height + 0.5 { result.insert(.vertical) }
                    if geometry.contentSize.width > geometry.containerSize.width + 0.5 { result.insert(.horizontal) }
                    return result.intersection(axes)
                } action: { _, value in overflow = value }
        } else {
            ScrollView(axes) { content.background(LegacyScrollerSetup()) }
                .scrollBounceBehavior(.basedOnSize, axes: axes)
        }
    }
}

private struct LegacyScrollerSetup: NSViewRepresentable {
    final class Attachment: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            enclosingScrollView?.autohidesScrollers = true
        }
    }
    func makeNSView(context: Context) -> Attachment { Attachment() }
    func updateNSView(_ view: Attachment, context: Context) {}
}

/// Plain NSTextView gives prompt, context, and ticket editors the same native
/// undo and IME behavior as the composer. No empty scroller beside short text.
struct PlainTextEditor: NSViewRepresentable {
    @Binding var text: String
    var label: String = "Text"

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var binding: Binding<String>
        init(_ binding: Binding<String>) { self.binding = binding }
        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView, !editor.hasMarkedText() else { return }
            binding.wrappedValue = editor.string
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator($text) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        if let editor = scroll.documentView as? NSTextView {
            editor.isRichText = false
            editor.drawsBackground = false
            editor.allowsUndo = true
            editor.isAutomaticQuoteSubstitutionEnabled = false
            editor.isAutomaticDashSubstitutionEnabled = false
            editor.isAutomaticTextReplacementEnabled = false
            editor.font = NSFont.systemFont(ofSize: 13)
            editor.textColor = .labelColor
            editor.textContainerInset = NSSize(width: 0, height: 1)
            editor.delegate = context.coordinator
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.binding = $text
        guard let editor = scroll.documentView as? NSTextView else { return }
        editor.setAccessibilityLabel(label)
        guard !editor.hasMarkedText(), editor.string != text else { return }
        editor.string = text
        editor.scrollToBeginningOfDocument(nil)
    }
}

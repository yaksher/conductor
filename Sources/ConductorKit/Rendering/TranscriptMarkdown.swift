import SwiftUI
import AppKit

/// Transcript text stays native, with selectable prose and code, even when a
/// nearby message is using an interactive HTML preview.
public struct TranscriptMarkdown: View {
    private let text: String
    private let streaming: Bool
    private let compact: Bool
    private let onLocalLink: ((String) -> Void)?
    private let onRevealLocalLink: ((String) -> Void)?
    private let onRunShell: ((String) -> Void)?
    @Environment(\.colorScheme) private var scheme
    @StateObject private var presentation = MarkdownPresentation()

    public init(text: String, streaming: Bool = false, compact: Bool = false,
                onLocalLink: ((String) -> Void)? = nil) {
        self.init(text: text, streaming: streaming, compact: compact, onLocalLink: onLocalLink, onRevealLocalLink: nil)
    }

    init(text: String, streaming: Bool, compact: Bool,
         onLocalLink: ((String) -> Void)?, onRevealLocalLink: ((String) -> Void)?,
         onRunShell: ((String) -> Void)? = nil) {
        self.text = text
        self.streaming = streaming
        self.compact = compact
        self.onLocalLink = onLocalLink
        self.onRevealLocalLink = onRevealLocalLink
        self.onRunShell = onRunShell
    }

    public var body: some View {
        let input = MarkdownInput(source: text, dark: scheme == .dark, streaming: streaming)
        VStack(alignment: .leading, spacing: 11) {
            if let blocks = presentation.blocks {
                ForEach(blocks.indices, id: \.self) { i in
                    block(blocks[i])
                }
            } else {
                Color.clear.frame(height: 19).accessibilityHidden(true)
            }
        }
        .frame(maxWidth: compact ? nil : .infinity, alignment: .leading)
        .onAppear { presentation.update(input) }
        .onChange(of: input) { _, input in presentation.update(input) }
        .onDisappear { presentation.cancel() }
    }

    static func canReviewShell(language: String, source: String) -> Bool {
        ["bash", "sh", "zsh", "shell"].contains(language.lowercased()) &&
            !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @ViewBuilder private func block(_ item: MarkdownDocument.Block) -> some View {
        switch item {
        case .prose(let text):
            NativeText(value: text, onLocalLink: onLocalLink, onRevealLocalLink: onRevealLocalLink, compact: compact)
        case .quote(let text):
            NativeText(value: text, onLocalLink: onLocalLink, onRevealLocalLink: onRevealLocalLink, compact: compact)
                .padding(.leading, 13)
                .overlay(alignment: .leading) {
                    Capsule().fill(.tertiary).frame(width: 2.5)
                }
        case .divider:
            Divider().padding(.vertical, 2)
        case let .table(text, columns):
            let minimumWidth = min(CGFloat(columns) * 106, 4096)
            VStack(alignment: .trailing, spacing: 5) {
                CopyBlock(table: true) { MarkdownTableClipboard.tabularText(text, columns: columns) }
                ViewThatFits(in: .horizontal) {
                    NativeText(value: text, onLocalLink: onLocalLink, onRevealLocalLink: onRevealLocalLink, inset: 1)
                        .frame(minWidth: minimumWidth, maxWidth: .infinity)
                    OverflowScrollView(.horizontal) {
                        NativeText(value: text, onLocalLink: onLocalLink, onRevealLocalLink: onRevealLocalLink, inset: 1)
                            .frame(width: minimumWidth)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
            }
        case let .code(language, body):
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(verbatim: language)
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    if let onRunShell, !streaming, presentation.renderedSource == text,
                       Self.canReviewShell(language: language, source: body.string) {
                        Button { onRunShell(body.string) } label: {
                            Label("Run", systemImage: "play")
                                .font(.system(size: 11.5))
                        }
                        .buttonStyle(.plain)
                        .help("Review command before running")
                    }
                    CopyBlock { body.string }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                Divider().opacity(0.6)
                NativeText(value: body, onLocalLink: nil)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 11)
            }
            .background(.primary.opacity(0.037), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.09)))
        case let .equation(formula, source):
            GeometryReader { geometry in
                OverflowScrollView(.horizontal) {
                    Image(nsImage: formula.image)
                        .frame(minWidth: geometry.size.width)
                        .accessibilityLabel(Text(verbatim: source))
                        .contextMenu {
                            Button("Copy LaTeX") { copyText(source) }
                        }
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            .frame(height: formula.image.size.height + 5)
        }
    }
}

private struct MarkdownInput: Equatable {
    let source: String
    let dark: Bool
    let streaming: Bool
}

/// A fast producer can replace the pending snapshot without cancelling work
/// in flight. Continuous streaming therefore cannot starve rendering.
@MainActor private final class MarkdownPresentation: ObservableObject {
    @Published private(set) var blocks: ArraySlice<MarkdownDocument.Block>?
    private(set) var renderedSource: String?
    private var pending: MarkdownInput?
    private var task: Task<Void, Never>?

    // Scrolling a row out of the mounted strip also releases its queued
    // streaming snapshot and stops materializing offscreen text views.
    func cancel() {
        task?.cancel()
        task = nil
        pending = nil
    }

    func update(_ input: MarkdownInput) {
        pending = input
        guard task == nil else { return }
        task = Task {
            while !Task.isCancelled, let request = pending {
                pending = nil
                let result = await MarkdownRenderer.shared.render(
                    request.source, dark: request.dark, streaming: request.streaming
                )
                guard !Task.isCancelled else { return }
                if pending == nil || request.streaming {
                    // Materialize very long histories over several frames. A
                    // nested LazyVStack cannot report the full message height.
                    var count = blocks?.count ?? 0
                    let batch = request.source.utf8.count > 16_384 ? 2 : result.blocks.count
                    repeat {
                        count = min(count + batch, result.blocks.count)
                        renderedSource = request.streaming ? nil : request.source
                        blocks = result.blocks.prefix(count)
                        if count == result.blocks.count { break }
                        try? await Task.sleep(for: .milliseconds(12))
                    } while !Task.isCancelled && pending == nil
                }
                if request.streaming { try? await Task.sleep(for: .milliseconds(32)) }
            }
            if !Task.isCancelled { task = nil }
        }
    }
}

private struct CopyBlock: View {
    var table = false
    let source: () -> String
    private var action: String { table ? "Copy table" : "Copy code" }
    @State private var copied = false

    var body: some View {
        Button {
            copied = copyText(source(), table: table)
        } label: {
            Label(copied ? "Copied" : table ? "Copy table" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(copied ? "Copied" : action)
        .help(table ? "Copy table for spreadsheets" : action)
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .milliseconds(1400))
            copied = false
        }
    }
}

@discardableResult
@MainActor private func copyText(_ value: String, table: Bool = false) -> Bool {
    let board = NSPasteboard.general
    board.clearContents()
    if table { board.setString(value, forType: .tabularText) }
    return board.setString(value, forType: .string)
}

private struct NativeText: NSViewRepresentable {
    let value: NSAttributedString
    let onLocalLink: ((String) -> Void)?
    var onRevealLocalLink: ((String) -> Void)?
    var inset: CGFloat = 0
    var compact = false

    func makeNSView(context: Context) -> TranscriptTextView {
        TranscriptTextView()
    }

    func updateNSView(_ view: TranscriptTextView, context: Context) {
        view.onLocalLink = onLocalLink
        view.onRevealLocalLink = onRevealLocalLink
        view.display(value)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: TranscriptTextView, context: Context) -> CGSize? {
        if compact {
            let width = min(proposal.width ?? .infinity, nsView.idealTextWidth())
            return CGSize(width: width, height: nsView.measuredHeight(width: width))
        }
        guard let width = proposal.width, width.isFinite else { return nil }
        return CGSize(width: width, height: nsView.measuredHeight(width: width - inset))
    }
}

/// Deliberately use a TextKit 1 stack. NSTextTableBlock, NSTextAttachment
/// baselines and the layout used to measure a selection all stay in sync.
final class TranscriptTextView: NSTextView, NSTextViewDelegate {
    var onRevealLocalLink: ((String) -> Void)?
    var onLocalLink: ((String) -> Void)?
    private var displayed: NSAttributedString?
    private var lastSize: CGSize?
    private var idealWidth: CGFloat?

    init() {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        let container = NSTextContainer(containerSize: CGSize(width: 400, height: CGFloat.greatestFiniteMagnitude))
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        super.init(frame: .zero, textContainer: container)
        delegate = self
        isEditable = false
        isSelectable = true
        isRichText = true
        isHorizontallyResizable = false
        isVerticallyResizable = false
        drawsBackground = false
        allowsUndo = false
        textContainerInset = .zero
        container.lineFragmentPadding = 0
        container.widthTracksTextView = false
        container.heightTracksTextView = false
        usesAdaptiveColorMappingForDarkAppearance = false
        isAutomaticDataDetectionEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isContinuousSpellCheckingEnabled = false
        linkTextAttributes = [.foregroundColor: NSColor.linkColor, .cursor: NSCursor.pointingHand]
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Create using init()") }

    func display(_ value: NSAttributedString) {
        guard displayed !== value, let storage = textStorage else { return }
        if let displayed, displayed.isEqual(to: value) { return }
        let selection = selectedRange()
        // The common case while a reply is streaming. Preserve laid out text
        // and any selection the user made while the response was arriving.
        if let displayed, value.length > displayed.length,
           value.attributedSubstring(from: NSRange(location: 0, length: displayed.length)).isEqual(to: displayed) {
            storage.append(value.attributedSubstring(from: NSRange(
                location: displayed.length, length: value.length - displayed.length
            )))
        } else {
            storage.setAttributedString(value)
        }
        if selection.location != NSNotFound, selection.length > 0, NSMaxRange(selection) <= value.length {
            setSelectedRange(selection)
        }
        displayed = value
        lastSize = nil
        idealWidth = nil
        invalidateIntrinsicContentSize()
    }

    func idealTextWidth() -> CGFloat {
        if let idealWidth { return idealWidth }
        let unbounded = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        let bounds = displayed?.boundingRect(with: unbounded, options: .usesLineFragmentOrigin) ?? .zero
        let width = ceil(bounds.width)
        idealWidth = width
        return width
    }

    func measuredHeight(width: CGFloat) -> CGFloat {
        guard let container = textContainer, let layoutManager else { return 0 }
        let width = max(16, floor(width))
        if let lastSize, lastSize.width == width { return lastSize.height }
        container.containerSize = CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: container)
        let height = max(16, ceil(layoutManager.usedRect(for: container).maxY) + 1)
        lastSize = CGSize(width: width, height: height)
        return height
    }

    override func clicked(onLink link: Any, at charIndex: Int) {
        guard let url = link as? URL, let link = TranscriptLink(url) else { return }
        switch link {
        case .external(let url): NSWorkspace.shared.open(url)
        case .local(let path): onLocalLink?(path)
        }
    }

    // Keep AppKit's generic Open Link action from bypassing local file checks.
    func textView(_ view: NSTextView, menu: NSMenu, for event: NSEvent, at charIndex: Int) -> NSMenu? {
        guard let storage = textStorage, (0..<storage.length).contains(charIndex),
              let url = storage.attribute(.link, at: charIndex, effectiveRange: nil) as? URL,
              case let .local(path) = TranscriptLink(url) else { return menu }
        let local = NSMenu()
        func add(_ title: String, _ action: Selector) {
            let item = local.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = path
        }
        if onLocalLink != nil { add("Open Link", #selector(openLinkItem)) }
        if onRevealLocalLink != nil { add("Show in Finder", #selector(revealLinkItem)) }
        add("Copy Path", #selector(copyLinkItem))
        return local
    }

    @objc private func openLinkItem(_ item: NSMenuItem) {
        if let path = item.representedObject as? String { onLocalLink?(path) }
    }

    @objc private func revealLinkItem(_ item: NSMenuItem) {
        if let path = item.representedObject as? String { onRevealLocalLink?(path) }
    }

    @objc private func copyLinkItem(_ item: NSMenuItem) {
        if let path = item.representedObject as? String { copyText(path) }
    }

    override func copy(_ sender: Any?) {
        guard let textStorage, selectedRange().length > 0 else { return }
        copyText(textStorage.attributedSubstring(from: selectedRange()).plainTranscript)
    }
}

extension NSAttributedString {
    /// Preserve LaTeX delimiters on copy instead of returning object markers.
    var plainTranscript: String {
        var result = ""
        enumerateAttribute(.formulaSource, in: NSRange(location: 0, length: length)) { source, range, _ in
            if let source = source as? String {
                result += String(repeating: source, count: range.length)
            } else {
                result += (string as NSString).substring(with: range)
            }
        }
        return result
    }
}

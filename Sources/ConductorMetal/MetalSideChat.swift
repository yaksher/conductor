import AppKit
import ConductorCore

enum MetalSideChatAction {
    case toggle, hide, new, message(TranscriptItem), show(UUID), list, discard
    case context, send, stop, retry, model, fast, copy(UUID)
}

extension SideChat {
    static let truncation = "\n[… message truncated for side chat]"

    static func quoted(_ text: String) -> String {
        guard text.utf8.count > maxContextBytes else { return text }
        var bytes = text.utf8.prefix(maxContextBytes - truncation.utf8.count)
        while !bytes.isEmpty {
            if let prefix = String(bytes: bytes, encoding: .utf8) { return prefix + truncation }
            bytes = bytes.dropLast()
        }
        return truncation
    }

    var panelTitle: String {
        guard approvalID == nil, let first = messages.first else { return title }
        return String(first.text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
            .replacingOccurrences(of: "\n", with: " ")
    }

    func displayedText(_ message: Message) -> String {
        approvalID != nil && !message.isUser ? reviewText(message.text) : message.text
    }
}

/// Private, window-local state. Never route this editor through the thread's draft,
/// undo stack, attachment handling, or submit callback.
@MainActor final class MetalSideChat: NSObject, NSTextViewDelegate {
    let editor = Input()
    let scroll = NSScrollView()
    private let undo = UndoManager()
    private var drafts = [UUID: String]()
    private(set) var selected: UUID?
    private var restoreInspector = false
    var expanded = false
    var focus = false
    var lastMessage: UUID?

    override init() {
        super.init()
        editor.isRichText = false
        editor.importsGraphics = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.drawsBackground = false
        editor.textColor = .white
        editor.insertionPointColor = .white
        editor.font = .systemFont(ofSize: 14)
        editor.textContainer?.widthTracksTextView = true
        editor.isHorizontallyResizable = false
        editor.isVerticallyResizable = true
        editor.autoresizingMask = [.width]
        editor.maxSize = NSSize(width: 10000, height: CGFloat.greatestFiniteMagnitude)
        editor.delegate = self
        editor.allowsUndo = true
        editor.setAccessibilityLabel("Side chat message")
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = editor
    }

    func undoManager(for view: NSTextView) -> UndoManager? { undo }

    func textDidChange(_ notification: Notification) {
        (scroll.superview as? Surface)?.refresh()
    }

    func show(_ id: UUID, in view: Surface) {
        if !view.sideChatVisible { restoreInspector = view.inspectorVisible }
        if selected != id {
            editor.unmarkText()
            if let selected { drafts[selected] = editor.string }
            selected = id
            editor.string = drafts.removeValue(forKey: id) ?? ""
            editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
            undo.removeAllActions()
            expanded = false
            lastMessage = nil
            view.sideChatScroll = 0
        }
        focus = true
        view.inspectorVisible = false
        view.sideChatVisible = true
        view.refresh()
    }

    func hide(in view: Surface) {
        guard view.sideChatVisible else { return }
        view.hideSideChatControls()
        view.sideChatVisible = false
        view.inspectorVisible = restoreInspector
        view.refresh()
    }

    func reconcile(_ previous: [SideChat], with chats: [SideChat], in view: Surface) {
        // The open result can precede its snapshot. Only forget observed removals.
        let removed = Set(previous.map(\.id)).subtracting(chats.map(\.id))
        for id in removed { drafts[id] = nil }
        if let selected, removed.contains(selected) {
            hide(in: view)
            self.selected = nil
            editor.string = ""
            undo.removeAllActions()
        }
    }

    var canSend: Bool {
        editor.string.utf8.count <= SideChat.maxMessageBytes &&
            !editor.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func send(_ chat: SideChat, engine: ProjectEngine, view: Surface) async throws {
        guard selected == chat.id, view.sideChatVisible, !chat.isRunning, canSend else { return }
        let body = editor.string
        editor.string = ""
        undo.removeAllActions()
        focus = true
        view.refresh()
        do { try await engine.sendSideChat(chat.id, text: body) }
        catch {
            guard view.sideChat === self else { return }
            if selected == chat.id { editor.string = body + editor.string }
            else if let draft = drafts[chat.id] { drafts[chat.id] = body + draft }
            view.refresh()
            throw error
        }
    }
}

extension Desktop {
    private func createSideChat(_ row: TranscriptItem? = nil) {
        let parent = view.current
        let filtered = view.filtered && parent.id == Agent.mainID
        guard let engine, !parent.retired, !view.preview, !view.sample,
              row == nil || (row?.agentID == parent.id && (!filtered || row?.isForUser == true)) else { return }
        let state = view.sideChat
        let title = row.map { ($0.kind == .user ? "Your message in " : "Message in ") + parent.name } ?? "New side chat"
        let context = SideChat.quoted(row?.text ?? "")
        run { [self] in
            let id = try await engine.openSideChat(title: title, context: context, parentID: parent.id, forUserOnly: filtered)
            if view.sideChat === state { state.show(id, in: view) }
        }
    }

    func handleSideChat(_ action: MetalSideChatAction) {
        let state = view.sideChat
        let chats = view.snapshot.sideChats
        let current = chats.first { $0.id == state.selected }
        switch action {
        case .hide: state.hide(in: view)
        case .toggle:
            if view.sideChatVisible { state.hide(in: view) }
            else if let chat = current ?? chats.last { state.show(chat.id, in: view) }
            else { createSideChat() }
        case .new: createSideChat()
        case .message(let row): createSideChat(row)
        case .show(let id): state.show(id, in: view)
        case .list:
            let menu = Menu()
            for (index, chat) in chats.enumerated().reversed() {
                let status = chat.isRunning ? " (replying)" : chat.error == nil ? "" : " (retry available)"
                let mark = chat.id == state.selected ? "✓ " : ""
                menu.add("\(mark)\(index + 1). " + chat.panelTitle + status) { [self] in
                    if view.sideChat === state, view.snapshot.sideChats.contains(where: { $0.id == chat.id }) {
                        state.show(chat.id, in: view)
                    }
                }
            }
            menu.add("New Side Chat") { [self] in createSideChat() }
            menu.show()
        case .context:
            state.expanded.toggle()
            view.sideChatScroll = 0
            view.refresh()
        default:
            guard let engine, view.sideChatVisible, let chat = current else { return }
            switch action {
            case .discard:
                let dialog = Dialog("Close this side chat?", "This discards the chat and draft and stops any reply. Hide the panel to keep them.")
                if dialog.show(["Close Side Chat"]) == 0 { run { await engine.closeSideChat(chat.id) } }
            case .copy(let id):
                guard let message = chat.messages.first(where: { $0.id == id }) else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(chat.displayedText(message), forType: .string)
            case .send:
                run { [self] in try await state.send(chat, engine: engine, view: view) }
            case .stop: run { await engine.cancelSideChat(chat.id) }
            case .retry: run { try await engine.retrySideChat(chat.id) }
            case .fast:
                var selection = chat.model
                selection.fastMode = selection.fastMode != true
                run { try await engine.selectSideChatModel(chat.id, selection: selection) }
            case .model:
                let menu = Menu()
                menu.add("Use project default") { [self] in
                    run { try await engine.selectSideChatModel(chat.id, selection: nil) }
                }
                menu.add("Choose model and reasoning effort…") { [self] in
                    guard let selection = chooseModel(chat.model) else { return }
                    run { try await engine.selectSideChatModel(chat.id, selection: selection) }
                }
                menu.show()
            default: break
            }
        }
    }
}

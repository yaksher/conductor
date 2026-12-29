import AppKit
import ConductorCore

enum MetalSideChatAction {
    case toggle, hide, new, message(TranscriptItem), show(UUID), list, discard
    case read(UUID?), readError
    case context, copyContext, send, stop, retry, model, fast, copy(UUID)

    var tip: String? {
        switch self {
        case .toggle: "Side chats (⌘J)"
        case .new: "New side chat (⌥⌘J)"
        case .hide: "Hide side chats"
        case .discard: "Close and discard this side chat"
        case .list: "Switch side chats"
        case .context: "Show or collapse the context sent with each message"
        case .read: "Open selectable text"
        case .readError: "Show full error"
        case .copyContext: "Copy context"
        case .send: "Send to side chat (Return)"
        case .stop: "Stop side chat reply"
        case .retry: "Retry side chat reply"
        case .model: "Side chat model and reasoning effort"
        case .fast: "Toggle Fast mode"
        case .copy: "Copy message"
        case .message: "Ask about this message"
        case .show: nil
        }
    }
}

extension ProjectSnapshot {
    func permitsSideChat(_ parentID: String) -> Bool {
        guard multiplayer.mode != .joining else { return false }
        if parentID == Agent.mainID { return !multiplayer.isRemote }
        guard let parent = state.agents[parentID] else { return false }
        return state.isCurrentMember(parent)
    }

    var visibleSideChats: [SideChat] { sideChats.filter { permitsSideChat($0.parentID) } }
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

    func selection(for option: ModelOption) -> ModelSelection {
        let effort = model.effort.flatMap { option.supports($0) ? $0 : nil }
        return .init(model: option.id, effort: effort ?? option.validDefaultEffort,
                     fastMode: option.supportsFast == true ? model.fastMode : nil)
    }

    func allowsMarkdown(_ message: Message) -> Bool {
        approvalID == nil || message.isUser
    }

    func displayedText(_ message: Message) -> String {
        allowsMarkdown(message) ? message.text : reviewText(message.text)
    }
}

/// Private, window-local state. Never route this editor through the thread's draft,
/// undo stack, attachment handling, or submit callback.
@MainActor final class MetalSideChat: NSObject, NSTextViewDelegate {
    @MainActor private struct Draft {
        let editor = Input()
        let undo = UndoManager()
        var unsent: Bool { !editor.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }
    private var draft = Draft()
    var editor: Input { draft.editor }
    let scroll = NSScrollView()
    let mentions = MetalMentionPicker()
    private var drafts = [UUID: Draft]()
    private var sending = Set<UUID>()
    var unsentDraftCount: Int { drafts.values.filter(\.unsent).count + (draft.unsent ? 1 : 0) + sending.count }
    var hasDrafts: Bool { unsentDraftCount > 0 }
    weak var reading: Dialog?
    var contextFrame = Rect.zero
    var contextOffset: CGFloat = 0
    var contextLimit: CGFloat = 0
    var composerFrame = Rect.zero
    private(set) var selected: UUID?
    private var restoreInspector = false
    var expanded = false
    var focus = false
    var lastMessage: UUID?

    override init() {
        super.init()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        installEditor()
    }

    private func installEditor() {
        editor.isRichText = false
        editor.importsGraphics = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.drawsBackground = false
        editor.textColor = ink.native
        editor.insertionPointColor = ink.native
        editor.font = .systemFont(ofSize: 14)
        editor.textContainer?.widthTracksTextView = true
        editor.isHorizontallyResizable = false
        editor.isVerticallyResizable = true
        editor.autoresizingMask = [.width]
        editor.maxSize = NSSize(width: 10000, height: CGFloat.greatestFiniteMagnitude)
        editor.delegate = self
        editor.allowsUndo = true
        editor.setAccessibilityLabel("Side chat message")
        MetalComposerMarkdown.refresh(editor)
        scroll.documentView = editor
    }

    func undoManager(for view: NSTextView) -> UndoManager? { view === editor ? draft.undo : nil }

    func textDidChange(_ notification: Notification) {
        MetalComposerMarkdown.refresh(editor)
        updateMentions()
        (scroll.superview as? Surface)?.refresh()
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        updateMentions()
    }

    private func updateMentions() {
        guard let surface = scroll.superview as? Surface, surface.sideChat === self,
              surface.sideChatVisible, surface.window?.firstResponder === editor,
              let chat = surface.snapshot.visibleSideChats.first(where: { $0.id == selected }) else { return }
        surface.updateMentions(mentions, editor: editor, agentID: chat.parentID)
    }

    func show(_ id: UUID, in view: Surface) {
        if !view.sideChatVisible { restoreInspector = view.inspectorVisible }
        if selected != id {
            editor.unmarkText()
            view.hideSideChatControls()
            if let selected { drafts[selected] = draft }
            selected = id
            draft = drafts.removeValue(forKey: id) ?? Draft()
            installEditor()
            contextOffset = 0
            expanded = false
            lastMessage = nil
            view.sideChatScroll = 0
        }
        focus = true
        view.human.split = nil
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
        for id in removed { drafts[id] = nil; sending.remove(id) }
        if let active = chats.first(where: { $0.id == selected }), !view.snapshot.permitsSideChat(active.parentID) {
            hide(in: view)
        }
        if let selected, removed.contains(selected) {
            hide(in: view)
            self.selected = nil
            draft = Draft()
            installEditor()
        }
    }

    var canSend: Bool {
        guard let selected else { return false }
        return !sending.contains(selected) && editor.string.utf8.count <= SideChat.maxMessageBytes && draft.unsent
    }

    func send(_ chat: SideChat, engine: ProjectEngine, view: Surface) async throws {
        guard view.sideChat === self, selected == chat.id, view.sideChatVisible, !view.reconnecting,
              view.snapshot.visibleSideChats.contains(where: { $0.id == chat.id && !$0.isRunning }), canSend else { return }
        sending.insert(chat.id)
        defer {
            sending.remove(chat.id)
            if view.sideChat === self { view.refresh() }
        }
        let body = editor.string
        editor.string = ""
        MetalComposerMarkdown.refresh(editor)
        draft.undo.removeAllActions()
        mentions.dismiss()
        focus = true
        view.refresh()
        do { try await engine.sendSideChat(chat.id, text: body) }
        catch {
            if let target = selected == chat.id ? draft : drafts[chat.id] {
                target.editor.string = body + target.editor.string
                MetalComposerMarkdown.refresh(target.editor)
                target.undo.removeAllActions()
            }
            guard view.sideChat === self else { return }
            throw error
        }
    }
}

extension Desktop {
    private func readSideText(_ body: String, title: String) {
        let dialog = Dialog(title, icon: "text.quote", width: 590)
        dialog.text(body, height: 300)
        view.sideChat.reading = dialog
        dialog.present(close: "Done", parent: view.window) { _ in }
    }

    private func createSideChat(_ row: TranscriptItem? = nil) {
        let parent = view.current
        let filtered = view.filtered && parent.id == Agent.mainID
        guard let engine, view.snapshot.permitsSideChat(parent.id), !parent.retired, !view.preview, !view.sample,
              row == nil || (row?.agentID == parent.id && (!filtered || row?.isForUser == true)) else { return }
        let state = view.sideChat
        let title = row.map { ($0.kind == .user ? "Your message in " : "Message in ") + parent.name } ?? "New side chat"
        let context = SideChat.quoted(row?.text ?? "")
        run { [self] in
            let id = try await engine.openSideChat(title: title, context: context, parentID: parent.id, forUserOnly: filtered)
            if view.sideChat === state, view.snapshot.permitsSideChat(parent.id) { state.show(id, in: view) }
        }
    }

    func handleSideChat(_ action: MetalSideChatAction) {
        let state = view.sideChat
        let chats = view.snapshot.visibleSideChats
        let current = chats.first { $0.id == state.selected }
        switch action {
        case .hide: state.hide(in: view)
        case .toggle:
            if view.sideChatVisible { state.hide(in: view) }
            else if let chat = current ?? chats.last { state.show(chat.id, in: view) }
            else { createSideChat() }
        case .new: createSideChat()
        case .message(let row): createSideChat(row)
        case .show(let id):
            if let item = view.snapshot.sideChats.first(where: { $0.id == id }),
               !view.snapshot.permitsSideChat(item.parentID) { return }
            state.show(id, in: view)
        case .list:
            let menu = Menu()
            for (index, chat) in chats.enumerated().reversed() {
                let status = chat.isRunning ? " (replying)" : chat.error == nil ? "" : " (retry available)"
                let mark = chat.id == state.selected ? "✓ " : ""
                menu.add("\(mark)\(index + 1). " + chat.panelTitle + status) { [self] in
                    if view.sideChat === state, view.snapshot.visibleSideChats.contains(where: { $0.id == chat.id }) {
                        state.show(chat.id, in: view)
                    }
                }
            }
            menu.add("New Side Chat") { [self] in createSideChat() }
            menu.show()
        case .context:
            state.expanded.toggle()
            state.contextOffset = 0
            view.refresh()
        default:
            guard let engine, view.sideChatVisible, let chat = current else { return }
            switch action {
            case .discard:
                let dialog = Dialog("Close this side chat?", "This discards the chat and draft and stops any reply. Hide the panel to keep them.")
                if dialog.show(["Close Side Chat"], cautious: true, parent: view.window) == 0,
                   view.sideChat === state, state.selected == chat.id { run { await engine.closeSideChat(chat.id) } }
            case .read(let id):
                if let id {
                    guard let message = chat.messages.first(where: { $0.id == id }) else { return }
                    readSideText(chat.displayedText(message), title: message.isUser ? "You" : "Codex")
                } else {
                    readSideText(reviewText(chat.context), title: chat.approvalID == nil ? "Message context" : "Command context")
                }
            case .readError:
                if let error = chat.error { readSideText(error, title: "Side chat error") }
            case .copyContext:
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(reviewText(chat.context), forType: .string)
            case .copy(let id):
                guard let message = chat.messages.first(where: { $0.id == id }) else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(chat.displayedText(message), forType: .string)
            case .send:
                run { [self] in try await state.send(chat, engine: engine, view: view) }
            case .stop: run { await engine.cancelSideChat(chat.id) }
            case .retry: run { try await engine.retrySideChat(chat.id) }
            case .fast:
                guard !chat.isRunning, view.snapshot.models.contains(where: {
                    $0.id == chat.model.model && $0.supportsFast == true
                }) else { return }
                var selection = chat.model
                selection.fastMode = selection.fastMode != true
                run { try await engine.selectSideChatModel(chat.id, selection: selection) }
            case .model:
                guard !chat.isRunning else { return }
                let menu = Menu()
                let choose: (ModelSelection?) -> Void = { [self] selection in
                    guard view.sideChat === state, state.selected == chat.id,
                          view.snapshot.visibleSideChats.contains(where: { $0.id == chat.id && !$0.isRunning }) else { return }
                    run { try await engine.selectSideChatModel(chat.id, selection: selection) }
                }
                let models = view.snapshot.models
                menu.add((chat.usesProjectDefault ? "✓ " : "") + "Use project default") { choose(nil) }
                for model in models {
                    let mark = !chat.usesProjectDefault && chat.model.model == model.id ? "✓ " : ""
                    menu.add(mark + model.name) { choose(chat.selection(for: model)) }
                }
                if let selected = models.first(where: { $0.id == chat.model.model }), !selected.efforts.isEmpty {
                    menu.add("Reasoning effort…") {
                        let efforts = Menu()
                        for value in selected.efforts {
                            efforts.add((value == chat.model.effort ? "✓ " : "") + value.capitalized) {
                                choose(.init(model: selected.id, effort: value, fastMode: chat.model.fastMode))
                            }
                        }
                        efforts.show()
                    }
                }
                menu.show()
            default: break
            }
        }
    }
}

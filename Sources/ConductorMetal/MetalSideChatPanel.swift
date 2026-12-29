import AppKit
import ConductorCore

extension Surface {
    func hideSideChatControls() {
        if window?.firstResponder === sideChat.editor {
            window?.makeFirstResponder(showEditor ? input : self)
        }
        sideChat.scroll.removeFromSuperview()
    }

    func drawSideChat(_ rect: Rect) {
        canvas.box(rect, 0x161b23)
        canvas.box(Rect(x: rect.minX, y: rect.minY, width: 1, height: rect.height), line)
        let x = rect.minX + 14, right = rect.maxX - 14, y = rect.minY
        badge("bubble.left.and.bubble.right", x, y+17, 16, accent)
        canvas.label("Side chats", x+23, y+16, rect.width-145, 14, ink, bold: true)
        button(Rect(x: right-90, y: y+10, width: 28, height: 28), .sideChat(.new), "", "plus")
        button(Rect(x: right-28, y: y+10, width: 28, height: 28), .sideChat(.hide), "", "xmark")
        canvas.box(Rect(x: rect.minX, y: y+48, width: rect.width, height: 1), line)
        guard let chat = snapshot.sideChats.first(where: { $0.id == sideChat.selected }) else {
            hideSideChatControls()
            return
        }
        button(Rect(x: right-59, y: y+10, width: 28, height: 28), .sideChat(.discard), "", "trash")
        button(Rect(x: x, y: y+60, width: right-x, height: 32), .sideChat(.list),
               chat.panelTitle, "chevron.up.chevron.down", fill: backplate, weight: true)
        let end = drawSideComposer(chat, rect.insetBy(dx: 14, dy: 14))
        let viewport = Rect(x: x, y: y+103, width: right-x, height: max(1, end-y-109))
        drawSideMessages(chat, viewport)
    }

    private func drawSideMessages(_ chat: SideChat, _ rect: Rect) {
        let previous = canvas.clip
        defer { canvas.clip = previous }
        canvas.clip = previous.intersection(rect)
        let x = rect.minX, width = rect.width
        let context = reviewText(chat.context)
        let preview = sideChat.expanded ? context : String(context.prefix(240))
        let contextHeight = min(sideChat.expanded ? CGFloat.greatestFiniteMagnitude : 33,
                                canvas.label(preview, 0, 0, width-20, 13, wrap: true, measure: true).height)
        let contextBox: CGFloat = context.isEmpty ? 0 : contextHeight + (chat.approvalID == nil ? 52 : 94)
        var height = contextBox
        var anchor: CGFloat = 0
        let messages = chat.messages.map { message in
            let text = chat.displayedText(message)
            let inset: CGFloat = message.isUser ? 10 : 0
            let size = canvas.label(text, 0, 0, width-2*inset, 14, wrap: true, measure: true)
            let h = size.height + 28 + 2*inset
            anchor = height
            height += h + 16
            return (message, text, inset, h)
        }
        let intro = "Codex can read messages in \(chat.parentName) and text files in its checkout, including uncommitted edits. It can’t run commands or change files."
        if messages.isEmpty {
            height += 46 + canvas.label(intro, 0, 0, width-4, 14, wrap: true, measure: true).height
        }
        if chat.isRunning { height += 28 }
        sideChatLimit = max(0, height-rect.height)
        if sideChat.lastMessage != chat.messages.last?.id {
            sideChat.lastMessage = chat.messages.last?.id
            sideChatScroll = chat.messages.last?.isUser == true ? sideChatLimit : anchor
        }
        sideChatScroll = min(sideChatScroll, sideChatLimit)
        var y = rect.minY-sideChatScroll
        if !context.isEmpty {
            let box = Rect(x: x, y: y, width: width, height: contextBox-8)
            canvas.box(box, 0x1c3436, 10)
            let title = chat.approvalID == nil ? "Message context" : "Command context"
            button(Rect(x: x, y: y, width: width, height: 30), .sideChat(.context),
                   title + (context.hasSuffix(SideChat.truncation) ? " · Truncated" : ""),
                   sideChat.expanded ? "chevron.up" : "chevron.down", tint: accent)
            let clip = canvas.clip
            canvas.clip = clip.intersection(Rect(x: x+10, y: y+32, width: width-20, height: contextHeight))
            canvas.label(preview, x+10, y+32, width-20, 13, muted, wrap: true)
            canvas.clip = clip
            if chat.approvalID != nil {
                canvas.label("Advice only. This chat closes when the request is resolved.",
                             x+10, y+contextHeight+38, width-20, 12, muted, wrap: true)
            }
            y += contextBox
        }
        if messages.isEmpty {
            canvas.label(context.isEmpty ? "Ask a separate question" : "Ask about this message",
                         x+2, y+10, width-4, 14, ink, bold: true)
            canvas.label(intro,
                         x+2, y+36, width-4, 14, muted, wrap: true)
        }
        for (message, text, inset, h) in messages {
            if message.isUser { canvas.box(Rect(x: x, y: y, width: width, height: h), 0x242d3b, 12) }
            canvas.label(message.isUser ? "YOU" : "CODEX", x+inset, y+inset+4, width-50, 11, muted, bold: true)
            button(Rect(x: rect.maxX-inset-24, y: y+inset-1, width: 24, height: 24),
                   .sideChat(.copy(message.id)), "", "doc.on.doc", tint: faint)
            canvas.label(text, x+inset, y+inset+28, width-2*inset, 14, ink, wrap: true)
            y += h+16
        }
        if chat.isRunning { canvas.label("Waiting for Codex…", x, y, width, 13, muted) }
    }

    private func drawSideComposer(_ chat: SideChat, _ rect: Rect) -> CGFloat {
        let editor = sideChat.editor, scroll = sideChat.scroll
        let x = rect.minX, width = rect.width, right = rect.maxX
        let inputWidth = width-22
        if scroll.superview == nil {
            addSubview(scroll)
            editor.send = { [weak self] _ in self?.action?(.sideChat(.send)) }
        }
        if editor.frame.width != inputWidth { editor.frame.size.width = inputWidth }
        var height: CGFloat = 45
        if let layout = editor.layoutManager, let container = editor.textContainer {
            layout.ensureLayout(for: container)
            height = min(106, max(height, ceil(layout.usedRect(for: container).height)+8))
        }
        let y = rect.maxY-height-79
        let frame = Rect(x: x+11, y: y+11, width: inputWidth, height: height)
        if scroll.frame != frame {
            scroll.frame = frame
            editor.minSize = frame.size
            editor.frame.size = CGSize(width: inputWidth, height: max(height, editor.frame.height))
        }
        if sideChat.focus {
            sideChat.focus = false
            window?.makeFirstResponder(editor)
            editor.scrollRangeToVisible(editor.selectedRange())
        }
        let box = Rect(x: x, y: y, width: width, height: height+56)
        canvas.box(box, 0x414b58, 15)
        canvas.box(box.insetBy(dx: 1, dy: 1), backplate, 14)
        if editor.string.isEmpty {
            canvas.label(chat.messages.isEmpty ? "Ask a question…" : "Ask a follow-up…", x+16, y+11, width-32, 14, muted)
        }
        let row = box.maxY-38
        let model = snapshot.models.first { $0.id == chat.model.model }
        let fast = model?.supportsFast == true
        let name = model?.name ?? chat.model.model ?? "Choose model"
        let label = name + (chat.model.effort.map { " · " + $0.capitalized } ?? "")
        button(Rect(x: x+4, y: row, width: width-(fast ? 88 : 54), height: 28),
               chat.isRunning ? nil : .sideChat(.model), label, "chevron.down", tint: muted)
        if fast {
            button(Rect(x: right-76, y: row, width: 28, height: 28), chat.isRunning ? nil : .sideChat(.fast),
                   "", "bolt.fill", tint: chat.model.fastMode == true ? accent : faint)
        }
        let enabled = chat.isRunning || sideChat.canSend
        button(Rect(x: right-39, y: row, width: 28, height: 28),
               enabled ? .sideChat(chat.isRunning ? .stop : .send) : nil, "",
               chat.isRunning ? "stop.fill" : "arrow.up", fill: enabled ? accent : faint, tint: dark)
        canvas.label("Read-only · \(chat.parentName) and its checkout", x+4, box.maxY+8, width-8, 11, muted)
        var top = y
        if editor.string.utf8.count > SideChat.maxMessageBytes {
            top -= 26
            canvas.label("Shorten your message to 16 KiB or less.", x, top, width, 12, 0xff9088)
        }
        if let error = chat.error {
            let errorHeight = canvas.label(error, 0, 0, width-65, 13, wrap: true, measure: true).height
            top -= max(34, errorHeight+12)
            canvas.label(error, x, top+4, width-65, 13, 0xf6bf7b, wrap: true)
            button(Rect(x: right-60, y: top, width: 60, height: 28), .sideChat(.retry), "Retry", tint: accent)
        }
        return top
    }
}

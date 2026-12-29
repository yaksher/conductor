import AppKit
import ConductorCore

extension Surface {
    func scrollSideChat(at point: CGPoint, delta: CGFloat) {
        if sideChat.contextFrame.contains(point), sideChat.contextLimit > 0 {
            sideChat.contextOffset = min(sideChat.contextLimit, max(0, sideChat.contextOffset-delta))
        } else {
            sideChatScroll = min(sideChatLimit, max(0, sideChatScroll-delta))
        }
    }

    func hideSideChatControls() {
        sideChat.reading?.dismiss()
        sideChat.mentions.dismiss()
        if window?.firstResponder === sideChat.editor {
            window?.makeFirstResponder(showEditor ? input : self)
        }
        sideChat.scroll.removeFromSuperview()
    }

    func drawSideChat(_ rect: Rect) {
        canvas.box(rect, MetalColor.panel)
        canvas.box(Rect(x: rect.minX, y: rect.minY, width: 1, height: rect.height), line)
        let x = rect.minX + 14, right = rect.maxX - 14, y = rect.minY
        badge("bubble.left.and.bubble.right", x, y+17, 16, accent)
        canvas.label("Side chats", x+23, y+16, rect.width-145, 14, ink, bold: true)
        button(Rect(x: right-90, y: y+10, width: 28, height: 28), .sideChat(.new), "", "plus")
        button(Rect(x: right-28, y: y+10, width: 28, height: 28), .sideChat(.hide), "", "xmark")
        canvas.box(Rect(x: rect.minX, y: y+48, width: rect.width, height: 1), line)
        guard let chat = snapshot.visibleSideChats.first(where: { $0.id == sideChat.selected }) else {
            hideSideChatControls()
            return
        }
        button(Rect(x: right-59, y: y+10, width: 28, height: 28), .sideChat(.discard), "", "trash")
        button(Rect(x: x, y: y+60, width: right-x, height: 32), .sideChat(.list),
               chat.panelTitle, "chevron.up.chevron.down", fill: backplate, weight: true)
        let end = drawSideComposer(chat, rect.insetBy(dx: 14, dy: 14))
        let top = drawSideContext(chat, Rect(x: x, y: y+103, width: right-x, height: max(0, end-y-109)))
        drawSideMessages(chat, Rect(x: x, y: top, width: right-x, height: max(1, end-top-6)))
        drawMentions(sideChat.mentions, above: sideChat.composerFrame, minY: y+50)
    }

    private func drawSideContext(_ chat: SideChat, _ rect: Rect) -> CGFloat {
        sideChat.contextFrame = .zero
        sideChat.contextLimit = 0
        let x = rect.minX, y = rect.minY, width = rect.width
        guard !chat.context.isEmpty else { return y }
        let command = chat.approvalID != nil
        let expanded = sideChat.expanded
        let source = expanded && !command
        let advice = "Advice only. This chat closes when the request is resolved."
        let footer = command ? canvas.label(advice, 0, 0, width-20, 12, wrap: true, measure: true).height+6 : 0
        let text = reviewText(chat.context)
        let preview = expanded ? text : String(text.prefix(240))
        let body = canvas.label(preview, 0, 0, width-24, 13, wrap: true, measure: true).height
        let header: CGFloat = source ? 52 : 32
        let height = min(expanded ? 106 : 33, body, max(18, rect.height-header-footer-68))
        let frame = Rect(x: x+10, y: y+header, width: width-24, height: height)
        let box = Rect(x: x, y: y, width: width, height: header+height+footer+10)
        canvas.box(box, MetalColor.brandSurface, 10)
        let title = command ? "Command context" : "Message context"
        button(Rect(x: x, y: y, width: width-32, height: 30), .sideChat(.context),
               title + (text.hasSuffix(SideChat.truncation) ? " · Truncated" : ""),
               expanded ? "chevron.up" : "chevron.down", tint: accent)
        button(Rect(x: box.maxX-30, y: y+2, width: 26, height: 26), .sideChat(.copyContext), "", "doc.on.doc", tint: muted)
        if source { canvas.label(chat.title, x+10, y+31, width-20, 12, muted) }
        hits.append((frame.intersection(canvas.clip), .sideChat(.read(nil))))
        sideChat.contextFrame = frame
        sideChat.contextLimit = expanded ? max(0, body-height) : 0
        sideChat.contextOffset = min(sideChat.contextOffset, sideChat.contextLimit)
        let clip = canvas.clip
        canvas.clip = clip.intersection(frame)
        canvas.label(preview, frame.minX, frame.minY-sideChat.contextOffset, frame.width, 13, expanded ? ink : muted, wrap: true)
        canvas.clip = clip
        if sideChat.contextLimit > 0 {
            let thumb = max(10, height*height/body)
            let position = sideChat.contextOffset/sideChat.contextLimit
            canvas.box(Rect(x: box.maxX-8, y: frame.minY+(height-thumb)*position, width: 3, height: thumb), muted, 1.5)
        }
        if command { canvas.label(advice, x+10, frame.maxY+6, width-20, 12, muted, wrap: true) }
        return box.maxY+8
    }

    private func sideMessage(_ chat: SideChat, _ message: SideChat.Message, x: CGFloat, y: CGFloat,
                             width: CGFloat, measure: Bool) -> CGSize {
        richLabel(chat.displayedText(message), x, y, width, 14, measure: measure,
                  agentID: chat.parentID, messageID: message.id,
                  style: chat.allowsMarkdown(message) ? .prose : .literal)
    }

    private func drawSideMessages(_ chat: SideChat, _ rect: Rect) {
        let previous = canvas.clip
        defer {
            canvas.clip = previous
            canvas.scrollIndicator(in: rect.insetBy(dx: -14, dy: 0), offset: sideChatScroll, limit: sideChatLimit)
        }
        canvas.clip = previous.intersection(rect)
        let x = rect.minX, width = rect.width
        var height: CGFloat = 0
        var anchor: CGFloat = 0
        let messages = chat.messages.map { message in
            let inset: CGFloat = message.isUser ? 10 : 0
            let size = sideMessage(chat, message, x: 0, y: 0, width: width-2*inset, measure: true)
            let h = size.height + 28 + 2*inset
            anchor = height
            height += h + 16
            return (message, inset, h)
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
        if messages.isEmpty {
            canvas.label(chat.context.isEmpty ? "Ask a separate question" : "Ask about this message",
                         x+2, y+10, width-4, 14, ink, bold: true)
            canvas.label(intro,
                         x+2, y+36, width-4, 14, muted, wrap: true)
        }
        for (message, inset, h) in messages {
            if message.isUser { canvas.box(Rect(x: x, y: y, width: width, height: h), MetalColor.message, 12) }
            canvas.label(message.isUser ? "YOU" : "CODEX", x+inset, y+inset+4, width-50, 11, muted, bold: true)
            button(Rect(x: rect.maxX-inset-24, y: y+inset-1, width: 24, height: 24),
                   .sideChat(.copy(message.id)), "", "doc.on.doc", tint: faint)
            let body = Rect(x: x+inset, y: y+inset+28, width: width-2*inset, height: h-2*inset-28)
            if body.intersects(canvas.clip) {
                hits.append((body.intersection(canvas.clip), .sideChat(.read(message.id))))
            }
            _ = sideMessage(chat, message, x: x+inset, y: y+inset+28, width: width-2*inset, measure: false)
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
            editor.send = { [weak self, weak editor] _ in
                guard let self, self.sideChat.editor === editor, self.sideChatVisible else { return }
                self.action?(.sideChat(.send))
            }
        }
        if editor.frame.width != inputWidth { editor.frame.size.width = inputWidth }
        var height: CGFloat = 45
        if let layout = editor.layoutManager, let container = editor.textContainer {
            layout.ensureLayout(for: container)
            height = min(106, max(height, ceil(layout.usedRect(for: container).height)+8))
        }
        let y = rect.maxY-height-79
        let frame = Rect(x: x+11, y: y+11, width: inputWidth, height: height)
        if scroll.frame != frame || editor.minSize != frame.size {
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
        sideChat.composerFrame = box
        canvas.box(box, MetalColor.border, 15)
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
        let enabled = chat.isRunning || (!reconnecting && sideChat.canSend)
        button(Rect(x: right-39, y: row, width: 28, height: 28),
               enabled ? .sideChat(chat.isRunning ? .stop : .send) : nil, "",
               chat.isRunning ? "stop.fill" : "arrow.up", fill: enabled ? accent : faint, tint: dark)
        canvas.label("Read-only · \(chat.parentName) and its checkout", x+4, box.maxY+8, width-8, 11, muted)
        var top = y
        if editor.string.utf8.count > SideChat.maxMessageBytes {
            top -= 26
            canvas.label("Shorten your message to 16 KiB or less.", x, top, width, 12, MetalColor.trouble)
        }
        if let error = chat.error {
            let errorHeight = canvas.label(error, 0, 0, width-65, 13, wrap: true, measure: true).height
            let height = min(54, errorHeight)
            top -= max(34, height+12)
            let frame = Rect(x: x, y: top+4, width: width-65, height: height)
            hits.append((frame, .sideChat(.readError)))
            let clip = canvas.clip
            canvas.clip = clip.intersection(frame)
            canvas.label(error, x, frame.minY, frame.width, 13, MetalColor.warn, wrap: true)
            canvas.clip = clip
            button(Rect(x: right-60, y: top, width: 60, height: 28), .sideChat(.retry), "Retry", tint: accent)
        }
        return top
    }
}

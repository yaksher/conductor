import AppKit
import ConductorCore

extension Surface {
    func drawHumanSidebar(_ width: CGFloat, _ y: inout CGFloat) {
        guard let directory = human.directory, directory.status != nil else { return }
        let active = human.expanded
        let unread = !active && directory.channels.contains { directory.unread($0) > 0 }
        button(Rect(x: 10, y: y, width: width-51, height: 29), .human(.toggle),
               directory.loading ? "Channels…" : "Channels", active ? "chevron.down" : "chevron.right",
               tint: unread ? accent : muted, weight: true)
        button(Rect(x: width-39, y: y, width: 28, height: 29),
               humanWritable ? .human(.create) : nil, "", "plus", tint: humanWritable ? muted : faint)
        y += 31
        guard active else { return }
        if directory.error != nil {
            button(Rect(x: 10, y: y, width: width-20, height: 29), .human(.reload), "Retry loading chats", tint: accent)
            y += 31
        } else if !directory.loading && !directory.channels.contains(where: { !$0.isDirect }) {
            canvas.label("No channels yet", 22, y+5, width-44, 12, muted)
            y += 27
        }
        for direct in [false, true] {
            let channels = directory.channels.filter { $0.isDirect == direct }
            if direct && !channels.isEmpty {
                canvas.label("Direct messages", 21, y+7, width-36, 13, muted, bold: true)
                y += 29
            }
            for channel in channels {
                defer { y += 33 }
                let primary = human.primary == channel.id
                let secondary = human.split == channel.id
                let canSplit = page == .thread || (page == .human && !primary)
                let right = width - (canSplit ? 42 : 10)
                let r = Rect(x: 10, y: y, width: right-10, height: 31)
                guard canvas.clip.intersects(r) else { continue }
                let count = directory.unread(channel)
                button(r, .human(.select(channel.id)), "", fill: primary || secondary ? MetalColor.selection : nil)
                badge(direct ? "person.circle" : "number", 21, y+8, 15, muted)
                canvas.label(channel.name, 45, y+7, right-50-(count > 0 ? 29 : 0), 13, ink, bold: count > 0)
                if count > 0 { canvas.label(count > 99 ? "99+" : String(count), right-29, y+8, 28, 12, accent, bold: true) }
                if canSplit {
                    button(Rect(x: width-40, y: y, width: 29, height: 31), .human(secondary ? .close : .beside(channel.id)),
                           "", secondary ? "xmark" : "rectangle.split.2x1", tint: secondary ? accent : muted)
                }
            }
        }
        y += 7
    }

    func drawHuman(_ rect: Rect, split: Bool) {
        let x = rect.minX+14, right = rect.maxX-14
        var top = rect.minY
        let selected = split ? human.split : human.primary
        if split {
            canvas.box(rect, MetalColor.panel)
            canvas.box(Rect(x: rect.minX, y: top, width: 1, height: rect.height), line)
            button(Rect(x: x-5, y: top+5, width: min(149,rect.width-96), height: 29),
                   .human(.switchSplit), "Switch chat", "chevron.down", tint: muted)
            if let selected {
                button(Rect(x: right-62, y: top+5, width: 29, height: 29), .human(.select(selected)), "", "rectangle", tint: muted)
            }
            button(Rect(x: right-29, y: top+5, width: 29, height: 29), .human(.close), "", "xmark", tint: muted)
            top += 39
            canvas.box(Rect(x: rect.minX, y: top, width: rect.width, height: 1), line)
        }
        var left = x
        if !split && sideWidth == 0 {
            left = max(x, windowButtonInset)
            button(Rect(x: left, y: top+13, width: 29, height: 30), .sidebar, "", "sidebar.left", tint: muted)
            left += 35
        }
        guard let directory = human.directory, let status = directory.status, let id = selected,
              let channel = directory.channels.first(where: { $0.id == id }),
              let session = directory.conversation(id) else {
            let loading = human.directory?.loading == true
            canvas.label(loading ? "Loading conversations…" : "Chat unavailable", x, top+74, rect.width-28, 17, ink, bold: true)
            if !loading {
                button(Rect(x: x, y: top+108, width: 100, height: 30), .human(.reload), "Reload", tint: accent)
                canvas.label(human.directory?.error ?? "Connect to a multiplayer session and select a conversation.",
                             x, top+154, rect.width-28, 14, muted, wrap: true)
            }
            return
        }
        human.display(session, in: self)
        let direct = channel.isDirect
        let title = direct ? channel.name : "#" + channel.name
        let visibility = direct ? "Direct message" : channel.allowsAgents ? "Shared with agents" : "People only"
        let share = status.isHost && !direct
        let compact = right-left < 330
        let shareWidth: CGFloat = share ? (compact ? 34 : 161) : 0
        let available = right-left-shareWidth-36
        canvas.label(title, left, top+10, available, 15, ink, bold: true)
        canvas.label(visibility, left, top+32, available, 12, channel.allowsAgents ? accent : muted)
        button(Rect(x: right-29, y: top+13, width: 29, height: 30), .human(.reload), "",
               session.loading || session.sharing || directory.loading ? "ellipsis" : "arrow.clockwise", tint: muted)
        if share {
            button(Rect(x: right-32-shareWidth, y: top+13, width: shareWidth, height: 30),
                   humanWritable && !session.sharing ? .human(.share(id, !channel.allowsAgents)) : nil,
                   compact ? "" : channel.allowsAgents ? "Stop Sharing" : "Share with Agents…",
                   compact ? (channel.allowsAgents ? "person.2.slash" : "person.2.badge.plus") : "",
                   fill: backplate, tint: humanWritable ? ink : muted)
        }
        top += 56
        canvas.box(Rect(x: rect.minX, y: top, width: rect.width, height: 1), line)
        var bottom = humanComposer(session, title: title, in: rect.insetBy(dx: 14, dy: 14))
        if let error = directory.error ?? session.loadError {
            bottom -= 34
            canvas.label(error, x, bottom+6, right-x-78, 13, MetalColor.trouble)
            button(Rect(x: right-74, y: bottom, width: 74, height: 28), .human(.reload), "Reload", tint: accent)
        }
        session.viewport = Rect(x: x, y: top+1, width: right-x, height: max(1, bottom-top-8))
        humanMessages(session, title: title, machine: status.machineID)
    }

    private func humanComposer(_ session: MetalHumanConversation, title: String, in rect: Rect) -> CGFloat {
        let draft = session.draft, editor = draft.editor, scroll = draft.scroll
        let id = session.id
        if scroll.superview == nil {
            addSubview(scroll)
            editor.send = { [weak self] _ in self?.action?(.human(.send(id))) }
        }
        editor.setAccessibilityLabel("Message " + title)
        let width = max(1, rect.width-62)
        if editor.frame.width != width { editor.frame.size.width = width }
        var height: CGFloat = 38
        if let layout = editor.layoutManager, let container = editor.textContainer {
            layout.ensureLayout(for: container)
            height = min(150, max(height, ceil(layout.usedRect(for: container).height)+6))
        }
        let box = Rect(x: rect.minX, y: rect.maxY-height-18, width: rect.width, height: height+18)
        canvas.box(box, MetalColor.border, 17)
        canvas.box(box.insetBy(dx: 1, dy: 1), backplate, 16)
        let frame = Rect(x: box.minX+9, y: box.minY+9, width: width, height: height)
        if scroll.frame != frame {
            scroll.frame = frame
            editor.minSize = frame.size
            editor.frame.size = CGSize(width: width, height: max(height, editor.frame.height))
        }
        if draft.wantsFocus {
            draft.wantsFocus = false
            window?.makeFirstResponder(editor)
            editor.scrollRangeToVisible(editor.selectedRange())
        }
        if draft.text.isEmpty { canvas.label("Message " + title, frame.minX+5, frame.minY, width-10, 14, muted) }
        let ready = humanWritable && draft.canSend && !draft.tooLong && !session.sending
        button(Rect(x: box.maxX-40, y: box.maxY-41, width: 31, height: 31), ready ? .human(.send(id)) : nil,
               "", session.sending ? "ellipsis" : "arrow.up", fill: ready ? accent : faint, tint: dark)
        var top = box.minY
        let warnings = [session.actionError, draft.tooLong ? "Shorten your message to 16 KiB or less." : nil,
                        humanWritable ? nil : "Sending is unavailable while disconnected or read-only."]
        for warning in warnings.compactMap({ $0 }) {
            top -= canvas.label(warning, 0, 0, rect.width, 12, wrap: true, measure: true).height + 7
            canvas.label(warning, rect.minX, top, rect.width, 12, MetalColor.warn, wrap: true)
        }
        return top
    }
}

extension Surface {
    private func humanMessages(_ session: MetalHumanConversation, title: String, machine: String) {
        let viewport = session.viewport
        let previous = canvas.clip
        canvas.clip = previous.intersection(viewport)
        defer {
            canvas.clip = previous
            canvas.scrollIndicator(in: viewport.insetBy(dx: -14, dy: 0), offset: session.offset, limit: session.limit)
        }
        let id = session.id, x = viewport.minX, width = viewport.width
        let following = session.offset >= session.limit
        var height: CGFloat = session.hasEarlier ? 52 : 14
        let rows = session.messages.map { message in
            let own = message.senderID == machine
            let inset: CGFloat = own ? 12 : 0
            let textWidth = max(1, width-24-2*inset)
            let size = richLabel(message.text, 0, 0, textWidth, measure: true)
            let rowHeight = size.height + 26 + 2*inset
            let top = height
            height += rowHeight + 16
            return (message, own, inset, textWidth, rowHeight, top)
        }
        session.limit = max(0, height-viewport.height)
        let last = session.messages.last
        if let anchor = session.anchor, let row = rows.first(where: { $0.0.sequence == anchor }) {
            session.offset = min(session.limit, row.5)
        } else if following || (session.lastSequence != last?.sequence && last?.senderID == machine) {
            session.offset = session.limit
        } else {
            session.offset = min(session.offset, session.limit)
        }
        session.anchor = nil
        session.lastSequence = last?.sequence
        let origin = viewport.minY-session.offset
        if session.hasEarlier {
            button(Rect(x: x, y: origin+8, width: min(194, width), height: 31),
                   session.paging || session.loading ? nil : .human(.earlier(id)),
                   session.paging ? "Loading…" : "Load Earlier Messages", tint: accent)
        }
        if rows.isEmpty && session.loadError == nil {
            let loading = session.loading || session.lastSequence == nil && session.task == nil
            canvas.label(loading ? "Loading…" : "No messages yet", x+8, viewport.midY-22, width-16, 16, ink, bold: true)
            if !loading { canvas.label("Start the conversation in " + title + ".", x+8, viewport.midY+5, width-16, 13, muted, wrap: true) }
        }
        for (message, own, inset, textWidth, rowHeight, top) in rows {
            let y = origin+top
            guard y+rowHeight > viewport.minY && y < viewport.maxY else { continue }
            let left = own ? x+24 : x
            let name = own ? "You" : message.senderName
            let date = message.date.formatted(.dateTime.month().day().hour().minute())
            let nameWidth = min(max(40, width-190), canvas.label(name, 0, 0, width, 12, bold: true, measure: true).width+3)
            canvas.label(name, left, y, nameWidth, 12, own ? accent : ink, bold: true)
            canvas.label(date, left+nameWidth+5, y, width-nameWidth-58, 12, muted)
            button(Rect(x: left+width-49, y: y-5, width: 24, height: 24), .human(.copy(id, message.id)), "", "doc.on.doc", tint: faint)
            if own { canvas.box(Rect(x: left, y: y+23, width: width-24, height: rowHeight-23), MetalColor.message, 15) }
            _ = richLabel(message.text, left+inset, y+23+inset, textWidth,
                          projectCommands: localWidgets, messageID: message.id)
        }
        if session.offset < session.limit {
            button(Rect(x: viewport.midX-66, y: viewport.maxY-35, width: 132, height: 30),
                   .human(.latest(id)), "Jump to Latest", fill: MetalColor.selection, tint: accent)
        } else if let last, last.sequence > session.readThrough, !canvas.clip.isEmpty {
            session.markRead(last.sequence)
            refresh()
        }
    }
}

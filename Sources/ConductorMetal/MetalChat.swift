import AppKit
import ConductorCore

@MainActor final class MetalChat {
    let mentions = MetalMentionPicker()
    var approvalCard: MetalApprovalCard?
    var reviewing = Set<UUID>()
    var responded = Set<UUID>()
    var reply: ReplyReference?
    var expanded: String?
    var offset = 0
    weak var owner: Surface?
    var imports = [String: Int]()
    var pendingAttachments: Bool {
        guard let owner else { return false }
        return imports[owner.selected, default: 0] > 0
    }
    var artifacts = [URL: ProjectArtifact]()
    var composer = Rect.zero
    let starters = [
        ("list.bullet.indent", "Plan a feature", "Break this feature into tickets with dependencies and acceptance criteria. Show me the plan before dispatching workers.\n\n"),
        ("point.3.connected.trianglepath.dotted", "Map the codebase", "Explore this repository and explain its architecture, key entry points, and how to run the tests."),
        ("arrow.triangle.branch", "Review changes", "Review the current changes and recent commits. Flag correctness issues and gaps in test coverage.")
    ]
}

extension Surface {
    func drawChat(_ rect: Rect) {
        let visible = displayed(current)
        let pending = sample || preview ? nil : snapshot.approvals.first { $0.agentID == selected }
        if chatState.approvalCard?.pending != pending {
            chatState.approvalCard = pending.map(MetalApprovalCard.init)
        }
        if !chatState.responded.isEmpty {
            chatState.responded.formIntersection(snapshot.approvals.map(\.lifetimeID))
        }
        let fresh = editable && items.items.isEmpty && visible.run == nil && pending == nil && current.failure == nil
        let width = min(fresh ? 704 : 770, max(1,rect.width-52))
        let x = floor(rect.midX-width/2)
        let conductor = current.role == .conductor
        let stacked = width < 421
        let suggestions: CGFloat = fresh && conductor ? (stacked ? 98 : 42) : 0
        var alerts = [(String, Action)]()
        if !sample && !preview {
            if editable && current.hasOlderTools && current.canStartFreshSession {
                alerts.append(("New Codex Session…  ·  This session uses an older set of project tools.",.chat(.fresh)))
            }
            if current.paused || current.failure != nil {
                let title = current.failure.map { "Retry  ·  " + $0 } ?? "Resume  ·  Thread paused"
                alerts.append((title, snapshot.connection == .ready && !snapshot.state.paused ? .chat(.resume) : .ignore))
            }
            if snapshot.connection != .ready { alerts.append((connectionInfo + "  ·  Account and connection",.retry)) }
        }
        let queue = !sample && !preview ? visible.queue : []
        let expanded = chatState.expanded == selected
        let rows = expanded ? min(queue.count,rect.height < 490 ? 1 : 3) : 0
        let alertHeight = CGFloat(alerts.count)*41 + (queue.isEmpty ? 0 : CGFloat(rows+1)*29)
        let reply = chatState.reply.flatMap { $0.canDisplay(in: selected) ? $0 : nil }
        let attachments: CGFloat = (files.isEmpty ? 0 : 57) + (reply == nil ? 0 : 48) + (chatState.pendingAttachments ? 23 : 0)
        let reviewSpace: CGFloat = pending == nil ? 0 : 136
        let available = rect.height - attachments - alertHeight - 148 - suggestions - reviewSpace
        let editor = editable ? min(editorHeight(), max(45, available)) : 0
        let composerHeight: CGFloat = editable ? editor+63+attachments : 36
        let welcomeHeight: CGFloat = conductor ? 100 : 106
        let stack = welcomeHeight+26+alertHeight+composerHeight+suggestions+15
        let top = rect.minY + max(0, floor((rect.height-stack-78)/2))
        let y = fresh ? min(top+welcomeHeight+26+alertHeight,rect.maxY-15-suggestions-composerHeight) :
            rect.maxY-composerHeight-22
        let box = Rect(x:x,y:y,width:width,height:composerHeight)
        if editable {
            drawComposer(box, editor:editor, reply:reply)
        } else {
            let title = sample ? "Stress test   ·   10,000 local messages   ·   Open a project to start chatting" :
                (preview ? "Read-only history   ·   Click to refresh" : (loading ? "Loading history…" : "Thread unavailable"))
            if remoteMode && !canControl {
                button(box,.network,"Reconnect to continue working in this thread.   Multiplayer…","network",fill:backplate,tint:muted)
            } else if current.retired, let parent = current.parentID {
                button(box,.thread(parent),current.role == .subagent ? "This subagent has finished.   Parent thread" :
                       "This worktree has been removed.   Parent thread","checkmark.circle",fill:backplate,tint:muted)
            } else {
                button(box,sample ? .open : .retry,title,sample ? "waveform" : "lock",fill:backplate,tint:muted)
            }
        }
        defer { if editable { drawMentions(chatState.mentions, above: box, minY: rect.minY) } }
        var bottom = y
        if !queue.isEmpty {
            bottom -= CGFloat(rows+1)*29
            drawQueue(queue, rows:rows, x:x, y:bottom, width:width)
        }
        if let card = chatState.approvalCard {
            let room = bottom - rect.minY - CGFloat(alerts.count) * 41 - 12
            bottom -= drawApproval(card, x: x, bottom: bottom - 9, width: width, available: room) + 9
        }
        for (title,action) in alerts.reversed() {
            bottom -= 41
            button(Rect(x:x,y:bottom,width:width,height:32),action,title,"chevron.right",fill:backplate,tint:muted)
        }
        if fresh {
            if bottom-rect.minY >= welcomeHeight {
                drawWelcome(Rect(x:x,y:bottom-26-welcomeHeight,width:width,height:welcomeHeight))
            }
            if conductor {
                var left = rect.midX - (stacked ? 75 : 210)
                for (i,starter) in chatState.starters.enumerated() {
                    let w: CGFloat = stacked ? 150 : [124,149,137][i]
                    let r = Rect(x:left,y:box.maxY+14+(stacked ? CGFloat(i)*28 : 0),width:w,height:28)
                    hits.append((r,.chat(.starter(starter.2))))
                    if r.contains(hover) { canvas.box(r,backplate,6) }
                    badge(starter.0,r.minX+10,r.minY+8,12,muted)
                    canvas.label(starter.1,r.minX+28,r.minY+6,r.width-32,12,muted)
                    if !stacked { left += w+5 }
                }
            }
            return
        }
        if visible.run != nil {
            bottom -= 28
            wave(x+3,bottom+11,0.65)
            canvas.label(visible.status,x+29,bottom+3,width-30,12,accent)
        }
        let viewport = Rect(x:x,y:rect.minY+16,width:width,height:max(0,bottom-rect.minY-41))
        let clip = canvas.clip
        canvas.clip = clip.intersection(viewport)
        items.layout(in:viewport, height:{ message($0,in:viewport,top:nil) }, draw:{ row,top,_ in
            _ = message(row,in:viewport,top:top)
        })
        if !items.following {
            button(Rect(x:viewport.midX-45,y:viewport.maxY-34,width:90,height:32),.latest,"Latest","arrow.down",fill:line)
        }
        canvas.clip = clip
        let track = Rect(x: rect.minX, y: viewport.minY, width: rect.width, height: viewport.height)
        if let frame = items.scrollIndicator?.frame(in: track) { canvas.box(frame, faint, 2) }
    }

    private func drawWelcome(_ rect: Rect) {
        func center(_ text: String, _ top: CGFloat, _ size: CGFloat, _ strong: Bool) {
            let w = canvas.label(text,0,0,rect.width,size,bold:strong,measure:true).width
            canvas.label(text,rect.midX-w/2,rect.minY+top,rect.width,size,strong ? ink : muted,bold:strong)
        }
        if current.role == .conductor {
            wave(rect.midX-24,rect.minY+25,2)
            center("What should we work on?",64,min(29,rect.width/13),true)
        } else {
            let coordinator = current.role == .coordinator
            badge(coordinator ? "square.stack.3d.up" : "arrow.triangle.branch",rect.midX-14,rect.minY,27,accent)
            center(current.name,43,26,true)
            let workspace = snapshot.state.workspaces.first { $0.id == current.workspaceID }?.name ?? projectName
            center(coordinator ? "Coordinate work across this project." : "Work in \(workspace).",86,14,false)
        }
    }

    private func editorHeight() -> CGFloat {
        if input.textContainerInset.height != 3 {
            input.textContainerInset = NSSize(width:2,height:3)
            input.textContainer?.lineFragmentPadding = 0
        }
        guard input.bounds.width > 0, let manager = input.layoutManager, let container = input.textContainer else { return 45 }
        manager.ensureLayout(forBoundingRect:Rect(x:0,y:0,width:input.bounds.width,height:212),in:container)
        let full = max(manager.usedRect(for:container).maxY,manager.extraLineFragmentRect.maxY)
        return max(45,min(200,ceil(full)+8))
    }

    private var chatPlaceholder: String {
        if snapshot.state.paused || current.paused { return "Queue a message for when work resumes…" }
        if current.automaticPause != nil { return "\(current.name) is auto-paused. Send a message to resume…" }
        if current.run != nil { return "Steer \(current.name), or press ⌘Return to queue…" }
        if current.role == .conductor { return "Ask Conductor to plan or build something…" }
        return "Message \(current.name)…"
    }

    private func drawComposer(_ r: Rect, editor: CGFloat, reply: ReplyReference?) {
        chatState.composer = r
        input.pasteFiles = { [weak self] in self?.receivePaste($0) ?? false }
        canvas.box(r,line,21)
        canvas.box(r.insetBy(dx:1,dy:1),backplate,20)
        var top = r.minY + 10
        if let reply {
            let quote = Rect(x:r.minX+13,y:top,width:r.width-26,height:42)
            canvas.box(quote,line,8)
            hits.append((quote,.chat(.jump(reply.itemID))))
            canvas.label("Replying to " + (reply.kind == .user ? "you" : reply.authorName),quote.minX+10,top+4,quote.width-48,12,accent,bold:true)
            canvas.label(reply.excerpt,quote.minX+10,top+21,quote.width-48,12,muted)
            button(Rect(x:quote.maxX-32,y:top+6,width:28,height:28),.chat(.cancelReply),"","xmark",tint:muted)
            top += 48
        }
        if chatState.pendingAttachments {
            canvas.label("Attaching image…",r.minX+16,top,r.width-32,12,muted)
            top += 23
        }
        drawAttachments(in:r, top:top)
        inputRect = Rect(x:r.minX+17,y:r.maxY-50-editor,width:max(1,r.width-34),height:editor)
        showEditor = true
        if input.string.isEmpty {
            canvas.label(chatPlaceholder,inputRect.minX+2,inputRect.minY+3,inputRect.width-4,15,faint)
        }
        let y = r.maxY-26
        let running = current.run != nil
        let draft = !files.isEmpty || input.string.rangeOfCharacter(from:.whitespacesAndNewlines.inverted) != nil
        let canSend = draft && !chatState.pendingAttachments && snapshot.connection == .ready
        var right = r.maxX-14
        func circle(_ icon: String, _ action: Action?, _ fill: MetalColor, _ tint: MetalColor, _ size: CGFloat) {
            right -= 30
            let target = Rect(x:right,y:y-15,width:30,height:30)
            if let action { hits.append((target,action)) }
            canvas.box(target,fill,15)
            badge(icon,right+15-size/2,y-size/2,size,tint)
            right -= 5
        }
        if !running || draft { circle("arrow.up",canSend ? .send : nil,canSend ? ink : MetalColor.disabled,canSend ? backplate : MetalColor.white,16) }
        if running {
            circle("stop.fill",.stop,line,ink,11)
            if draft { circle("text.append",canSend ? .chat(.enqueue) : nil,backplate,muted,16) }
        }
        let left = r.minX+14
        button(Rect(x:left,y:y-12,width:24,height:24),.chat(.tools),"","plus",tint:muted)
        let sandbox = snapshot.state.settings.permissions.sandbox(for:current)
        let title = sandbox == .workspace ? "Workspace" : sandbox.title
        let available = right-left-29
        let shieldWidth: CGFloat = available > 295 ? 117 : 34
        if available > 80 {
            right -= shieldWidth
            button(Rect(x:right,y:y-13,width:shieldWidth,height:26),.inspect(.permissions),shieldWidth > 34 ? title : "",
                   sandbox == .full ? "exclamationmark.shield" : "shield",tint:sandbox == .full ? MetalColor.trouble : muted)
            if shieldWidth > 34 { badge("chevron.down",right+104,y-4,9,muted) }
        }
        let selection = current.model
        let model = snapshot.models.first { $0.id == (selection.model ?? current.actualModel) } ?? ModelOption.automatic(in:snapshot.models)
        var x = left+29
        func menu(_ text: String, maxWidth: CGFloat, action: Action) {
            let w = min(maxWidth,canvas.label(text,0,0,200,12,measure:true).width)+19
            guard w > 23 else { return }
            let target = Rect(x:x,y:y-13,width:w,height:26)
            if target.contains(hover) { canvas.box(target,line,6) }
            hits.append((target,action))
            canvas.label(text,x+3,y-8,w-19,12,muted)
            badge("chevron.down",target.maxX-13,y-4,9,muted)
            x += w+5
        }
        menu(model?.name ?? selection.model ?? "Codex",maxWidth:min(142,right-x-19),action:.model)
        if let model, !model.efforts.isEmpty, right-x > 62 {
            menu((selection.effort ?? model.validDefaultEffort ?? "Effort").capitalized,maxWidth:right-x-19,action:.chat(.effort(model)))
        }
        if let model, model.supportsFast == true, right-x >= 25 {
            button(Rect(x:x,y:y-13,width:25,height:26),.chat(.fast(model)),"",selection.fastMode == true ? "bolt.fill" : "bolt",tint:selection.fastMode == true ? accent : muted)
        }
    }
}

extension Surface {
    private func drawQueue(_ queue: [DispatchMessage], rows: Int, x: CGFloat, y: CGFloat, width: CGFloat) {
        guard let first = queue.first else { return }
        let start = min(chatState.offset, queue.count-rows)
        let paged = rows > 0 && queue.count > rows
        let title = "\(queue.count) queued" + (first.author.map { " from " + $0.name } ?? "") + "  ·  " + first.text.prefix(100)
        button(Rect(x:x,y:y,width:width-(paged ? 60 : 0),height:26),.chat(.toggleQueue),title,
               rows > 0 ? "chevron.up" : "chevron.down",fill:backplate,tint:muted)
        if paged {
            button(Rect(x:x+width-58,y:y,width:27,height:26),start > 0 ? .chat(.queuePage(start-rows)) : nil,"","arrow.up")
            button(Rect(x:x+width-29,y:y,width:27,height:26),start+rows < queue.count ? .chat(.queuePage(start+rows)) : nil,"","arrow.down")
        }
        for i in 0..<rows {
            let item = queue[start+i]
            let top = y+CGFloat(i+1)*29
            let label = (item.author.map { $0.name + "  ·  " } ?? "") + (item.ticketID.map { $0 + "  ·  " } ?? "")
            canvas.label(label + (item.text.isEmpty ? "[Attachment]" : String(item.text.prefix(300))),x+8,top+5,width-72,12,ink)
            if item.origin == .user {
                button(Rect(x:x+width-58,y:top,width:27,height:26),.chat(.editQueued(item.id)),"","pencil",tint:muted)
            }
            button(Rect(x:x+width-29,y:top,width:27,height:26),.chat(.removeQueued(item.id)),"","xmark",tint:muted)
        }
    }
}

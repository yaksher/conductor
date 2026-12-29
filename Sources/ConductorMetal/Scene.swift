import AppKit
import ConductorCore

let ink = 0xedf0f6, muted = 0x969fac, faint = 0x798596
let accent = 0x73e5c2, dark = 0x102420, backplate = 0x1b2029, line = 0x303641
let clock: DateFormatter = {
    let f = DateFormatter()
    f.dateStyle = .none
    f.timeStyle = .short
    return f
}()

extension Surface {
    func displayed(_ agent: Agent) -> Agent {
        guard agent.id == Agent.mainID && filtered else { return agent }
        var result = agent
        result.queue.removeAll { !$0.isForUser }
        if result.run?.isForUser == false { result.run = nil }
        return result
    }

    func badge(_ icon: String, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat = 16, _ color: Int = muted) {
        canvas.label(icon,x,y,size,size,color,icon:true)
    }

    func button(_ r: Rect, _ a: Action?, _ title: String, _ icon: String = "",
                        fill: Int = 0, tint: Int = ink, weight: Bool = false) {
        guard canvas.clip.intersects(r) else { return }
        if let a { hits.append((r.intersection(canvas.clip),a)) }
        let hovered = a != nil && r.contains(hover)
        if hovered || fill != 0 {
            canvas.box(r,hovered ? (fill == accent ? 0x98f2d3 : 0x323b49) : fill, 8)
        }
        if !icon.isEmpty { badge(icon,title.isEmpty ? r.midX-8 : r.minX+10,r.midY-8,16,tint) }
        if !title.isEmpty {
            let left = r.minX + (icon.isEmpty ? 11 : 34)
            canvas.label(title,left,r.midY-8,r.maxX-left-6,13,tint,bold:weight)
        }
    }

    func wave(_ x: CGFloat, _ y: CGFloat, _ factor: CGFloat = 1) {
        for (i,h) in [8,16,24,13,19,9].enumerated() {
            let height = CGFloat(h)*factor
            canvas.box(Rect(x:x+CGFloat(i)*4.5*factor,y:y-height/2,width:2.6*factor,height:height),
                       i == 4 ? 0x9ab6ff : accent,1.3*factor)
        }
    }

    func welcome(_ w: CGFloat, _ h: CGFloat) {
        let x = w/2-240, y = max(46,h/2-209)
        wave(x+2,y+25,1.8)
        canvas.label("Conductor",x,y+68,340,38,ink,bold:true)
        canvas.box(Rect(x:x+229,y:y+82,width:69,height:24),0x1c3935,7)
        canvas.label("METAL",x+241,y+87,60,11,accent,bold:true)
        canvas.label("Open a project to work with your agents, or browse saved chats while another copy is running.",
                     x,y+128,460,16,muted,wrap:true)
        button(Rect(x:x,y:y+207,width:155,height:40),.open,"Open Project…","folder",fill:accent,tint:dark,weight:true)
        button(Rect(x:x+166,y:y+207,width:167,height:40),.browse,"Browse History…","clock",fill:backplate)
        button(Rect(x:x+344,y:y+207,width:140,height:40),.setup,"New Project…","plus",fill:backplate)
        if !recent.isEmpty {
            canvas.label("RECENT PROJECTS",x,y+282,300,11,faint,bold:true)
            for (i,path) in recent.prefix(4).enumerated() {
                let top = y+308+CGFloat(i)*39
                button(Rect(x:x-8,y:top,width:480,height:36),.recent(path),URL(fileURLWithPath:path).lastPathComponent,"folder")
                canvas.label((path as NSString).deletingLastPathComponent,x+220,top+10,240,12,faint)
            }
        }
    }

    func paint() {
        human.beginFrame(self)
        defer { finishRichFrame(); human.endFrame(self); layoutUsagePopup() }
        hits.removeAll(keepingCapacity: true)
        showEditor = false
        let width = canvas.size.width, h = canvas.size.height
        defer {
            if !status.isEmpty {
                let r = Rect(x: width/2-min(275,width/2-20),y:page == .thread ? 66 : h-70,width:min(width-40,550),height:38)
                canvas.box(r,0x383e4c,9)
                canvas.label(status,r.minX+14,r.minY+10,r.width-28,13)
            }
        }
        let full = Rect(origin: .zero, size: canvas.size)
        let preferred = min(floor(width * 0.34), sidebarWidth)
        let oldWidth = sideWidth
        sideWidth = sidebar && !projectName.isEmpty && (!(sideChatVisible || human.split != nil) || width-preferred >= 860) ? preferred : 0
        if sideWidth != oldWidth { window?.invalidateCursorRects(for: self) }
        inspectorFrame = .zero
        inspectorOverlay = false
        chatFrame = .zero
        sideChatFrame = .zero
        guard !projectName.isEmpty else { welcome(width,h); return }
        if sideWidth > 0 { drawSidebar(sideWidth,h) }
        let available = width - sideWidth
        let panel = sideChatVisible ? min(420, floor(available * 0.38)) : (human.split != nil ? floor(available * 0.47) : 0)
        let main = Rect(x: sideWidth, y: 0, width: available-panel, height: h)
        canvas.clip = main
        if page == .human {
            hidePageControls()
            _ = drawWidgetRail(in: main)
            drawHuman(main, split: false)
        } else {
            drawWorkspace(main, h)
        }
        if sideChatVisible {
            sideChatFrame = Rect(x: main.maxX, y: 0, width: panel, height: h)
            canvas.clip = sideChatFrame
            drawSideChat(sideChatFrame)
        } else {
            hideSideChatControls()
            if human.split != nil {
                let split = Rect(x: main.maxX, y: 0, width: panel, height: h)
                canvas.clip = split
                drawHuman(split, split: true)
            }
        }
        canvas.clip = full
    }

    private func drawWorkspace(_ main: Rect, _ h: CGFloat) {
        drawHeader(main)
        var body = Rect(x: main.minX, y: 49, width: main.width, height: h-49)
        if snapshot.state.paused {
            let count = threads.reduce(0) { $0 + displayed($1).queue.count }
            canvas.box(Rect(x: body.minX, y: 49, width: body.width, height: 36), 0x352f27)
            badge("pause.circle", body.minX+18, 59, 15, 0xe7a33d)
            canvas.label("Project paused    \(count) queued", body.minX+42, 59, body.width-140, 13)
            if live { button(Rect(x: body.maxX-87, y: 52, width: 76, height: 30), .pause, "Resume", tint: accent) }
            body.origin.y += 36
            body.size.height -= 36
        }
        if page == .thread {
            hidePageControls()
            let showInspector = inspectorVisible && !sideChatVisible && human.split == nil && !remoteMode
            if showInspector {
                inspectorOverlay = main.width < 790
                let width: CGFloat = inspectorOverlay ? 285 : 284
                inspectorFrame = Rect(x: main.maxX-width, y: body.minY, width: width, height: body.height)
                if !inspectorOverlay { body.size.width -= width }
            }
            let railWidth = drawWidgetRail(in: body)
            body.size.width -= railWidth
            chatFrame = body
            canvas.clip = body
            drawChat(body)
            if showInspector {
                // A native NSTextView is above the drawable, even when Metal paints
                // an opaque overlay. Don't leave an invisible editor capturing keys.
                if inspectorOverlay && showEditor && inputRect.intersects(inspectorFrame) {
                    showEditor = false
                    // Match the native editor's insets and leading. Leave partial
                    // lines out when the draft exceeds the editor height cap.
                    let inset = input.textContainerInset
                    var preview = inputRect.insetBy(dx: inset.width, dy: inset.height)
                    if let layout = input.layoutManager, let font = input.font {
                        let height = layout.defaultLineHeight(for: font)
                        preview.size.height = floor(preview.height / height) * height
                    }
                    canvas.clip = preview
                    canvas.label(String(input.string.prefix(4096)), preview.minX, preview.minY,
                                 preview.width, 15, ink, wrap: true, lineSpacing: 0)
                }
                canvas.clip = inspectorFrame
                hits.append((inspectorFrame, .ignore))
                canvas.box(inspectorFrame, 0x121418)
                canvas.box(Rect(x: inspectorFrame.minX, y: body.minY, width: 1, height: body.height), line)
                drawInspector(inspectorFrame)
            }
        } else {
            _ = drawWidgetRail(in: body) // Clears stale drag, cursor and scroll targets.
            canvas.clip = body
            drawPage(body)
        }
    }

    private func drawHeader(_ rect: Rect) {
        let available = rect.width - (sideWidth > 0 ? 21 : 83)
        let compact = available < 680
        let mainThread = page == .thread && selected == Agent.mainID
        let narrow = available < 465 && mainThread
        let gap: CGFloat = compact ? 3 : 7
        var left = rect.minX + (sideWidth > 0 ? 21 : 12)
        var right = rect.maxX - 16
        func leading(_ action: Action, _ icon: String) {
            button(Rect(x: left, y: 10, width: 27, height: 29), action, "", icon, tint: muted)
            left += 27+gap
        }
        func trailing(_ action: Action, _ icon: String, tint: Int = muted) {
            right -= 27
            button(Rect(x: right, y: 10, width: 27, height: 29), action, "", icon, tint: tint)
            right -= gap
        }
        canvas.box(Rect(x: rect.minX, y: 48, width: rect.width, height: 1), line)
        if sideWidth == 0 { leading(.sidebar, "sidebar.left") }
        if page == .thread {
            if let id = current.parentID, threads.contains(where: { $0.id == id }) {
                leading(.thread(id), "chevron.left")
            }
            if !remoteMode { trailing(.inspector, "sidebar.right", tint: inspectorVisible && !sideChatVisible ? accent : muted) }
            if !narrow && !sample && !remoteMode { trailing(.inspect(.changes), "doc.text.magnifyingglass") }
        } else if !sample { trailing(.page(.refresh), "arrow.clockwise") }
        if live {
            if !remoteMode {
                if let mobile = mobileControl, mobile.running {
                    let tint = mobile.allowsApprovals ? 0xe7a33d : accent
                    if compact { trailing(.mobile, "iphone", tint: tint) }
                    else {
                        right -= 60
                        button(Rect(x: right, y: 10, width: 60, height: 29), .mobile,
                               String(mobile.devices.count), "iphone", tint: tint)
                        right -= gap
                    }
                }
                trailing(.pause, snapshot.state.paused ? "play" : "pause")
            }
            trailing(.sideChat(.toggle), "bubble.left.and.bubble.right", tint: sideChatVisible ? accent : muted)
            if snapshot.visibleSideChats.contains(where: \.isRunning) {
                canvas.box(Rect(x: right+gap+21, y: 11, width: 6, height: 6), accent, 3)
            }
            if snapshot.activeCount > 0 {
                let label = narrow ? "" : String(snapshot.activeCount) + (compact ? "" : " active")
                let size: CGFloat = narrow ? 19 : (compact ? 53 : 91)
                right -= size
                button(Rect(x: right, y: 10, width: size, height: 29), .overview, "", tint: muted)
                canvas.box(Rect(x: right+6, y: 21, width: 6, height: 6), 0x4cba84, 3)
                if !narrow { canvas.label(label, right+18, 17, size-18, 12, muted) }
                right -= gap
            }
            if compact { trailing(.network, "network", tint: remoteMode ? accent : muted) }
            else {
                let status = snapshot.multiplayer
                let title = status.mode == .solo ? "Multiplayer" : status.displayMode
                right -= 116
                button(Rect(x: right, y: 10, width: 116, height: 29), .network, title, "network", tint: muted)
                right -= gap
            }
        }
        if mainThread && !sample && !remoteMode && right-left >= 202 {
            right -= 168
            canvas.box(Rect(x:right,y:12,width:168,height:25),backplate,6)
            button(Rect(x:right+2,y:13,width:70,height:23),filtered ? nil : .stream,"For You",
                   fill:filtered ? 0x354052 : 0,tint:filtered ? ink : muted)
            button(Rect(x:right+72,y:13,width:94,height:23),filtered ? .stream : nil,"Full Stream",
                   fill:filtered ? 0 : 0x354052,tint:filtered ? muted : ink)
            right -= gap
        }
        if !narrow {
            let title: String
            switch page {
            case .thread: title = current.name
            case .overview: title = "Overview"
            case .tickets: title = "Tickets"
            case .human: title = "Chat"
            case .board: title = "Message board"
            }
            let room = max(0, right-left-(page == .thread ? 32 : 0))
            let size = canvas.label(title,left,16,room,14,ink,bold:true)
            left += min(size.width,room)+4
        }
        if page == .thread {
            leading(.more, narrow ? "ellipsis" : "chevron.down")
            let branch = snapshot.state.workspace(for: current)?.git.branch ?? inspectorState.branch
            if !remoteMode && !compact && !branch.isEmpty && right-left > 68 {
                button(Rect(x:left,y:10,width:min(190,right-left),height:29),.inspect(.changes),branch,
                       "arrow.triangle.branch",tint:muted)
            }
        }
    }

    var connectionInfo: String {
        if reconnecting { return "Reconnecting…" }
        if sample { return "Local preview" }
        if preview { return "Saved history" }
        switch snapshot.connection {
        case .offline: return "Offline"
        case .signedOut: return "Sign in"
        case .signingIn: return "Signing in"
        case .connecting: return "Connecting"
        case .ready: return "Connected"
        case .failed(let issue): return issue
        }
    }

}

extension Surface {
    private func drawSidebar(_ width: CGFloat, _ h: CGFloat) {
        let state = snapshot.state
        let writable = live && !remoteMode && !reconnecting
        canvas.box(Rect(x:0,y:0,width:width,height:h),0x171a21)
        let resizing = sidebarDrag != nil || sidebarDivider.contains(hover)
        canvas.box(Rect(x:width-1,y:0,width:resizing ? 2 : 1,height:h),resizing ? accent : line)
        button(Rect(x:width-(writable ? 71 : 40),y:9,width:28,height:29),.sidebar,"","sidebar.left",tint:muted)
        if writable { button(Rect(x:width-40,y:9,width:28,height:29),.worker(nil),"","square.and.pencil",tint:muted) }
        func row(_ y: CGFloat, _ height: CGFloat = 32) -> Rect {
            Rect(x:10,y:y,width:width-20,height:height)
        }
        button(row(47,37),.projects,"",fill:0x242933)
        badge("folder",21,58,16)
        canvas.label(projectName,46,56,width-87,15,ink,bold:true)
        badge("chevron.up.chevron.down",width-34,60,11)
        func link(_ y: CGFloat, _ label: String, _ icon: String, _ action: Action,
                  _ destination: MetalPage? = nil, _ count: String = "") {
            let active = page == destination
            button(row(y),action,"",fill:active ? 0x2b343f : 0)
            badge(icon,21,y+8,16,active ? ink : muted)
            canvas.label(label,46,y+8,width-62-(count.isEmpty ? 0 : 32),13,ink,bold:active)
            if !count.isEmpty {
                let size = canvas.label(count,0,0,37,12,measure:true)
                canvas.label(count,width-size.width-20,y+9,37,12,faint)
            }
        }
        let tickets = snapshot.tickets.lazy.filter { !$0.status.terminal }.count
        link(95,"Search","magnifyingglass",sample ? .search : .projectSearch,nil,"⌘K")
        link(129,"Overview","rectangle.3.group",.overview,.overview,snapshot.approvals.isEmpty ? "" : String(snapshot.approvals.count))
        link(163,"Tickets","checklist",.tickets,.tickets,tickets == 0 ? "" : String(tickets))
        link(197,"Message board","rectangle.3.group.bubble.left",.board,.board)
        canvas.box(Rect(x:17,y:241,width:width-34,height:1),line)
        let top: CGFloat = 254
        let end = h - (snapshot.approvals.isEmpty ? 53 : 99)
        canvas.clip = Rect(x:0,y:top,width:width-2,height:max(1,end-top))
        var y = top-sideScroll
        func agentRow(_ agent: Agent, indent: CGFloat = 0) {
            let height: CGFloat = agent.role == .conductor ? 34 : 31
            defer { y += height+2 }
            guard y+height >= top && y < end else { return }
            let active = page == .thread && selected == agent.id
            button(row(y,height),.thread(agent.id),"",fill:active ? 0x2b343f : 0)
            let mid = y+height/2
            if agent.role == .conductor { wave(20,mid,0.72) }
            else { badge(agent.role == .coordinator ? "square.stack.3d.up" : "person",22+indent,mid-7,14) }
            canvas.label(agent.name,46+indent,mid-8,width-86-indent,13,ink,bold:active || agent.role == .conductor)
            let visible = displayed(agent)
            if snapshot.approvals.contains(where: { $0.agentID == agent.id }) {
                badge("hand.raised",width-34,mid-7,14,0xe7a33d)
            } else if visible.paused || visible.failure != nil {
                badge("pause.circle",width-34,mid-7,14,0xe7a33d)
            } else if visible.run != nil || visible.hasUnread {
                canvas.box(Rect(x:width-31,y:mid-3,width:7,height:7),visible.run != nil ? 0x4cba84 : accent,3.5)
            } else if !visible.queue.isEmpty { badge("clock",width-34,mid-7,14) }
        }
        if !remoteMode { agentRow(state.conductor) }
        drawHumanSidebar(width, &y)
        for agent in threads where agent.role == .coordinator && !agent.retired { agentRow(agent) }
        if writable {
            button(row(y,31),.coordinator,"Add coordinator","plus",tint:muted)
            y += 33
        }
        y += 18
        let workers = threads.filter { $0.role == .worker && !$0.retired }
        let running = state.paused ? 0 : workers.filter { !$0.paused && $0.run?.interrupting == false }.count
        canvas.label("Worktrees",20,y+6,75,12,muted,bold:true)
        let long = width >= 268
        canvas.label("\(running)" + (long ? " workers running" : " running"),99,y+7,width-140,11,running > 0 ? 0x4cba84 : muted)
        if writable { button(Rect(x:width-41,y:y,width:27,height:27),.worktrees,"","plus",tint:muted) }
        y += 30
        let groups = Dictionary(grouping: workers, by: \.workspaceID)
        if state.workspaces.isEmpty && workers.isEmpty {
            canvas.label("Delegated work will appear here.",20,y+4,width-40,12,faint)
            y += 26
        }
        for tree in state.workspaces where !remoteMode || groups[tree.id] != nil {
            let closed = collapsedTrees.contains(tree.id)
            button(Rect(x:10,y:y,width:width-49,height:29),.tree(tree.id),"")
            badge(closed ? "chevron.right" : "chevron.down",16,y+10,9)
            badge("arrow.triangle.branch",32,y+8,13)
            canvas.label(tree.name,52,y+6,width-96,13,muted,bold:true)
            if writable { button(Rect(x:width-41,y:y,width:27,height:27),.worker(tree.id),"","plus",tint:muted) }
            y += 32
            if !closed { for agent in groups[tree.id] ?? [] { agentRow(agent,indent:16) } }
        }
        let treeIDs = Set(state.workspaces.map(\.id))
        for worker in workers where !treeIDs.contains(worker.workspaceID ?? "") { agentRow(worker) }
        let history = threads.filter { $0.retired && $0.role != .subagent }
        if !history.isEmpty {
            y += 18
            button(row(y,27),.history,"History",tint:muted)
            badge(historyExpanded ? "chevron.down" : "chevron.right",width-32,y+8,10)
            y += 29
            if historyExpanded { for agent in history { agentRow(agent) } }
        }
        sideLimit = max(0,y+sideScroll+20-end)
        if sideScroll > sideLimit { sideScroll = sideLimit; refresh() }
        canvas.clip = Rect(origin:.zero,size:canvas.size)
        if let approval = snapshot.approvals.first {
            button(row(end+5,36),.thread(approval.agentID),"\(snapshot.approvals.count) awaiting review","hand.raised",
                   fill:0x352f27,tint:0xe7a33d)
        }
        let gauge = Rect(x:10,y:h-42,width:width-52,height:30)
        if live { drawUsageGauge(gauge) }
        else { button(gauge, sample ? .projects : .retry, connectionInfo, "circle.fill", tint: muted) }
        button(Rect(x:width-41,y:h-42,width:30,height:30),.settings,"","gearshape",tint:muted)
    }
}

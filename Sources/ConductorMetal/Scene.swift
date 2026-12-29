import AppKit
import ConductorCore

private let ink = 0xedf0f6, muted = 0x969fac, faint = 0x798596
private let accent = 0x73e5c2, dark = 0x102420, backplate = 0x1b2029, line = 0x303641
private let clock: DateFormatter = {
    let f = DateFormatter()
    f.dateStyle = .none
    f.timeStyle = .short
    return f
}()

extension Surface {
    private func displayed(_ agent: Agent) -> Agent {
        guard agent.id == Agent.mainID && filtered else { return agent }
        var result = agent
        result.queue.removeAll { !$0.isForUser }
        if result.run?.isForUser == false { result.run = nil }
        return result
    }

    private func badge(_ icon: String, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat = 16, _ color: Int = muted) {
        canvas.label(icon,x,y,size,size,color,icon:true)
    }

    private func button(_ r: Rect, _ a: Action?, _ title: String, _ icon: String = "",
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

    private func wave(_ x: CGFloat, _ y: CGFloat, _ factor: CGFloat = 1) {
        for (i,h) in [8,16,24,13,19,9].enumerated() {
            let height = CGFloat(h)*factor
            canvas.box(Rect(x:x+CGFloat(i)*4.5*factor,y:y-height/2,width:2.6*factor,height:height),
                       i == 4 ? 0x9ab6ff : accent,1.3*factor)
        }
    }

    private func welcome(_ w: CGFloat, _ h: CGFloat) {
        let x = w/2-240, y = max(46,h/2-209)
        wave(x+2,y+25,1.8)
        canvas.label("Conductor",x,y+68,340,38,ink,bold:true)
        canvas.box(Rect(x:x+229,y:y+82,width:69,height:24),0x1c3935,7)
        canvas.label("METAL",x+241,y+87,60,11,accent,bold:true)
        canvas.label("Open a project to work with your agents, or browse saved chats while another copy is running.",
                     x,y+128,460,16,muted,wrap:true)
        button(Rect(x:x,y:y+207,width:155,height:40),.open,"Open Project…","folder",fill:accent,tint:dark,weight:true)
        button(Rect(x:x+166,y:y+207,width:167,height:40),.browse,"Browse History…","clock",fill:backplate)
        button(Rect(x:x+344,y:y+207,width:132,height:40),.sample,"Stress Test","waveform.path.ecg",fill:backplate)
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
        hits.removeAll(keepingCapacity: true)
        showEditor = false
        let width = canvas.size.width, h = canvas.size.height
        defer {
            if !status.isEmpty {
                let r = Rect(x: width/2-min(275,width/2-20),y:66,width:min(width-40,550),height:38)
                canvas.box(r,0x383e4c,9)
                canvas.label(status,r.minX+14,r.minY+10,r.width-28,13)
            }
        }
        sideWidth = !projectName.isEmpty && sidebar && width >= 770 ? min(275,max(222,floor(width*0.224))) : 0
        let w = width - drawWidgetRail()
        guard !projectName.isEmpty else { welcome(w,h); return }
        let l = sideWidth
        if l > 0 { drawSidebar(l,h) }
        canvas.box(Rect(x:l,y:55,width:w-l,height:1),line)
        button(Rect(x:l+12,y:12,width:32,height:32), l > 0 ? .sidebar : .projects,"",l > 0 ? "sidebar.left" : "folder")
        let titleWidth = w-l-(selected == Agent.mainID && !sample ? 374 : 190)
        if titleWidth >= 24 { canvas.label(current.name,l+54,17,titleWidth,16,ink,bold:true) }
        let right = w-14
        button(Rect(x:right-32,y:12,width:32,height:32),.more,"","ellipsis")
        button(Rect(x:right-70,y:12,width:32,height:32),.search,"","magnifyingglass")
        if !sample && !preview {
            button(Rect(x:right-108,y:12,width:32,height:32),.pause,"",snapshot.state.paused ? "play.fill" : "pause",tint:muted)
        }
        if selected == Agent.mainID && !sample {
            let x = right-299
            canvas.box(Rect(x:x,y:12,width:182,height:32),backplate,8)
            button(Rect(x:x+3,y:15,width:78,height:26),filtered ? nil : .stream,"For You",fill:filtered ? 0x354052 : 0,tint:filtered ? ink : muted)
            button(Rect(x:x+83,y:15,width:96,height:26),filtered ? .stream : nil,"Full Stream",fill:filtered ? 0 : 0x354052,tint:filtered ? muted : ink)
        }
        let gutter = max(22,(w-l-800)/2)
        let x = l+gutter, space = w-l-2*gutter
        var bottom = h-20
        if editable {
            let extra: CGFloat = files.isEmpty ? 0 : 30
            bottom -= 108+extra
            let r = Rect(x:x,y:bottom,width:space,height:108+extra)
            canvas.box(r,0x353e4b,17)
            canvas.box(r.insetBy(dx:1,dy:1),0x1c212a,16)
            if extra > 0 {
                button(Rect(x:x+10,y:bottom+6,width:space-20,height:26),.removeFile,
                       files.map(\.lastPathComponent).joined(separator:"   ·   "),"xmark.circle",tint:accent)
            }
            inputRect = Rect(x:x+12,y:bottom+13+extra,width:space-24,height:47)
            showEditor = true
            if input.string.isEmpty {
                canvas.label("Message " + current.name + "…",x+17,inputRect.minY,space-42,15,faint)
            }
            let sy = r.maxY-41
            button(Rect(x:x+8,y:sy,width:32,height:32),.attach,"","plus",tint:muted)
            let model = current.model.model ?? current.actualModel ?? "Default model"
            let title = [model,current.model.effort].compactMap { $0 }.joined(separator:"  ·  ")
            button(Rect(x:x+42,y:sy,width:space-150,height:32),.model,title,
                   current.model.fastMode == true ? "bolt.fill" : "cpu",tint:muted)
            if current.run != nil {
                button(Rect(x:r.maxX-84,y:sy,width:32,height:32),.stop,"","stop.fill",tint:ink)
            }
            button(Rect(x:r.maxX-43,y:sy,width:32,height:32),.send,"","arrow.up",fill:accent,tint:dark)
        } else {
            bottom -= 32
            let title = sample ? "Stress test   ·   10,000 local messages   ·   Open a project to start chatting" :
                (preview ? "Read-only history   ·   Click to refresh" : "Thread unavailable")
            button(Rect(x:x,y:bottom,width:space,height:32),sample ? .open : .retry,title, sample ? "waveform" : "lock",fill:backplate,tint:muted)
        }
        if !sample && !preview {
            var alerts: [(String,Action)] = []
            if let approval = snapshot.approvals.first { alerts.append(("Review request  ·  " + approval.request.title,.review)) }
            if current.paused { alerts.append(("Resume thread  ·  " + (current.failure ?? "Paused"),.control)) }
            else if snapshot.state.paused { alerts.append(("Project paused  ·  Resume",.pause)) }
            let visible = displayed(current)
            if let first = visible.queue.first { alerts.append(("\(visible.queue.count) queued  ·  " + first.text.prefix(160),.queue)) }
            if snapshot.connection != .ready { alerts.append((connectionInfo + "  ·  Account and connection",.retry)) }
            for (title,a) in alerts {
                bottom -= 37
                button(Rect(x:x,y:bottom,width:space,height:32),a,title,"chevron.right",fill:0x332c24,tint:0xf3c583)
            }
            if visible.run != nil {
                bottom -= 28
                wave(x+4,bottom+13,0.65)
                canvas.label(visible.status,x+31,bottom+5,space-40,12,accent)
            }
        }
        let rect = Rect(x:x,y:63,width:space,height:max(1,bottom-71))
        canvas.clip = rect
        if items.items.isEmpty {
            wave(x+12,rect.midY-40,1.25)
            canvas.label(loading ? "Loading history…" : "Start a conversation",x+10,rect.midY-8,space-22,24,ink,bold:true)
            canvas.label(projectName,x+10,rect.midY+29,space-22,14,muted)
        }
        items.layout(in: rect, height: { row in
            message(row, in:rect, top:nil)
        },draw: { row,top,_ in
            _ = message(row, in:rect, top:top)
        })
        canvas.clip = Rect(origin:.zero,size:canvas.size)
        if !items.following {
            button(Rect(x:rect.midX-49,y:rect.maxY-38,width:98,height:32),.latest,"Latest","arrow.down",fill:0x354052)
        }
    }

    private func message(_ item: TranscriptItem, in rect: Rect, top: CGFloat?) -> CGFloat {
        let mine = item.kind == .user
        let left = rect.minX + (mine ? floor(rect.width*0.15) : 8)
        let width = rect.maxX-left-(mine ? 34 : 12)
        guard let part = items.fragment else { return 0 }
        let size = canvas.label(part.text,0,0,width,15,wrap:true,measure:true)
        let above: CGFloat = part.first ? (mine ? 19 : 43) : 0
        let below: CGFloat = part.last ? (mine ? 26 : 21) : 0
        let total = above + size.height + below
        guard let y = top else { return total }
        let start = mine ? rect.maxX-(part.first && part.last ? size.width : width)-19 : left
        let ty = y+above
        // Extend the rounded bubble beyond internal seams, then clip to this
        // fragment. All hit targets still refer to the complete original row.
        let clip = canvas.clip
        canvas.clip = clip.intersection(Rect(x:rect.minX,y:y,width:rect.width,height:total))
        defer { canvas.clip = clip }
        let topEdge = part.first ? y+9 : y-14
        let bottomEdge = ty+size.height+(part.last ? (mine ? 10 : 0) : 14)
        let r = Rect(x:mine ? start-14 : left,y:topEdge,width:mine ? rect.maxX-start+10 : width,height:bottomEdge-topEdge)
        hits.append((r.intersection(canvas.clip),.message(item)))
        if mine {
            canvas.box(r, r.contains(hover) ? 0x30464b : 0x223739,14)
        } else if part.first {
            let title = item.author?.name ?? (item.kind == .assistant ? current.name : item.kind.rawValue.capitalized)
            let tint = item.failed || item.kind == .problem ? 0xff9587 : accent
            wave(left,y+27,0.64)
            let titleSize = canvas.label(title,left+24,y+19,min(240,width/2),13,tint,bold:true)
            canvas.label(item.streaming ? "Writing…" : clock.string(from:item.timestamp),left+titleSize.width+35,y+20,130,11,faint)
            if r.contains(hover) { badge("ellipsis",rect.maxX-23,y+19,14) }
        }
        canvas.label(part.text,start,ty,width,15,item.failed ? 0xffada2 : ink,wrap:true)
        return total
    }

    private var connectionInfo: String {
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

    private func drawSidebar(_ width: CGFloat, _ h: CGFloat) {
        canvas.box(Rect(x:0,y:0,width:width,height:h),0x171a21)
        canvas.box(Rect(x:width-1,y:0,width:1,height:h),line)
        wave(20,30,0.85)
        canvas.label("Conductor",51,20,width-120,16,ink,bold:true)
        canvas.label("METAL",width-62,24,55,10,accent,bold:true)
        button(Rect(x:12,y:65,width:width-24,height:38),.projects,projectName,"folder",fill:0x242933,weight:true)
        if !preview && !sample {
            button(Rect(x:12,y:117,width:width-24,height:34),.tickets,"Tickets  ·  \(snapshot.tickets.count)","checklist",tint:muted)
            button(Rect(x:12,y:151,width:width-24,height:34),.board,"Message board","text.bubble",tint:muted)
        }
        let head: CGFloat = sample || preview ? 132 : 207
        canvas.label("THREADS",21,head,width-80,11,faint,bold:true)
        if editable { button(Rect(x:width-46,y:head-10,width:30,height:30),.addAgent,"","plus",tint:muted) }
        let top = head + 26
        canvas.clip = Rect(x:0,y:top,width:width-2,height:max(1,h-top-85))
        sideLimit = max(0,CGFloat(threads.count)*49-canvas.clip.height)
        sideScroll = min(sideScroll,sideLimit)
        for (i,agent) in threads.enumerated() {
            let y = top + CGFloat(i)*49-sideScroll
            if y+49 < top { continue }
            if y >= h-85 { break }
            let r = Rect(x:10,y:y,width:width-21,height:46)
            let active = agent.id == selected
            button(r,.thread(agent.id),"",fill:active ? 0x28323a : 0)
            let symbol = agent.role == .conductor ? "waveform" : (agent.role == .coordinator ? "square.stack.3d.up" : "arrow.triangle.branch")
            badge(symbol,21,y+13,17,active ? accent : muted)
            canvas.label(agent.name,49,y+5,width-76,13,ink,bold:active)
            let visible = displayed(agent)
            canvas.label(sample ? "Scroll benchmark" : (preview ? "History" : visible.status),49,y+24,width-76,11,muted)
            if visible.hasUnread || visible.run != nil { canvas.box(Rect(x:width-28,y:y+20,width:6,height:6),accent,3) }
        }
        canvas.clip = Rect(origin:.zero,size:canvas.size)
        canvas.box(Rect(x:16,y:h-80,width:width-32,height:1),line)
        let usage = snapshot.account?.limitingWindow(at:Date())?.remaining
        button(Rect(x:12,y:h-69,width:width-24,height:34),.usage,connectionInfo,"circle.fill",tint:accent)
        canvas.label(usage.map { "\($0)% remaining" } ?? (snapshot.account?.plan ?? "Conductor Metal"),46,h-33,width-60,12,muted)
    }
}

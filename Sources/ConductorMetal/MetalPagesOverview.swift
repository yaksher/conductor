import AppKit
import ConductorCore

extension Surface {
    func drawOverview(_ body: Rect, _ top: CGFloat) -> CGFloat {
        let state = snapshot.state
        let agents = threads.filter { !$0.retired }
        let tickets = snapshot.tickets
        let width = min(900,max(1,body.width-56))
        let x = body.midX-width/2, right = x+width
        var y = top+18
        let compact = width < 360
        let createWidth: CGFloat = compact ? 34 : 124
        canvas.label(projectName,x,y,width-(canManagePages ? createWidth+8 : 0),23,ink,bold:true)
        if let path = pages.root?.path {
            button(Rect(x:x,y:y+31,width:width-(canManagePages ? createWidth+8 : 0),height:21),.page(.copy(path)),"")
            canvas.label(path,x,y+34,width-(canManagePages ? createWidth+8 : 0),12,muted)
        }
        if canManagePages {
            button(Rect(x:right-createWidth,y:y+8,width:createWidth,height:32),.worker(nil),
                   compact ? "" : "New worker","plus",fill:accent,tint:dark,weight:true)
        }
        y += 68
        if snapshot.multiplayer.isRemote {
            button(Rect(x:x,y:y,width:width,height:28),.network,"Remote · " + snapshot.multiplayer.mode.rawValue.capitalized,"network",tint:accent)
            y += 40
        }
        let metrics: [(String,String,Action?)] = [
            ("Workers","\(state.liveWorkers) / \(state.settings.maxWorkers)",nil),
            ("Coordinators","\(state.liveCoordinators) / \(state.settings.maxCoordinators)",nil),
            ("Subagents","\(snapshot.liveSubagents) / \(state.settings.maxSubagents)",nil),
            ("In queue",String(agents.reduce(0) { $0 + displayed($1).queue.count }),nil),
            ("Tickets done","\(tickets.filter { $0.status == .done }.count) / \(tickets.filter { $0.status != .cancelled }.count)",.tickets),
            ("Worktrees",String(snapshot.multiplayer.isRemote ? Set(agents.compactMap(\.workspaceID)).count : state.workspaces.count),nil)
        ]
        let columns = min(6,max(1,Int((width-24)/106)))
        let h = CGFloat((metrics.count+columns-1)/columns)*60+20
        let cell = (width-24)/CGFloat(columns)
        canvas.box(Rect(x:x,y:y,width:width,height:h),backplate,13)
        for (i,metric) in metrics.enumerated() {
            let left = x+17+CGFloat(i%columns)*cell, row = y+16+CGFloat(i/columns)*60
            if let action = metric.2 {
                button(Rect(x:left-5,y:row-6,width:cell,height:58),action,"")
            }
            canvas.label(metric.0,left,row,cell-10,12,muted)
            canvas.label(metric.1,left,row+20,cell-10,21,ink)
        }
        y += h
        func heading(_ title: String) {
            y += 24
            canvas.label(title,x,y,width,14,ink,bold:true)
            y += 29
        }
        if !snapshot.approvals.isEmpty {
            heading("Needs your input")
            for item in snapshot.approvals {
                let name = state.agents[item.agentID]?.name ?? ""
                button(Rect(x:x,y:y,width:width,height:40),.thread(item.agentID),item.request.title + "  ·  " + name,
                       "hand.raised",fill:backplate,tint:TicketStatus.review.tint)
                y += 48
            }
        }
        heading("Threads")
        for item in agents {
            let agent = displayed(item)
            defer { y += 59 }
            guard y+59 > body.minY, y < body.maxY else { continue }
            button(Rect(x:x,y:y,width:width,height:57),.thread(agent.id),"")
            if agent.role == .conductor { wave(x+6,y+28,0.8) }
            else {
                let icon = agent.role == .worker ? "hammer" : agent.role == .coordinator ? "person.2" : "arrow.turn.down.right"
                badge(icon,x+8,y+20)
            }
            let space = width-(compact ? 75 : 187)
            canvas.label(agent.name,x+39,y+8,space,13,ink,bold:true)
            let preview = agent.run?.message.text ?? agent.failure ?? state.workspace(for: agent)?.git.branch ?? agent.role.title
            canvas.label(preview,x+39,y+29,space,12,muted)
            if !compact {
                let pending = snapshot.approvals.contains { $0.agentID == agent.id }
                canvas.box(Rect(x:right-134,y:y+24,width:8,height:8),pending ? TicketStatus.review.tint :
                            agent.run == nil ? faint : accent,4)
                canvas.label(agent.status,right-118,y+20,86,12,muted)
            }
            button(Rect(x:right-30,y:y+13,width:30,height:30),.page(.agentMenu(agent.id)),"","ellipsis",tint:muted)
            canvas.box(Rect(x:x,y:y+58,width:width,height:1),line)
        }
        let reviews = tickets.filter { $0.status == .review || $0.status == .blocked }
        if !reviews.isEmpty {
            heading("Review and blockers")
            for ticket in reviews {
                button(Rect(x:x,y:y,width:width-85,height:34),.page(.ticket(ticket.id)),ticket.title,ticket.status.icon)
                canvas.label(ticket.status.title,right-78,y+9,78,12,ticket.status.tint)
                y += 38
            }
        }
        if !snapshot.multiplayer.isRemote {
            heading("Schedules")
            if canManagePages {
                button(Rect(x:right-121,y:y-35,width:121,height:28),.page(.schedule(nil)),"Add schedule…",tint:accent)
            }
            if state.schedules.isEmpty {
                canvas.label("No scheduled work",x,y,width,12,muted)
                y += 20
            }
            for schedule in state.schedules {
                let date = schedule.enabled ? schedule.nextRun.formatted(.dateTime.month().day().hour().minute()) : "Off"
                button(Rect(x:x,y:y,width:width,height:34),canManagePages ? .page(.schedule(schedule)) : nil,
                       schedule.title + "   ·   " + date,"calendar",tint:muted)
                y += 36
            }
        }
        return y+28
    }
}

import AppKit
import ConductorCore

extension Surface {
    func drawTickets(_ body: Rect, _ top: CGFloat) -> CGFloat {
        let outline = pages.rows(snapshot.tickets)
        if snapshot.tickets.isEmpty {
            pageEmpty(body,"No tickets yet","Ask Conductor to plan a feature, or create the first ticket here.",
                      "checklist",action:.thread(Agent.mainID),label:"Go to Conductor")
        } else if pages.statuses.isEmpty {
            pageEmpty(body,"No statuses selected","Choose one or more statuses to show tickets.",
                      "line.3.horizontal.decrease",action:.page(.selectAll),label:"Select All")
        } else if outline.rows.isEmpty {
            let searching = !pages.ticketsField.stringValue.isEmpty
            let title = pages.statuses == MetalOutline.defaultStatuses ? "No open tickets" : "No tickets with these statuses"
            pageEmpty(body,searching ? "No matches" : title,searching ? "Try another search." : "",
                      "checklist",action:searching ? nil : .page(.selectAll),label:"Show All Tickets")
        }
        let index = TicketAgents(snapshot)
        let right = body.maxX - 22
        var y = top
        for row in outline.rows {
            let ticket = row.ticket, id = ticket.id
            let links = index[ticket]
            let unknown = ticket.assignee != nil && !links.contains { $0.id == ticket.assignee }
            let height = 52 + CGFloat(links.count + (unknown ? 1 : 0)) * 24
            defer { y += height }
            guard y + height > body.minY, y < body.maxY else { continue }
            let x = body.minX + 22 + min(max(0,body.width-245),CGFloat(min(row.depth,8))*18)
            if row.hasChildren {
                button(Rect(x:x,y:y+12,width:25,height:26),.page(.fold(id)),"",
                       pages.collapsed.contains(id) ? "chevron.right" : "chevron.down",tint:muted)
            }
            button(Rect(x:x+26,y:y+12,width:25,height:26),canManagePages ? .page(.status(id)) : nil,
                   "",ticket.status.icon,tint:ticket.status.tint)
            button(Rect(x:right-28,y:y+12,width:28,height:26),.page(.ticketMenu(id)),"","ellipsis",tint:muted)
            let assign = canManagePages && !ticket.status.terminal && (unknown || ticket.assignee == nil) && right-x > 260
            if assign { button(Rect(x:right-94,y:y+12,width:66,height:26),.page(.assign(id)),"Assign",tint:accent) }
            let left = x+55, width = right-left-(assign ? 96 : 30)
            button(Rect(x:left-3,y:y+2,width:width+3,height:46),.page(.ticket(id)),"")
            canvas.label(ticket.title,left,y+8,width,13,ticket.status.terminal ? muted : ink,bold:row.hasChildren)
            let deps = ticket.dependencies.isEmpty ? "" : "   🔗 \(ticket.dependencies.count)"
            let labels = ticket.labels.map { "   #" + $0 }.joined()
            canvas.label(id+deps+labels,left,y+28,width,11,faint)
            var linkY = y+47
            if unknown {
                canvas.label(ticket.assignee ?? "",left,linkY+4,right-left,12,muted)
                linkY += 24
            }
            for link in links {
                let status = link.needsInput ? "Needs input" : link.work == .active ? "Active" :
                    link.work == .queued ? "Queued" : "Assigned"
                let action: Action? = link.remote == nil ? .thread(link.id) : nil
                button(Rect(x:left-8,y:linkY,width:right-left+8,height:23),action,
                       link.agent.name + " · " + status,"person",tint:muted)
                linkY += 24
            }
            canvas.box(Rect(x:body.minX+22,y:y+height-1,width:body.width-44,height:1),line)
        }
        return y
    }

    func drawBoard(_ body: Rect, _ top: CGFloat) -> CGFloat {
        let x = body.minX+26, right = body.maxX-26, w = max(1,right-x)
        if pages.posts.isEmpty {
            if pages.loading { pageEmpty(body,"Loading messages…","","ellipsis") }
            else if pages.failed {
                pageEmpty(body,"Unable to load messages","","exclamationmark.circle",action:.page(.refresh),label:"Try again")
            } else if pages.boardField.stringValue.isEmpty {
                pageEmpty(body,"No messages yet","Post a shared update or steer a specific agent.","bubble.left.and.bubble.right")
            } else { pageEmpty(body,"No matches","Try another search.","magnifyingglass") }
            return top
        }
        var y = top
        for post in pages.posts.reversed() {
            y += 16
            let sender = snapshot.state.agent(post.sender)
            let date = post.timestamp.formatted(.dateTime.month(.abbreviated).day().hour().minute())
            let stamp = w > 320 ? canvas.label(date,0,0,160,11,faint,measure:true).width : 0
            let direct = post.recipient != nil
            badge(direct ? "arrow.up.right" : "megaphone",x,y,14,direct ? accent : muted)
            let span = max(0,w-stamp-28)
            let first = direct ? (span-22)/2 : span
            func path(_ value: String, _ left: CGFloat, _ width: CGFloat) {
                let target = snapshot.state.agent(value).map { Action.thread($0.id) } ?? .page(.copy(value))
                button(Rect(x:left,y:y-5,width:width,height:24),target,"")
                canvas.label(value,left+2,y,width-4,12,ink,bold:true)
            }
            path(post.sender,x+20,first)
            if let recipient = post.recipient {
                badge("arrow.right",x+first+24,y+1,12)
                path(recipient,x+first+42,first)
            }
            if stamp > 0 { canvas.label(date,right-stamp,y,stamp+1,11,faint) }
            y += 26
            let size = canvas.label(post.text,x,y,w,14,ink,wrap:true)
            if size.height > 0, canvas.clip.intersects(Rect(x:x,y:y,width:w,height:size.height)) {
                hits.append((Rect(x:x,y:y,width:w,height:size.height).intersection(canvas.clip),.page(.copy(post.text))))
            }
            y += size.height
            let local = post.author?.machineID == nil || post.author?.machineID == snapshot.multiplayer.machineID
            let remote = snapshot.multiplayer.agents.first {
                $0.machineID == post.author?.machineID && $0.path == post.sender
            }
            let recipient = local ? (sender?.retired == false ? sender?.id : nil) : remote?.id
            let reply = canPost && recipient != nil && post.sender != "/user"
            if !post.tags.isEmpty || reply {
                y += 10
                var cursor = x
                let end = right - (reply ? 65 : 0)
                for tag in post.tags {
                    let label = "#" + tag
                    let width = min(end-x,canvas.label(label,0,0,w,13,measure:true).width+22)
                    if cursor > x && cursor+width > end { cursor = x; y += 23 }
                    button(Rect(x:cursor,y:y,width:width,height:21),.page(.tag(tag)),label,tint:accent)
                    cursor += width
                }
                if reply, let recipient {
                    button(Rect(x:right-61,y:y,width:61,height:21),.page(.post(recipient)),"Reply",tint:accent)
                }
                y += 20
            }
            y += 16
            canvas.box(Rect(x:x,y:y,width:w,height:1),line)
            y += 1
        }
        if pages.hasOlder {
            button(Rect(x:body.midX-70,y:y+8,width:140,height:30),pages.loading ? nil : .page(.older),
                   pages.loading ? "Loading…" : "Load older posts",tint:accent)
            y += 46
        }
        return y
    }
}

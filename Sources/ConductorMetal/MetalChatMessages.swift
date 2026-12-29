import AppKit
import ConductorCore

extension Surface {
    func message(_ row: TranscriptItem, in rect: Rect, top: CGFloat?) -> CGFloat {
        guard let part = items.fragment else { return 0 }
        let mine = row.kind == .user
        let response = row.kind == .assistant || row.kind == .update
        if let icon = row.operationSymbol {
            let expanded = items.expanded.contains(row.id)
            let head:CGFloat = part.first ? 28 : 0
            let height = expanded ? canvas.label(part.text,0,0,max(1,rect.width-20),13,
                wrap:true,measure:true,style:.literal).height + 8 : 0
            if let y = top {
                if part.first {
                    let r = Rect(x:rect.minX,y:y,width:rect.width,height:23)
                    let action = row.linkedAgent.map(Action.thread) ?? .chat(.rich(.toggle(row.id)))
                    hits.append((r.intersection(canvas.clip),action))
                    if r.contains(hover) { canvas.box(r,backplate,5) }
                    let color = row.failed ? MetalColor.trouble : muted
                    badge(row.failed ? "xmark.circle" : row.streaming ? "ellipsis.circle" : icon,r.minX+5,y+5,13,color)
                    let title = row.text.isEmpty ? "Working…" : String(row.text.prefix(160))
                    canvas.label(title,r.minX+25,y+3,r.width-46,row.kind == .command ? 12 : 13,color)
                    badge(row.linkedAgent == nil ? (expanded ? "chevron.down" : "chevron.right") : "arrow.up.right",
                          r.maxX-15,y+7,9,faint)
                }
                if expanded {
                    let frame = Rect(x:rect.minX,y:y+head,width:rect.width,height:height)
                    canvas.box(frame,backplate,6)
                    richLabel(part.text,rect.minX+10,y+head+4,max(1,rect.width-20),13,row:row,style:.literal,start:part.start)
                    hits.append((frame.intersection(canvas.clip),.chat(.operation(row))))
                }
            }
            return head + height + (part.last ? 10 : 0)
        }
        let full = row.agentID == Agent.mainID && !filtered
        let header = !mine && (!response || full)
        let panel = !mine && !response
        let padding: CGFloat = mine ? 15 : (panel ? 13 : 0)
        let width = max(1,rect.width-2*padding-(mine ? 38 : 0))
        let style: MetalChatMarkdown.Style = row.kind == .problem ? .plain : part.style
        let size = canvas.label(part.text,0,0,width,15,wrap:true,measure:true,style:style)
        let files = part.last && localWidgets ? items.attachments(row,inspector:inspectorState,state:snapshot.state) : []
        let count = min(files.count,items.attachmentCount[row.id] ?? 4)
        let cards = CGFloat(count)*61 + (files.count > count ? 30 : 0)
        let quote = row.reply.flatMap { $0.canDisplay(in:row.agentID) ? $0 : nil }
        let strip = !row.streaming && (mine || row.kind == .assistant || row.canReply)
        let gap: CGFloat = mine ? 13 : 0
        let inset: CGFloat = mine ? 11 : (panel ? 13 : 0)
        let above: CGFloat = part.first ? gap+inset+(header ? 23 : 0)+(quote == nil ? 0 : 42) : 0
        let below: CGFloat = part.last ? inset+(strip ? 24 : 0)+15 : 0
        let total = above+size.height+cards+below
        guard let y = top else { return total }
        let clip = canvas.clip
        canvas.clip = clip.intersection(Rect(x:rect.minX,y:y,width:rect.width,height:total))
        defer { canvas.clip = clip }
        let compact = mine && part.first && part.last && quote == nil && files.isEmpty
        let x = compact ? rect.maxX-size.width-padding : rect.minX+padding+(mine ? 38 : 0)
        let ty = y+above
        let start = part.first ? y+gap : y-17
        let end = ty+size.height+cards+(part.last ? inset : 17)
        let r = Rect(x:x-padding,y:start,width:rect.maxX-x+padding,height:end-start)
        let target = Rect(x:rect.minX,y:y,width:rect.width,height:total-(part.last ? 15 : 0))
        hits.append((target.intersection(canvas.clip),.message(row)))
        if mine { canvas.box(r,MetalColor.message,17) }
        if panel { canvas.box(r,backplate,12) }
        if header && part.first {
            let label = response ? (row.isForUser ? "Conductor to you" : "Conductor   ·   Internal") :
                (row.author?.name ?? row.kind.rawValue.capitalized)
            let sender = row.linkedAgent ?? row.author?.id
            let model = row.producingModel.map { "   ·   " + $0 } ?? ""
            let canJump = sender.map { id in threads.contains { $0.id == id } } ?? false
            canvas.label(label + (canJump ? " ↗" : "") + model,x,start+inset,width,12,response ? muted : accent,bold:true)
            if canJump, let sender {
                hits.append((Rect(x:x,y:start+inset,width:width,height:20).intersection(canvas.clip),.thread(sender)))
            }
        }
        if let quote, part.first {
            canvas.box(Rect(x:x,y:ty-42,width:2,height:35),accent,1)
            canvas.label(quote.kind == .user ? "You" : quote.authorName,x+9,ty-42,width-10,12,accent,bold:true)
            canvas.label(quote.excerpt,x+9,ty-25,width-10,12,muted)
            hits.append((Rect(x:x,y:ty-42,width:width,height:36).intersection(canvas.clip),.chat(.jump(quote.itemID))))
        }
        let color = row.failed || row.kind == .problem ? MetalColor.trouble : ink
        if style == .plain {
            canvas.label(part.text,x,ty,width,15,color,wrap:true)
        } else {
            richLabel(part.text,x,ty,width,15,row:row,style:style,start:part.first && part.last ? nil : part.start)
        }
        var fileY = ty + size.height + 6
        for file in files.prefix(count) {
            let card = Rect(x:x,y:fileY,width:min(360,width),height:55)
            if card.intersects(canvas.clip) { attachmentCard(file,card) }
            fileY += 61
        }
        if files.count > count {
            canvas.label("Show more files (\(files.count-count))",x,fileY,width,13,accent)
            hits.append((Rect(x:x,y:fileY,width:width,height:23).intersection(canvas.clip),.chat(.rich(.more(row.id)))))
        }
        if strip && part.last && (!mine || target.contains(hover)) {
            drawMessageActions(row,rect:rect,y:end+6)
        }
        return total
    }

    private func attachmentCard(_ file:ProjectArtifact,_ card:Rect) {
        canvas.box(card,card.contains(hover) ? line : backplate,9)
        let symbol:String = switch file.kind {
        case .image: "photo"
        case .video: "film"
        case .audio: "waveform"
        case .folder: "folder"
        case .app: "app.dashed"
        case .pdf: "doc.richtext"
        case .file: "doc"
        }
        if let texture = inspectorState.thumbnail(file,view:self) {
            let factor = 44 / CGFloat(max(texture.width,texture.height))
            let w = CGFloat(texture.width)*factor, h = CGFloat(texture.height)*factor
            canvas.box(Rect(x:card.minX+29-w/2,y:card.midY-h/2,width:w,height:h),MetalColor.white,image:texture)
        } else { badge(symbol,card.minX+17,card.midY-11,22,accent) }
        canvas.label(file.name,card.minX+58,card.minY+9,card.width-90,13,ink,bold:true)
        let status = inspectorState.missing.contains(file) ? "File unavailable" : file.kind.rawValue.capitalized
        canvas.label(status,card.minX+58,card.minY+29,card.width-90,11,muted)
        hits.append((card.intersection(canvas.clip),.inspect(.open(file))))
        let menu = Rect(x:card.maxX-29,y:card.midY-14,width:28,height:28)
        badge("ellipsis",menu.minX+6,menu.minY+6,16,muted)
        hits.append((menu.intersection(canvas.clip),.inspect(.menu(file))))
    }

    private func drawMessageActions(_ row: TranscriptItem, rect: Rect, y: CGFloat) {
        let mine = row.kind == .user
        var actions = [(String,Action)]()
        if editable && row.canReply && row.agentID == selected {
            if mine { actions.append(("pencil",.chat(.edit(row)))) }
            actions.append(("arrowshape.turn.up.left",.chat(.reply(row))))
        }
        actions.append(("doc.on.doc",.chat(.copy(row))))
        if editable && !row.text.isEmpty {
            actions.append(("bubble.left.and.bubble.right",.sideChat(.message(row))))
        }
        let time = clock.string(from:row.timestamp)
        let w = canvas.label(time,0,0,110,11,measure:true).width
        var x = mine ? rect.maxX-CGFloat(actions.count)*24 : rect.minX
        if mine { canvas.label(time,x-w-6,y+2,w,11,faint) }
        for (symbol,action) in actions {
            let r = Rect(x:x,y:y,width:18,height:18)
            if r.contains(hover) { canvas.box(r,line,4) }
            badge(symbol,x+3,y+3,12,r.contains(hover) ? ink : faint)
            hits.append((r.intersection(canvas.clip),action))
            x += 24
        }
        if !mine { canvas.label(time,x,y+2,w,11,faint) }
    }
}

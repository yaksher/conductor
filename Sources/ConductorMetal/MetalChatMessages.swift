import AppKit
import ConductorCore

extension Surface {
    func message(_ row: TranscriptItem, in rect: Rect, top: CGFloat?) -> CGFloat {
        guard let part = items.fragment else { return 0 }
        let mine = row.kind == .user
        let response = row.kind == .assistant || row.kind == .update
        if let icon = row.operationSymbol {
            if let y = top {
                let r = Rect(x:rect.minX,y:y,width:rect.width,height:23)
                let action = row.linkedAgent.map(Action.thread) ?? .chat(.operation(row))
                hits.append((r.intersection(canvas.clip),action))
                if r.contains(hover) { canvas.box(r,backplate,5) }
                let color = row.failed ? 0xff9587 : muted
                badge(row.failed ? "xmark.circle" : icon,r.minX+5,y+5,13,color)
                canvas.label(part.text,r.minX+25,y+3,r.width-46,row.kind == .command ? 12 : 13,color)
                badge(row.linkedAgent == nil ? "chevron.right" : "arrow.up.right",r.maxX-15,y+7,9,faint)
            }
            return 38
        }
        let full = row.agentID == Agent.mainID && !filtered
        let header = !mine && (!response || full)
        let panel = !mine && !response
        let padding: CGFloat = mine ? 15 : (panel ? 13 : 0)
        let width = max(1,rect.width-2*padding-(mine ? 38 : 0))
        let style: MetalChatMarkdown.Style = (mine || response || row.kind == .report) ? part.style : .plain
        let size = canvas.label(part.text,0,0,width,15,wrap:true,measure:true,style:style)
        let quote = row.reply.flatMap { $0.canDisplay(in:row.agentID) ? $0 : nil }
        let strip = !row.streaming && (mine || row.kind == .assistant || row.canReply)
        let gap: CGFloat = mine ? 13 : 0
        let inset: CGFloat = mine ? 11 : (panel ? 13 : 0)
        let above: CGFloat = part.first ? gap+inset+(header ? 23 : 0)+(quote == nil ? 0 : 42) : 0
        let below: CGFloat = part.last ? inset+(strip ? 24 : 0)+15 : 0
        let total = above+size.height+below
        guard let y = top else { return total }
        let clip = canvas.clip
        canvas.clip = clip.intersection(Rect(x:rect.minX,y:y,width:rect.width,height:total))
        defer { canvas.clip = clip }
        let compact = mine && part.first && part.last && quote == nil
        let x = compact ? rect.maxX-size.width-padding : rect.minX+padding+(mine ? 38 : 0)
        let ty = y+above
        let start = part.first ? y+gap : y-17
        let end = ty+size.height+(part.last ? inset : 17)
        let r = Rect(x:x-padding,y:start,width:rect.maxX-x+padding,height:end-start)
        let target = Rect(x:rect.minX,y:y,width:rect.width,height:total-(part.last ? 15 : 0))
        hits.append((target.intersection(canvas.clip),.message(row)))
        if mine { canvas.box(r,0x2b303a,17) }
        if panel { canvas.box(r,backplate,12) }
        if header && part.first {
            let label = response ? (row.isForUser ? "Conductor to you" : "Conductor   ·   Internal") :
                (row.author?.name ?? row.kind.rawValue.capitalized)
            canvas.label(label,x,start+inset,width,12,response ? muted : accent,bold:true)
        }
        if let quote, part.first {
            canvas.box(Rect(x:x,y:ty-42,width:2,height:35),accent,1)
            canvas.label(quote.kind == .user ? "You" : quote.authorName,x+9,ty-42,width-10,12,accent,bold:true)
            canvas.label(quote.excerpt,x+9,ty-25,width-10,12,muted)
            hits.append((Rect(x:x,y:ty-42,width:width,height:36).intersection(canvas.clip),.chat(.jump(quote.itemID))))
        }
        let color = row.failed || row.kind == .problem ? 0xffada2 : ink
        canvas.label(part.text,x,ty,width,15,color,wrap:true,style:style)
        if strip && part.last && (!mine || target.contains(hover)) {
            drawMessageActions(row,rect:rect,y:end+6)
        }
        return total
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

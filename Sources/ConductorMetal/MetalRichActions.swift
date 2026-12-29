import AppKit
import ConductorCore

enum MetalRichAction {
    case toggle(String), more(String)
    case link(URL, TranscriptItem?)
    case copy(String, Bool)
    case table(String, String, String.Index)
    enum CodeAction { case copy, review, menu }
    case code(String, String, TranscriptItem?, String.Index?, Int, Bool, CodeAction)
}

extension Surface {
    @discardableResult
    func richLabel(_ text:String, _ x:CGFloat, _ y:CGFloat, _ width:CGFloat, _ pt:CGFloat = 14,
                   measure:Bool = false, agentID:String? = nil, projectCommands:Bool = false, messageID:UUID? = nil,
                   row:TranscriptItem? = nil, style:MetalChatMarkdown.Style = .prose,
                   start:String.Index? = nil) -> CGSize {
        let size = canvas.label(text,x,y,width,pt,ink,wrap:true,measure:true,style:style)
        guard !measure, width >= 1, style != .plain,
              canvas.clip.intersects(Rect(x:x,y:y,width:size.width,height:size.height)) else { return size }
        let layout = canvas.richLayout(text,width:width,pt:pt,style:style)
        canvas.selection.validate(self)
        let source:MetalRichSelection.Source?
        if let row, let revision = items.revision(row.id) { source = .thread(row.id,revision) }
        else if let messageID { source = agentID == nil ? .human(messageID) : .side(messageID) }
        else { source = nil }
        let registered = source.map {
            canvas.selection.add(layout,origin:CGPoint(x:x,y:y),row:$0,fragment:row == nil ? nil : items.fragment,canvas:canvas)
        }
        let previous = canvas.clip
        defer { canvas.clip = previous }
        let viewport = previous.intersection(Rect(x:x,y:y,width:size.width,height:size.height))
        if layout.overflow.isEmpty {
            canvas.label(text,x,y,width,pt,ink,wrap:true,style:style)
        } else {
            // Composite the visible columns of each overflow block separately.
            // Prose, headings and copy controls remain fixed while panning.
            func paint(_ top:CGFloat,_ bottom:CGFloat,_ dx:CGFloat) {
                guard bottom > top else { return }
                canvas.clip = viewport.intersection(Rect(x:x,y:y+top,width:size.width,height:bottom-top))
                if !canvas.clip.isEmpty {
                    canvas.label(text,x-dx,y,width,pt,ink,wrap:true,style:style,rasterWidth:layout.rasterWidth)
                }
            }
            var top:CGFloat = 0
            for block in layout.overflow {
                let dx = registered?.offsets[block.ordinal] ?? 0
                paint(top,block.top,0)
                paint(block.top,block.bottom,dx)
                let track = size.width-4, thumb = max(10,track*size.width/block.width)
                let progress = dx/max(1,block.width-size.width)
                canvas.clip = viewport
                canvas.box(Rect(x:x+2+(track-thumb)*progress,y:y+block.bottom-2,width:thumb,height:2),faint,1)
                top = block.bottom
            }
            paint(top,size.height,0)
            canvas.clip = previous
        }
        for (region,target) in layout.targets {
            let dx = registered?.offset(at:region.midY) ?? 0
            let rect = region.offsetBy(dx:x-dx,dy:y).intersection(viewport)
            let action:MetalRichAction
            switch target {
            case .link(let url):
                let sender = row ?? agentID.map { TranscriptItem(agentID:$0,kind:.assistant,text:"") }
                action = .link(url,sender)
            case .copy(let source,let table):
                if table, let row, let start { action = .table(source,row.text,start) }
                else { action = .copy(source,table) }
            case .code(let language,let source,let codeIndex):
                let eligible = localWidgets && MetalChatMarkdown.canReview(language,source) &&
                    (projectCommands || (row?.agentID == selected && row?.streaming == false && row?.failed == false))
                let space = (row?.kind == .user ? min(width,size.width) : width) - region.maxX
                let separate = eligible && space >= 64
                if separate && !rect.isEmpty {
                    let review = Rect(x:x+region.maxX+10,y:y+region.minY,width:54,height:region.height)
                    canvas.label("▷ Run…",review.minX,review.minY,review.width,12,accent)
                    let run = MetalRichAction.code(language,source,row,start,codeIndex,projectCommands,.review)
                    hits.append((review.intersection(canvas.clip),.chat(.rich(run))))
                }
                action = .code(language,source,row,start,codeIndex,projectCommands,eligible && !separate ? .menu : .copy)
            }
            if !rect.isEmpty { hits.append((rect,.chat(.rich(action)))) }
        }
        return size
    }
}

extension Desktop {
    func handleRich(_ action:MetalRichAction) {
        switch action {
        case .toggle(let id): view.items.toggle(id); view.refresh()
        case .more(let id): view.items.attachmentCount[id,default:4] += 4; view.refresh()
        case .table(let part,let text,let start):
            let table = MetalChatMarkdown.completeTable(in:text,at:start,matching:part)
            handleRich(.copy(table ?? part,true))
        case .copy(let source,let table):
            let board = NSPasteboard.general
            board.clearContents()
            if table { board.setString(source,forType:.tabularText) }
            board.setString(source,forType:.string)
        case let .code(language,part,row,start,index,project,mode):
            var code = part
            if let row, let start {
                guard let original = MetalChatMarkdown.completeCode(in:row.text,at:start,index:index,language:language),
                      !part.isEmpty, original.contains(part) else {
                    // Never submit a chunk of a larger script for review.
                    return handleRich(.copy(part,false))
                }
                code = original
            }
            guard mode != .copy, view.localWidgets, MetalChatMarkdown.canReview(language,code),
                  project || (row?.agentID == view.selected && row?.streaming == false && row?.failed == false)
            else { return handleRich(.copy(code,false)) }
            if mode == .review {
                view.action?(.inspect(.command(code,project ? nil : row?.agentID)))
                return
            }
            let menu = Menu()
            menu.add("Copy code") { self.handleRich(.copy(code,false)) }
            menu.add("Review command…") { self.view.action?(.inspect(.command(code,project ? nil : row?.agentID))) }
            menu.show()
        case .link(let url,let row):
            guard let link = TranscriptLink(url) else { return }
            switch link {
            case .external(let destination):
                let dialog = Dialog("Open link?",destination.absoluteString)
                if dialog.confirm("Open"), !NSWorkspace.shared.open(destination) { notify("Can’t open this link.") }
            case .local(let path):
                guard let location, view.localWidgets else { return notify("Open a local project to follow file links.") }
                let root = row.flatMap { ProjectArtifact.checkout(for:$0,state:view.snapshot.state,location:location) }
                guard let file = ProjectArtifact(linkPath:path,relativeTo:root) else { return notify("Unsafe or unavailable file path.") }
                let menu = Menu()
                menu.add("Open Link") { self.view.action?(.inspect(.open(file))) }
                menu.add("Show in Finder") {
                    guard let url = self.view.dragURL(file) else { return self.notify("File unavailable.") }
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
                menu.add("Copy Path") { self.handleRich(.copy(file.url.path,false)) }
                menu.show()
            }
        }
    }
}

extension MetalChatMarkdown {
    /// Parse a contiguous table only on copy, including rows beyond the
    /// visible slice. Match its TSV to avoid copying a neighbouring table.
    static func completeTable(in text:String, at start:String.Index, matching part:String) -> String? {
        var begin = start
        while begin > text.startIndex {
            let previous = text.index(before:begin)
            let prior = text[..<previous].lastIndex(where:\.isNewline).map { text.index(after:$0) } ?? text.startIndex
            guard text[prior..<begin].contains("|") else { break }
            begin = prior
        }
        let horizon = text.index(start,offsetBy:4096,limitedBy:text.endIndex) ?? text.endIndex
        var cursor = begin
        while cursor < horizon {
            begin = cursor
            while cursor < text.endIndex {
                let end = text[cursor...].firstIndex(where:\.isNewline) ?? text.endIndex
                let row = text[cursor..<end]
                cursor = end < text.endIndex ? text.index(after:end) : end
                if !row.contains("|") {
                    if begin < row.startIndex { cursor = row.startIndex }
                    else { begin = cursor }
                    break
                }
            }
            guard begin < cursor else { continue }
            let source = String(text[begin..<cursor])
            for case let .table(body,columns) in MarkdownDocument(source,dark:NSAppearance.currentDrawing().isDark).blocks {
                let tsv = MarkdownTableClipboard.tabularText(body,columns:columns)
                let header = part.prefix(while:{ !$0.isNewline })
                guard tsv.hasPrefix(header), tsv.contains(part.dropFirst(header.count)) else { continue }
                return tsv
            }
        }
        return nil
    }

    /// Resolve the exact fenced body only when the user requests it. A fragment
    /// may start inside a fence and can contain several other code blocks.
    static func completeCode(in text:String, at start:String.Index, index:Int, language:String? = nil) -> String? {
        func matches(_ opening:String?) -> Bool {
            guard let language else { return true }
            guard let opening, let marker = fence(opening[...]) else { return false }
            let hint = opening.dropFirst(marker.count).split(whereSeparator: \.isWhitespace).first
            return (hint.map(String.init) ?? "Code") == language
        }
        var opening:String?
        var begin = text.startIndex
        var ordinal = 0
        var cursor = text.startIndex
        while cursor < text.endIndex {
            let end = text[cursor...].firstIndex(where:\.isNewline) ?? text.endIndex
            let after = end == text.endIndex ? end : text.index(after:end)
            let next = nextFence(opening,line:text[cursor..<end])
            if next != opening {
                if opening == nil { begin = after }
                else if cursor >= start {
                    if ordinal == index {
                        guard matches(opening) else { return nil }
                        var body = text[begin..<cursor]
                        if body.last?.isNewline == true { body = body.dropLast() }
                        return String(body)
                    }
                    ordinal += 1
                }
                opening = next
            }
            cursor = after
        }
        return opening != nil && matches(opening) && ordinal == index ? String(text[begin...]) : nil
    }
}

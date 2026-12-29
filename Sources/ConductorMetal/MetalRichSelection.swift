import AppKit

/// Only the two endpoint layouts outlive the viewport. Intervening text comes
/// from the immutable message on copy, never from an accumulated drag buffer.
@MainActor final class MetalRichSelection {
    struct Scope:Equatable {
        let generation:UUID
        let project, audience, thread:String
        let page:MetalPage
        let filtered, sideOpen:Bool
        let side:UUID?
        let humanScope, primary, split:String?
        let directory:ObjectIdentifier?
    }
    enum Source:Hashable {
        case thread(String,Int)
        case side(UUID)
        case human(UUID)
    }
    struct Key:Hashable {
        let row:Source
        let start:String.Index?
    }
    struct Region {
        let key:Key
        let end:String.Index?
        let layout:MetalRichLayout
        let origin:CGPoint
        let visible:Rect
        var offsets = [Int:CGFloat]()
        @MainActor func offset(at y:CGFloat) -> CGFloat {
            guard let block = layout.overflow.first(where:{ $0.contains(y) }) else { return 0 }
            return offsets[block.ordinal] ?? 0
        }
        @MainActor func position(_ p:CGPoint) -> Int {
            layout.position(CGPoint(x:p.x-origin.x+offset(at:p.y-origin.y),y:p.y-origin.y))
        }
    }
    struct Endpoint {
        let region:Region
        let index:Int
    }

    var regions = [Region]()
    private var offsets = [Key:[Int:CGFloat]]()

    func scroll(at point:CGPoint, delta:CGFloat) -> Bool {
        guard delta.isFinite, delta != 0,
              let region = regions.last(where:{ $0.visible.contains(point) }),
              let block = region.layout.overflow.first(where:{ $0.contains(point.y-region.origin.y) }) else { return false }
        if offsets.count > 128 { offsets.removeAll() }
        let current = region.offsets[block.ordinal] ?? 0
        let limit = block.width-region.layout.size.width
        offsets[region.key,default:[:]][block.ordinal] = min(limit,max(0,current-delta))
        return true
    }
    var scope:Scope?
    var anchor:Endpoint?
    var cursor:Endpoint?
    var tracking = false
    var dragPoint:CGPoint?
    var click:Action?
    var scrollTask:Task<Void,Never>?
    func clear() {
        tracking = false
        anchor = nil
        cursor = nil
        click = nil
        dragPoint = nil
        scrollTask?.cancel()
        scrollTask = nil
    }

    func validate(_ view:Surface) {
        let current = view.richScope
        if scope != current {
            clear()
            regions.removeAll()
            offsets.removeAll()
            scope = current
        } else if let row = anchor?.region.key.row, !view.containsRichMessage(row) {
            clear()
        }
    }

    private var endpoints:(Endpoint,Endpoint)? {
        guard let a = anchor, let b = cursor, a.region.key.row == b.region.key.row else { return nil }
        if let x = a.region.key.start, let y = b.region.key.start, x != y { return x < y ? (a,b) : (b,a) }
        return a.index <= b.index ? (a,b) : (b,a)
    }

    func range(in region:Region) -> NSRange? {
        guard let (first,last) = endpoints, region.key.row == first.region.key.row else { return nil }
        let key = region.key
        if let start = key.start, let a = first.region.key.start, let b = last.region.key.start,
           !(a...b).contains(start) { return nil }
        let lo = key == first.region.key ? first.index : 0
        let hi = key == last.region.key ? last.index : region.layout.length
        guard lo < hi, hi <= region.layout.length else { return nil }
        return NSRange(location:lo,length:hi-lo)
    }

    func text(in transcript:Transcript) -> String? {
        guard let (first,last) = endpoints else { return nil }
        let a = first.region, b = last.region
        if case .thread(let id,let revision) = a.key.row, transcript.revision(id) != revision { return nil }
        if a.key == b.key {
            return range(in:a).map { a.layout.selectedText($0) }
        }
        guard case .thread(let id,_) = a.key.row, let end = a.end, let start = b.key.start,
              let original = transcript.original(id), end <= start, start <= original.endIndex else { return nil }
        var value = a.layout.selectedText(NSRange(location:first.index,length:a.layout.length-first.index))
        // Markdown may consume a trailing line terminator. Never insert one at
        // an arbitrary soft wrap, including the seam of a single long line.
        if end > original.startIndex, value.last?.isNewline != true {
            let ch = original[original.index(before:end)]
            if ch.isNewline { value.append(ch) }
        }
        value += original[end..<start]
        value += b.layout.selectedText(NSRange(location:0,length:last.index))
        return value
    }

    func add(_ layout:MetalRichLayout,origin:CGPoint,row:Source,fragment:Transcript.Fragment?,canvas:Canvas) -> Region {
        let key = Key(row:row,start:fragment?.start)
        let frame = Rect(origin:origin,size:layout.size).intersection(canvas.clip)
        var region = Region(key:key,end:fragment?.end,layout:layout,origin:origin,visible:frame)
        if let saved = offsets[key] {
            for block in layout.overflow {
                region.offsets[block.ordinal] = min(saved[block.ordinal] ?? 0,max(0,block.width-layout.size.width))
            }
        }
        regions.append(region)
        guard let range = range(in:region) else { return region }
        for rect in layout.selectionRects(range) {
            canvas.box(rect.offsetBy(dx:origin.x-region.offset(at:rect.midY),dy:origin.y).intersection(frame),MetalColor.highlight)
        }
        return region
    }

    func update(_ point:CGPoint) {
        guard let key = anchor?.region.key else { return }
        let group = regions.filter { $0.key.row == key.row }.sorted { $0.origin.y < $1.origin.y }
        guard let last = group.first(where:{ $0.visible.maxY >= point.y }) ?? group.last else { return }
        cursor = Endpoint(region:last,index:last.position(point))
    }
}

extension Surface {
    var richScope:MetalRichSelection.Scope {
        .init(generation:items.selectionScope,project:projectName,audience:MetalShellPosition.scope(snapshot),
              thread:selected,page:page,filtered:filtered,sideOpen:sideChatVisible,side:sideChat.selected,
              humanScope:snapshot.humanChat?.scope,primary:human.primary,split:human.split,
              directory:human.directory.map(ObjectIdentifier.init))
    }

    func containsRichMessage(_ source:MetalRichSelection.Source) -> Bool {
        switch source {
        case .thread(let id,let revision): return page == .thread && items.revision(id) == revision
        case .side(let id):
            return sideChatVisible && snapshot.visibleSideChats.contains { chat in
                chat.id == sideChat.selected && chat.messages.contains { $0.id == id }
            }
        case .human(let id):
            return [human.primary,human.split].compactMap { $0 }.contains { channel in
                human.directory?.conversation(channel)?.messages.contains { $0.id == id } == true
            }
        }
    }

    func beginRichSelection(at p:CGPoint) -> Bool {
        let selection = canvas.selection
        selection.validate(self)
        selection.clear()
        guard !inspectorFrame.contains(p), let region = selection.regions.last(where:{ $0.visible.contains(p) }),
              containsRichMessage(region.key.row) else { return false }
        if let i = target(p) {
            switch hits[i].1 {
            case .message, .chat(.operation), .sideChat(.read): selection.click = hits[i].1
            case .ignore: break
            default: return false
            }
        }
        selection.tracking = true
        selection.anchor = .init(region:region,index:region.position(p))
        window?.makeFirstResponder(self)
        refresh()
        return true
    }

    func dragRichSelection(to p:CGPoint) -> Bool {
        let selection = canvas.selection
        selection.validate(self)
        guard selection.tracking, selection.anchor != nil else { return false }
        selection.click = nil
        selection.dragPoint = p
        selection.update(p)
        refresh()
        return true
    }

    func finishRichSelection() -> Bool {
        let selection = canvas.selection
        selection.validate(self)
        guard selection.tracking, selection.anchor != nil else { return false }
        selection.tracking = false
        selection.dragPoint = nil
        selection.scrollTask?.cancel()
        selection.scrollTask = nil
        let click = selection.click
        selection.click = nil
        if let click { selection.clear(); action?(click) }
        return true
    }

    @discardableResult func copyRichSelection() -> Bool {
        let selection = canvas.selection
        selection.validate(self)
        guard let value = selection.text(in:items), !value.isEmpty else { return false }
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(value,forType:.string)
    }

    @objc func copy(_ sender:Any?) { copyRichSelection() }

    func scrollRich(at point:CGPoint,event:NSEvent) -> Bool {
        canvas.selection.validate(self)
        let dx = event.scrollingDeltaX, dy = event.scrollingDeltaY
        let shift = event.modifierFlags.contains(.shift)
        guard abs(dx) > abs(dy) || shift else { return false }
        let delta = (shift && dx == 0 ? dy : dx) * (event.hasPreciseScrollingDeltas ? 1 : 30)
        guard canvas.selection.scroll(at:point,delta:delta) else { return false }
        refresh()
        return true
    }

    func finishRichFrame() {
        let selection = canvas.selection
        selection.validate(self)
        guard let point = selection.dragPoint, let source = selection.anchor?.region.key.row else { return }
        selection.update(point)
        guard case .thread(let id,_) = source, selection.scrollTask == nil,
              let top = selection.regions.filter({ $0.key.row == source }).map(\.visible.minY).min(),
              let bottom = selection.regions.filter({ $0.key.row == source }).map(\.visible.maxY).max() else { return }
        let distance = point.y < top+10 ? top+10-point.y : min(0,bottom-10-point.y)
        guard distance != 0,
              let edge = selection.regions.first(where:{ $0.key.row == source &&
                  (distance > 0 ? $0.visible.minY == top : $0.visible.maxY == bottom) }),
              let original = items.original(id) else { return }
        if distance > 0, edge.key.start == original.startIndex, edge.origin.y >= top { return }
        if distance < 0, edge.end == original.endIndex, edge.origin.y+edge.layout.size.height <= bottom { return }
        selection.scrollTask = Task { [weak self] in
            try? await Task.sleep(for:.milliseconds(24))
            guard let self, !Task.isCancelled else { return }
            canvas.selection.scrollTask = nil
            canvas.selection.validate(self)
            guard canvas.selection.dragPoint == point else { return }
            items.scroll(max(-32,min(32,distance)))
            refresh()
        }
    }
}

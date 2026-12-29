import AppKit

/// Keep TextKit geometry for the visible fragments. Neither selection nor
/// hit testing needs an NSTextView over the Metal surface.
@MainActor final class MetalRichSelection {
    struct Key:Hashable {
        let row:String?
        let start:String.Index?
        let layout:ObjectIdentifier
        let occurrence:Int
    }
    struct Region {
        let key:Key
        let layout:MetalRichLayout
        let origin:CGPoint
        let visible:Rect
        @MainActor func position(_ p:CGPoint) -> Int {
            layout.position(CGPoint(x:p.x-origin.x,y:p.y-origin.y))
        }
    }
    var regions = [Region]()
    var anchor:(Key,Int)?
    var ranges = [Key:NSRange]()
    var value = ""
    var click:Action?

    func add(_ layout:MetalRichLayout,origin:CGPoint,row:String?,start:String.Index?,canvas:Canvas) {
        let key = Key(row:row,start:start,layout:ObjectIdentifier(layout),
                      occurrence:row == nil ? regions.filter { $0.layout === layout }.count : 0)
        let frame = Rect(origin:origin,size:layout.size).intersection(canvas.clip)
        regions.append(Region(key:key,layout:layout,origin:origin,visible:frame))
        guard let range = ranges[key], NSMaxRange(range) <= layout.length else { return }
        for rect in layout.selectionRects(range) {
            canvas.box(rect.offsetBy(dx:origin.x,dy:origin.y),0x355677)
        }
    }

    func update(_ point:CGPoint) {
        guard let (key,position) = anchor else { return }
        let group = regions.filter { key.row == nil ? $0.key == key : $0.key.row == key.row }
            .sorted { $0.origin.y < $1.origin.y }
        guard let first = group.firstIndex(where:{ $0.key == key }),
              let last = group.firstIndex(where:{ $0.visible.maxY >= point.y }) ?? group.indices.last else { return }
        ranges.removeAll()
        value = ""
        let end = group[last].position(point)
        for index in min(first,last)...max(first,last) {
            let region = group[index]
            let a = index == first ? position : (first < last ? 0 : region.layout.length)
            let b = index == last ? end : (first < last ? region.layout.length : 0)
            guard a != b else { continue }
            let range = NSRange(location:min(a,b),length:abs(a-b))
            ranges[region.key] = range
            if !value.isEmpty && !value.hasSuffix("\n") { value += "\n" }
            value += region.layout.selectedText(range)
        }
    }
}

extension Surface {
    func beginRichSelection(at p:CGPoint) -> Bool {
        let selection = canvas.selection
        selection.value = ""
        selection.ranges.removeAll()
        selection.click = nil
        selection.anchor = nil
        guard let region = selection.regions.last(where:{ $0.visible.contains(p) }) else { return false }
        if let i = target(p) {
            switch hits[i].1 {
            case .message, .chat(.operation): selection.click = hits[i].1
            case .ignore: break
            default: return false
            }
        }
        selection.anchor = (region.key,region.position(p))
        window?.makeFirstResponder(self)
        refresh()
        return true
    }

    func dragRichSelection(to p:CGPoint) -> Bool {
        guard canvas.selection.anchor != nil else { return false }
        canvas.selection.click = nil
        canvas.selection.update(p)
        refresh()
        return true
    }

    func finishRichSelection() -> Bool {
        guard canvas.selection.anchor != nil else { return false }
        canvas.selection.anchor = nil
        let click = canvas.selection.click
        canvas.selection.click = nil
        if let click { action?(click) }
        return true
    }

    @discardableResult func copyRichSelection() -> Bool {
        let selection = canvas.selection
        guard !selection.value.isEmpty, selection.regions.contains(where:{ selection.ranges[$0.key] != nil }) else { return false }
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(selection.value,forType:.string)
    }

    @objc func copy(_ sender:Any?) { copyRichSelection() }
}

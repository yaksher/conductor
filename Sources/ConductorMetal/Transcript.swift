import AppKit
import ConductorCore

/// The bottom visible row is the scroll anchor. Wheel deltas cross only the
/// intervening rows. No measurement pass over the full history is required.
@MainActor final class Transcript {
    private(set) var items: [TranscriptItem] = []
    private var index: [String:Int] = [:]
    private var anchor: Int?
    private var offset: CGFloat = 0
    private var chunks = [String:[String]]()
    var following: Bool { anchor == nil && offset == 0 }
    var firstSequence: Int64 { items.first?.sequence ?? .max }
    var needsEarlier = false
    var hasEarlier = false
    private(set) var visited = 0

    func reset(_ page: [TranscriptItem], earlier: Bool = false) {
        items = page
        index = Dictionary(uniqueKeysWithValues: page.enumerated().map { ($1.id,$0) })
        chunks.removeAll()
        hasEarlier = earlier
        latest()
    }

    func prepend(_ page: [TranscriptItem]) {
        let unique = page.filter { index[$0.id] == nil }
        if let anchor { self.anchor = anchor + unique.count }
        items.insert(contentsOf: unique, at: 0)
        index = Dictionary(uniqueKeysWithValues: items.enumerated().map { ($1.id,$0) })
        hasEarlier = page.count == 100
    }

    func receive(_ row: TranscriptItem, visible: Bool) {
        chunks[row.id] = nil
        if let i = index[row.id] {
            if visible { items[i] = row }
            else {
                items.remove(at: i)
                if let anchor, anchor >= i { self.anchor = max(0,anchor-1) }
                index[row.id] = nil
                for n in i..<items.count { index[items[n].id] = n }
            }
        } else if visible {
            if let last = items.last, row.sequence < last.sequence {
                guard row.sequence >= firstSequence else { return }
                let pos = items.firstIndex { $0.sequence > row.sequence } ?? items.count
                if let anchor, pos <= anchor { self.anchor = anchor + 1 }
                items.insert(row, at: pos)
                for n in pos..<items.count { index[items[n].id] = n }
            } else {
                index[row.id] = items.count
                items.append(row)
            }
        }
    }

    func latest() { offset = 0; anchor = nil; needsEarlier = false }
    func scroll(_ delta: CGFloat) {
        guard !items.isEmpty else { return }
        if anchor == nil { anchor = items.count - 1 }
        offset += delta
    }

    func parts(_ item: TranscriptItem) -> [String] {
        if let cached = chunks[item.id] { return cached }
        let files = item.files.map { "↳ " + $0.lastPathComponent }
        let text = ([item.text.isEmpty ? (item.detail ?? "…") : item.text] + files).joined(separator: "\n")
        // Split tall content into bounded textures, including newline-heavy logs.
        var result: [String] = []
        var start = text.startIndex
        var n = 0, lines = 0
        for i in text.indices {
            if text[i] == "\n" { lines += 1 }
            n += 1
            if lines >= 28 || n >= 640 || (n > 510 && text[i].isWhitespace) {
                let end = text.index(after: i)
                result.append(String(text[start..<end]))
                start = end; n = 0; lines = 0
            }
        }
        if start < text.endIndex { result.append(String(text[start...])) }
        chunks[item.id] = result
        return result
    }

    func layout(in rect: Rect, height: (TranscriptItem) -> CGFloat, draw: (TranscriptItem,CGFloat,CGFloat) -> Void) {
        visited = 0
        guard !items.isEmpty else { latest(); return }
        var i = min(anchor ?? items.count-1, items.count-1)
        while offset < 0 && i < items.count-1 {
            i += 1
            offset += height(items[i])
        }
        offset = max(0,offset)
        while i > 0 && offset > 0 {
            let h = height(items[i])
            if offset < h { break }
            i -= 1; offset -= h
        }
        var visible = [(Int,CGFloat,CGFloat)]()
        var y = rect.maxY + offset
        var j = i
        while j >= 0 && y > rect.minY {
            let h = max(1,height(items[j]))
            y -= h
            visible.append((j,y,h))
            j -= 1
        }
        // Clamp at the oldest message. A short conversation starts at the top.
        var shift: CGFloat = 0
        if j < 0 && y > rect.minY {
            shift = rect.minY - y
            offset += shift
            while offset < 0 && i < items.count-1 {
                i += 1
                let h = height(items[i])
                visible.append((i,rect.maxY+offset-shift,h))
                offset += h
            }
            offset = max(0,offset)
        }
        anchor = i == items.count-1 && offset <= 0 ? nil : i
        needsEarlier = hasEarlier && j < 5
        visited = visible.count
        for (n,top,h) in visible { draw(items[n], top+shift,h) }
    }
}

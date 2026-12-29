import AppKit
import ConductorCore

extension TranscriptItem {
    var operationSymbol: String? {
        switch kind {
        case .command: "terminal"
        case .changes: "doc.text"
        case .tool: "wrench.and.screwdriver"
        case .review: "shield.lefthalf.filled"
        case .notice: linkedAgent == nil ? "info.circle" : "arrow.turn.down.right"
        default: nil
        }
    }
}

/// Discover adjacent fragments lazily from either end of a message. Remember
/// boundaries while it is onscreen so reversing direction doesn't reflow it.
private final class MessageBody {
    private(set) var text: String
    var attachments:[ProjectArtifact]?
    private var ends = [String.Index:String.Index]()
    private var contexts = [String.Index:MetalChatMarkdown.Style]()
    private var starts = [String.Index:String.Index]()

    init(_ item: TranscriptItem, compact: Bool = false) {
        if compact, item.operationSymbol != nil {
            // Keep the one-line summary bounded even for enormous commands.
            // The action opens the unabridged item, including its output.
            text = item.text.isEmpty ? "Working…" : String(item.text.prefix(160))
            return
        }
        text = item.text.isEmpty ? (item.detail ?? "…") : item.text
        if text.isEmpty { text = "…" }
        if item.operationSymbol != nil, let detail = item.detail, !detail.isEmpty, detail != text {
            text += "\n\n" + detail
        }
        text.makeContiguousUTF8()
    }

    /// Only the incomplete final fragment needs reshaping on a stream delta.
    /// Check the actual bytes (an update can also be an edit or replacement).
    func extend(_ item: TranscriptItem) -> Bool {
        attachments = nil
        guard item.operationSymbol == nil, item.files.isEmpty, !item.text.isEmpty else { return false }
        var update = item.text
        let matches = text.withUTF8 { old in
            update.withUTF8 { new in
                new.count >= old.count && memcmp(old.baseAddress!,new.baseAddress!,old.count) == 0
            }
        }
        guard matches else { return false }
        if update.utf8.count == text.utf8.count { return true }
        let tail = starts.removeValue(forKey: text.endIndex)
        text = update
        if let tail {
            // Grow forward from the old boundary. Splitting backwards on each
            // token would leave a tiny new fragment behind every frame.
            ends[tail] = nil
            contexts[tail] = nil
            _ = range(from:tail,backward:false)
        }
        return true
    }

    // A single row can stream indefinitely. Keep the visible breakpoints,
    // discarding distant ones in batches to bound the auxiliary dictionaries.
    func trim(keeping visible: Range<String.Index>) {
        guard ends.count > 512 else { return }
        ends = ends.filter { visible.contains($0.key) }
        contexts = contexts.filter { visible.contains($0.key) }
        starts = starts.filter { visible.contains($0.value) }
    }

    // Index only structural lines, never shape offscreen glyphs. Record the
    // opening line including its language, so backwards jumps into multi-MB
    // code work independently of where the viewport first lands.
    private var fences = [(String.Index,String?)]()
    private var scanned: String.Index?
    private var tableHeaders = [(String.Index,String?)]()
    private var previousLine: String?
    private func scan(to edge:String.Index) {
        var cursor = scanned ?? text.startIndex
        guard cursor < edge else { return }
        // Fast path for giant plain logs. Search UTF-8 in bulk without
        // allocating or walking every grapheme in unseen history.
        let bytes = text.utf8[cursor..<edge]
        if tableHeaders.last?.1 == nil, previousLine == nil,
           bytes.withContiguousStorageIfAvailable({ buffer in
               guard let p = buffer.baseAddress else { return false }
               return memchr(p,96,buffer.count) == nil && memchr(p,126,buffer.count) == nil &&
                   memchr(p,124,buffer.count) == nil
           }) == true {
            scanned = edge
            return
        }
        var open = fences.last?.1
        while cursor < edge {
            let end = text[cursor...].firstIndex(where: \.isNewline) ?? text.endIndex
            guard end < text.endIndex else { break }
            let line = text[cursor..<end]
            let next = MetalChatMarkdown.nextFence(open,line:line)
            if next != open { fences.append((cursor,next)); open = next }
            if open == nil, line.contains("|") {
                if let previousLine, previousLine.contains("|"), line.contains("-"),
                   line.allSatisfy({ "|:- \t".contains($0) }), line.utf8.count < 4096, previousLine.utf8.count < 4096 {
                    tableHeaders.append((cursor,previousLine+"\n"+line))
                }
                previousLine = line.utf8.count < 4096 ? String(line) : nil
            } else {
                if tableHeaders.last?.1 != nil { tableHeaders.append((cursor,nil)) }
                previousLine = nil
            }
            cursor = text.index(after:end)
        }
        scanned = cursor
    }

    func context(in range:Range<String.Index>) -> MetalChatMarkdown.Style {
        let start = range.lowerBound, end = range.upperBound
        guard start != text.startIndex || end != text.endIndex else { return .prose }
        if let style = contexts[start] { return style }
        scan(to:start)
        let style: MetalChatMarkdown.Style
        if let marker = fences.last(where:{ $0.0 < start })?.1 { style = .code(marker) }
        else if let header = tableHeaders.last(where:{ $0.0 < start })?.1 { style = .table(header) }
        else {
            func soft(_ edge:String.Index) -> Bool {
                edge > text.startIndex && edge < text.endIndex && !text[text.index(before:edge)].isNewline
            }
            var before = "", after = ""
            if soft(start) {
                let left = String(decoding:text.utf8[..<start].suffix(16384),as:UTF8.self)
                before = String(left.suffix(from:left.lastIndex(where:\.isNewline).map { left.index(after:$0) } ?? left.startIndex))
            }
            if soft(end) {
                let right = String(decoding:text.utf8[end...].prefix(16384),as:UTF8.self)
                after = String(right.prefix(while:{ !$0.isNewline }))
            }
            let marks:Set<UInt8> = [42,95,96,126,91,93]
            style = before.utf8.contains(where:marks.contains) || after.utf8.contains(where:marks.contains)
                ? .inline(before,after) : .prose
        }
        contexts[start] = style
        return style
    }

    func range(from edge: String.Index, backward: Bool) -> Range<String.Index> {
        if backward, let start = starts[edge] { return start..<edge }
        if !backward, let end = ends[edge] { return edge..<end }
        var cursor = edge
        var lines = 0
        for count in 1...4096 {
            let i = backward ? text.index(before: cursor) : cursor
            let c = text[i]
            // Put a line break at the end of the older fragment in either
            // direction. This also handles CRLF and Unicode line separators.
            if c.isNewline { lines += 1 }
            let cut = lines >= 96 || (count > 2800 && c.isNewline) || (count > 3900 && c.isWhitespace)
            if backward && cut { break }
            cursor = backward ? i : text.index(after: i)
            if cut || cursor == text.startIndex || cursor == text.endIndex ||
                (backward ? starts[cursor] != nil : ends[cursor] != nil) { break }
        }
        let start = backward ? cursor : edge
        let end = backward ? edge : cursor
        starts[end] = start
        ends[start] = end
        return start..<end
    }
}

/// Anchor the bottom visible fragment. Wheel movement measures only fragments
/// crossed by the viewport, even when the entire conversation is one large row.
@MainActor final class Transcript {
    struct Fragment {
        let text: String
        let first, last: Bool
        let style: MetalChatMarkdown.Style
        let start: String.Index
        let end: String.Index
    }

    private struct Position: Hashable {
        var row: Int
        var range: Range<String.Index>
    }

    private(set) var items: [TranscriptItem] = []
    private(set) var selectionScope = UUID()
    private var revisions = [String:Int]()
    func revision(_ id:String) -> Int? { index[id] == nil ? nil : revisions[id,default:0] }
    func original(_ id:String) -> String? {
        guard let i = index[id] else { return nil }
        return bodies[id]?.text ?? MessageBody(items[i],compact:!expanded.contains(id)).text
    }
    private var index: [String:Int] = [:]
    private var bodies = [String:MessageBody]()
    private var anchor: Position?
    private var anchorHeight: CGFloat = 0
    private var offset: CGFloat = 0
    private var delta: CGFloat = 0
    private(set) var fragment: Fragment?
    var readingAnchor: TranscriptItem? { anchor.map { items[$0.row] } }
    private(set) var expanded = Set<String>()
    var attachmentCount = [String:Int]()
    func toggle(_ id:String) {
        guard let i = index[id] else { return }
        revisions[id,default:0] += 1
        if !expanded.insert(id).inserted { expanded.remove(id) }
        bodies[id] = nil
        if anchor?.row == i { anchor = last(i); anchorHeight = 0; offset = 0 }
        if expanded.contains(id) { _ = jump(to:id) }
    }
    var following: Bool { jumpID == nil && anchor == nil && delta == 0 }
    var firstSequence: Int64 { items.first?.sequence ?? .max }
    var needsEarlier = false
    var hasEarlier = false
    private(set) var visited = 0
    private(set) var scrollIndicator: MetalScrollIndicator?

    func reset(_ page: [TranscriptItem], earlier: Bool = false) {
        selectionScope = UUID()
        revisions.removeAll()
        index.removeAll()
        items.removeAll()
        for item in page where index[item.id] == nil {
            index[item.id] = items.count
            items.append(item)
        }
        bodies.removeAll()
        expanded.removeAll()
        attachmentCount.removeAll()
        hasEarlier = earlier
        latest()
    }

    func prepend(_ page: [TranscriptItem]) {
        var seen = Set<String>()
        let unique = page.filter { index[$0.id] == nil && seen.insert($0.id).inserted }
        anchor?.row += unique.count
        items.insert(contentsOf: unique, at: 0)
        for i in items.indices { index[items[i].id] = i }
        hasEarlier = page.count == 100
    }

    func receive(_ row: TranscriptItem, visible: Bool) {
        if let i = index[row.id] {
            revisions[row.id,default:0] += 1
            if visible {
                items[i] = row
                if let body = bodies[row.id] {
                    let oldEnd = body.text.endIndex
                    if body.extend(row) {
                        if let position = anchor, position.row == i, position.range.upperBound == oldEnd {
                            anchor?.range = body.range(from: position.range.lowerBound, backward: false)
                        }
                    } else {
                        bodies[row.id] = nil
                        if anchor?.row == i { anchor = last(i); anchorHeight = 0 }
                    }
                }
            } else {
                bodies[row.id] = nil
                items.remove(at: i)
                if let position = anchor {
                    if position.row > i { anchor?.row -= 1 }
                    else if position.row == i {
                        anchor = items.isEmpty ? nil : last(max(0,i-1))
                        anchorHeight = 0
                        offset = 0
                    }
                }
                index[row.id] = nil
                for n in i..<items.count { index[items[n].id] = n }
            }
        } else if visible {
            if let last = items.last, row.sequence < last.sequence {
                guard row.sequence >= firstSequence else { return }
                let pos = items.firstIndex { $0.sequence > row.sequence } ?? items.count
                if let anchor, pos <= anchor.row { self.anchor?.row += 1 }
                items.insert(row, at: pos)
                for n in pos..<items.count { index[items[n].id] = n }
            } else {
                index[row.id] = items.count
                items.append(row)
            }
        }
    }

    private var jumpID: String?

    @discardableResult
    func jump(to id: String) -> Bool {
        guard index[id] != nil else { return false }
        latest()
        jumpID = id
        return true
    }

    func latest() { jumpID = nil; offset = 0; delta = 0; anchor = nil; anchorHeight = 0; needsEarlier = false }
    func scroll(_ amount: CGFloat) {
        guard !items.isEmpty, amount.isFinite, amount != 0 else { return }
        if anchor == nil { anchor = last(items.count-1) }
        delta += amount
    }

    private func body(_ i: Int) -> MessageBody {
        let item = items[i]
        if let cached = bodies[item.id] { return cached }
        let body = MessageBody(item,compact:!expanded.contains(item.id))
        bodies[item.id] = body
        return body
    }

    func attachments(_ row:TranscriptItem, inspector:MetalInspector, state:ProjectState) -> [ProjectArtifact] {
        guard let body = bodies[row.id], let source = inspector.files else { return [] }
        if let files = body.attachments { return files }
        let files = source.files(for:row,state:state)
        body.attachments = files
        return files
    }

    private func last(_ i: Int) -> Position {
        let b = body(i)
        return Position(row:i,range:b.range(from:b.text.endIndex,backward:true))
    }

    private func older(_ p: Position) -> Position? {
        let b = body(p.row)
        if p.range.lowerBound == b.text.startIndex { return p.row == 0 ? nil : last(p.row-1) }
        return Position(row:p.row,range:b.range(from:p.range.lowerBound,backward:true))
    }

    private func newer(_ p: Position) -> Position? {
        let same = p.range.upperBound != body(p.row).text.endIndex
        let row = same ? p.row : p.row+1
        guard row < items.count else { return nil }
        let b = body(row)
        return Position(row:row,range:b.range(from:same ? p.range.upperBound : b.text.startIndex,backward:false))
    }

    func parts(_ item: TranscriptItem) -> [String] {
        let body = MessageBody(item)
        var result = [String]()
        var start = body.text.startIndex
        while start < body.text.endIndex {
            let part = body.range(from:start,backward:false)
            result.append(String(body.text[part]))
            start = part.upperBound
        }
        return result
    }

    func layout(in rect: Rect, height: (TranscriptItem) -> CGFloat, draw: (TranscriptItem,CGFloat,CGFloat) -> Void) {
        visited = 0
        scrollIndicator = nil
        guard !items.isEmpty else { latest(); return }
        guard rect.height > 0 else { return }
        var measured = [Position:(Fragment,CGFloat)]()
        func measure(_ p: Position) -> CGFloat {
            if let cached = measured[p] { return cached.1 }
            let text = body(p.row).text
            let first = p.range.lowerBound == text.startIndex, last = p.range.upperBound == text.endIndex
            let part = Fragment(text:first && last ? text : String(text[p.range]), first:first, last:last,
                                style:items[p.row].operationSymbol == nil ? body(p.row).context(in:p.range) : .literal,
                                start:p.range.lowerBound,end:p.range.upperBound)
            fragment = part
            let h = max(1,height(items[p.row]))
            measured[p] = (part,h)
            return h
        }

        var bottom = anchor ?? last(items.count-1)
        // Position the first fragment at the top, filling downward through
        // the normal anchor path without measuring intervening history.
        if let id = jumpID, let row = index[id] {
            let b = body(row)
            bottom = Position(row: row, range: b.range(from: b.text.startIndex, backward: false))
            offset = measure(bottom) - rect.height
        }
        jumpID = nil
        if anchorHeight > 0 {
            // Hold the fragment's top in place when its tail grows or rewraps.
            offset = max(0,offset + measure(bottom) - anchorHeight)
        }
        let limit = max(1,rect.height)*4
        offset += min(limit,max(-limit,delta))
        delta = 0
        while offset < 0, let next = newer(bottom) {
            bottom = next
            offset += measure(bottom)
        }
        offset = max(0,offset)
        while offset >= measure(bottom) {
            offset -= measure(bottom)
            guard let previous = older(bottom) else {
                offset = max(0,measure(bottom)-rect.height)
                break
            }
            bottom = previous
        }

        var visible = [(Position,CGFloat)]()
        var y = rect.maxY + offset
        var top = bottom
        while true {
            y -= measure(top)
            visible.append((top,y))
            guard y > rect.minY, let previous = older(top) else { break }
            top = previous
        }
        // Fill beneath the oldest message, aligning short conversations to the top.
        let shift = min(0,rect.minY-y)
        offset += shift
        while offset < 0, let next = newer(bottom) {
            bottom = next
            visible.append((bottom,rect.maxY+offset-shift))
            offset += measure(bottom)
        }
        offset = max(0,offset)
        let tail = bottom.row == items.count-1 && bottom.range.upperBound == body(bottom.row).text.endIndex
        anchor = tail && offset == 0 ? nil : bottom
        anchorHeight = anchor == nil ? 0 : measure(bottom)
        needsEarlier = hasEarlier && top.row <= 5 && top.range.lowerBound == body(top.row).text.startIndex
        // Virtual rows have unknown offscreen heights. Use the measured edge
        // fragments to locate the visible interval in the loaded transcript,
        // including partial chunks of a single long or streaming message.
        func location(_ position: Position, fraction: CGFloat) -> CGFloat {
            let text = body(position.row).text
            let row = CGFloat(position.row)
            let f = min(1, max(0, fraction))
            if position.range == text.startIndex..<text.endIndex { return row + f }
            let bytes = text.utf8
            let before = bytes.distance(from: bytes.startIndex, to: position.range.lowerBound)
            let length = bytes.distance(from: position.range.lowerBound, to: position.range.upperBound)
            return row + (CGFloat(before) + CGFloat(length) * f) / CGFloat(max(1, bytes.count))
        }
        let start = location(top, fraction: max(0, rect.minY-y) / measure(top))
        let end = location(bottom, fraction: 1 - offset / measure(bottom))
        scrollIndicator = MetalScrollIndicator(start: start, visible: end-start, total: CGFloat(items.count))
        visited = measured.count
        for (position,y) in visible {
            guard let (part,h) = measured[position] else { continue }
            fragment = part
            draw(items[position.row],y+shift,h)
        }
        fragment = nil
        bodies = bodies.filter { id,body in
            guard let i = index[id], (top.row...bottom.row).contains(i) else { return false }
            let start = i == top.row ? top.range.lowerBound : body.text.startIndex
            let end = i == bottom.row ? bottom.range.upperBound : body.text.endIndex
            body.trim(keeping:start..<end)
            return true
        }
    }
}

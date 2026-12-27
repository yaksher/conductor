import ConductorCore
import Foundation

/// A prefix sum over the bounded payload window. The journal's global sequence
/// numbers can be sparse, so positions come from row geometry, never from IDs.
struct TranscriptLayout {
    static let inset: CGFloat = 16
    static let spacing: CGFloat = 15
    private var messages = [ConversationTarget]()
    private var indices = [String: Int]()
    private var heights = [CGFloat]()
    private var origins = [CGFloat]()
    private(set) var footerOrigin = Self.inset
    private(set) var footerHeight: CGFloat = 0
    var height: CGFloat { footerOrigin + footerHeight + Self.inset }

    /// Reuse measurements for overlapping pages. After a width change the
    /// previous heights remain estimates until those cells return to view.
    mutating func replace(with rows: [TranscriptItem], width: CGFloat) {
        heights = rows.map { row in
            if let i = indices[row.id] { return heights[i] }
            return Self.estimate(row, width: width)
        }
        messages = rows.map(ConversationTarget.init)
        indices = Dictionary(uniqueKeysWithValues: messages.enumerated().map { ($1.id, $0) })
        computeOrigins()
    }

    private static func estimate(_ row: TranscriptItem, width: CGFloat) -> CGFloat {
        switch row.kind {
        case .command, .changes, .tool, .review, .notice: return 23
        default:
            let columns = max(12, Int(width / 8))
            let lines = min(24, 1 + row.text.utf8.count / columns)
            return CGFloat(19 * lines + (row.kind == .user ? 59 : 30) + (row.reply == nil ? 0 : 44)
                           + (row.files.isEmpty ? 0 : 104))
        }
    }

    mutating func measure(_ updated: [String: CGFloat], footer: CGFloat?) {
        var changed = false
        for (id, height) in updated {
            guard let i = indices[id], heights[i] != height else { continue }
            heights[i] = height
            changed = true
        }
        if let footer { footerHeight = footer }
        if changed { computeOrigins() }
    }

    private mutating func computeOrigins() {
        origins.removeAll(keepingCapacity: true)
        var y = Self.inset
        for height in heights {
            origins.append(y)
            y += height + Self.spacing
        }
        footerOrigin = y
    }

    func frame(at index: Int, width: CGFloat) -> CGRect {
        CGRect(x: 0, y: origins[index], width: width, height: heights[index])
    }

    /// First row whose bottom lies below y. Ordinary scrolling needs only
    /// this binary search, even for a long run of short tool calls.
    private func firstRow(at y: CGFloat) -> Int {
        var low = 0, high = messages.count
        while low < high {
            let mid = (low + high) / 2
            if origins[mid] + heights[mid] <= y { low = mid + 1 }
            else { high = mid }
        }
        return low
    }

    func range(from top: CGFloat, to bottom: CGFloat) -> Range<Int> {
        let first = firstRow(at: top)
        return first..<min(messages.count, firstRow(at: bottom) + 1)
    }

    func position(at y: CGFloat) -> TranscriptPosition? {
        guard !messages.isEmpty else { return nil }
        let i = min(firstRow(at: y), messages.count - 1)
        return TranscriptPosition(message: messages[i], offset: origins[i] - y)
    }

    func origin(for position: TranscriptPosition) -> CGFloat? {
        if let i = indices[position.message.id] {
            // A wider window can shrink a tall message past the old reading
            // point. Keep its last pixel in view until the offset fits again.
            return origins[i] - max(position.offset, 1 - heights[i])
        }
        // An audience change may remove the anchor itself. Prefer the next
        // surviving message, without leaving the reader at an unrelated offset.
        guard !messages.isEmpty else { return nil }
        let i = messages.firstIndex { $0.sequence > position.message.sequence } ?? (messages.count - 1)
        return origins[i]
    }

    func centered(on message: ConversationTarget, height: CGFloat) -> CGFloat? {
        guard !messages.isEmpty else { return nil }
        let i = indices[message.id] ?? messages.firstIndex { $0.sequence > message.sequence } ?? (messages.count - 1)
        return origins[i] - max(Self.inset, (height - heights[i]) / 2)
    }
}

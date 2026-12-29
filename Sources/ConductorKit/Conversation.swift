import ConductorCore
import Foundation
import Observation

struct ConversationTarget: Codable {
    let id: String
    let sequence: Int64
    let isForUser: Bool

    init(id: String, sequence: Int64, isForUser: Bool) {
        self.id = id
        self.sequence = sequence
        self.isForUser = isForUser
    }

    init(_ row: TranscriptItem) {
        self.init(id: row.id, sequence: row.sequence, isForUser: row.isForUser)
    }
}

/// Offset from the top of the clip to the top of the first visible message.
/// Only this small value changes on ordinary scroll events.
struct TranscriptPosition: Codable {
    let message: ConversationTarget
    let offset: CGFloat
}

@MainActor @Observable
final class Conversation {
    enum Direction { case initial, earlier, later }
    nonisolated static let pageSize = 60
    nonisolated static let windowLimit = pageSize * 3

    let forUserOnly: Bool
    private(set) var target: ConversationTarget?
    var historyTarget: String? { target?.id }
    private(set) var rows: [TranscriptItem] = []
    private(set) var isEmpty = true
    private(set) var hasEarlier = false
    private(set) var hasLater = false
    private(set) var isLoading = false
    private(set) var loaded = false
    private(set) var following: Bool
    private(set) var revision = 0
    @ObservationIgnored private(set) var structureRevision = 0
    @ObservationIgnored private(set) var position: TranscriptPosition?
    @ObservationIgnored private var index = [String: Int]()
    @ObservationIgnored private var lower: Int64 = .max
    @ObservationIgnored private var upper: Int64 = 0
    @ObservationIgnored private var pending: PendingPage?

    init(forUserOnly: Bool = false, target: ConversationTarget? = nil, position: TranscriptPosition? = nil) {
        self.forUserOnly = forUserOnly
        self.target = target
        self.position = position
        following = target == nil && position == nil
        hasLater = !following
    }

    @ObservationIgnored var onReadPosition: ((TranscriptPosition?) -> Void)?

    func track(_ position: TranscriptPosition?, following latest: Bool) {
        let next = latest ? nil : position
        let changed = latest != following || next?.message.id != self.position?.message.id
        self.position = next
        if changed { onReadPosition?(next) }
        guard latest != following else { return }
        following = latest
        if latest { target = nil }
    }

    /// The journal checks each stored reply against its current source. Cover
    /// the remaining interval between that read and its delivery to this view.
    private struct PendingPage {
        let direction: Direction
        let cursor: Int64
        var changes = [String: TranscriptItem]()
        var hidden = Set<String>()
        var stale = false

        mutating func record(_ row: TranscriptItem) {
            guard !stale else { return }
            if row.agentID == Agent.mainID && !row.isForUser && !row.streaming { hidden.insert(row.id) }
            switch direction {
            case .earlier where row.sequence >= cursor, .later where row.sequence <= cursor: break
            default: changes[row.id] = row
            }
            // A very slow read must not accumulate an unbounded event backlog.
            stale = changes.count + hidden.count > Conversation.windowLimit
        }
    }

    func load(_ id: String, client: ProjectClient, direction: Direction = .initial) async throws {
        guard !isLoading, direction == .initial || (direction == .earlier ? hasEarlier : hasLater) else { return }
        isLoading = true
        defer { isLoading = false; pending = nil }
        let size = Self.pageSize
        let focus = position?.message ?? target
        while true {
            try Task.checkCancellation()
            let cursor = direction == .initial ? (focus?.sequence ?? .max) : (direction == .earlier ? lower : upper)
            pending = PendingPage(direction: direction, cursor: cursor)
            let earlier: [TranscriptItem], later: [TranscriptItem]
            if direction == .initial, focus != nil {
                // Center a jump in a contiguous pair of pages. Never read the intervening history.
                async let previous = client.history(id, before: cursor == .max ? cursor : cursor + 1,
                                                    limit: size + 1, forUserOnly: forUserOnly)
                later = try await client.history(id, after: cursor, limit: size + 1, forUserOnly: forUserOnly)
                earlier = try await previous
            } else if direction == .later {
                earlier = []
                later = try await client.history(id, after: cursor, limit: size + 1, forUserOnly: forUserOnly)
            } else {
                earlier = try await client.history(id, before: cursor, limit: size + 1, forUserOnly: forUserOnly)
                later = []
            }
            try Task.checkCancellation()
            guard let read = pending, !read.stale else { continue }
            // Live eviction or reclassification may have moved the boundary.
            // A page at the old cursor would leave a hole in the window.
            if direction == .earlier && lower != cursor || direction == .later && upper != cursor { continue }
            // Read one extra row solely to detect continuation. Sequence numbers
            // are shared by every agent and need not be adjacent in this thread.
            let previous = earlier.suffix(size)
            let next = later.prefix(size)
            if direction != .later { hasEarlier = earlier.count > size }
            if direction != .earlier { hasLater = later.count > size }
            let first = previous.first?.sequence ?? next.first?.sequence ?? cursor
            let last = next.last?.sequence ?? previous.last?.sequence ?? cursor
            var page = Dictionary(uniqueKeysWithValues: (Array(previous) + next).map { ($0.id, $0) })
            // Live events can arrive even before the initial read starts. An
            // update to a distant row must never extend an edge past a gap.
            for row in rows {
                if direction == .initial && (hasEarlier && row.sequence < first || hasLater && row.sequence > last) {
                    continue
                }
                page[row.id] = row
            }
            for (key, row) in read.changes {
                if direction != .later, hasEarlier && row.sequence < first { continue }
                if direction != .earlier, hasLater && row.sequence > last { continue }
                page[key] = row
            }
            rows = page.values.compactMap { item in
                guard !forUserOnly || item.isForUser else { return nil }
                var value = item
                if let reply = value.reply, read.hidden.contains(reply.itemID) { value.redactReply() }
                return value
            }.sorted { $0.sequence < $1.sequence }
            if direction != .later { lower = first }
            if direction != .earlier { upper = last }
            trim(toward: direction)
            rebuildIndex()
            loaded = true
            revision &+= 1
            return
        }
    }

    /// Evict opposite the requested edge, unless the reader has reversed
    /// direction while the page was in flight. Protect the visible range.
    private func trim(toward direction: Direction) {
        let excess = rows.count - Self.windowLimit
        guard excess > 0 else { return }
        var dropFirst = direction == .earlier && !following ? 0 : excess
        if !following, let anchor = position?.message ?? target,
           let i = rows.firstIndex(where: { $0.id == anchor.id }) {
            let before = max(0, i - Self.pageSize / 2)
            let after = min(rows.count, i + Self.pageSize)
            dropFirst = min(before, max(dropFirst, after - Self.windowLimit))
        }
        if excess > dropFirst {
            rows.removeLast(excess - dropFirst)
            hasLater = true
        }
        if dropFirst > 0 {
            rows.removeFirst(dropFirst)
            hasEarlier = true
        }
    }

    private func rebuildIndex() {
        index = Dictionary(uniqueKeysWithValues: rows.enumerated().map { ($1.id, $0) })
        if let first = rows.first { lower = first.sequence }
        if let last = rows.last { upper = last.sequence }
        if let anchor = position?.message, index[anchor.id] == nil,
           let next = rows.first(where: { $0.sequence > anchor.sequence }) ?? rows.last {
            position = TranscriptPosition(message: .init(next), offset: 0)
        }
        let empty = rows.isEmpty && !hasEarlier && !hasLater
        if isEmpty != empty { isEmpty = empty }
        structureRevision &+= 1
    }

    func receive(_ items: [TranscriptItem], for id: String) {
        var changed = false
        var hidden = Set<String>()
        for item in items where item.agentID == id {
            pending?.record(item)
            if id == Agent.mainID && !item.isForUser && !item.streaming { hidden.insert(item.id) }
            if forUserOnly && !item.isForUser {
                guard let i = index[item.id] else { continue }
                rows.remove(at: i)
                rebuildIndex()
            } else if let i = index[item.id] {
                // Streaming replacements do not rebuild the window or its layout.
                rows[i] = item
            } else {
                if hasEarlier && item.sequence > 0 && item.sequence < lower { continue }
                if hasLater && (item.sequence == 0 || item.sequence > upper) { continue }
                if item.sequence > 0, let last = rows.last, item.sequence < last.sequence {
                    // A previously hidden stream may become visible on completion.
                    let offset = rows.firstIndex { $0.sequence > item.sequence } ?? rows.endIndex
                    rows.insert(item, at: offset)
                    trim(toward: .later)
                    rebuildIndex()
                } else {
                    index[item.id] = rows.count
                    rows.append(item)
                    if rows.count == 1 { lower = item.sequence }
                    upper = item.sequence
                    if isEmpty { isEmpty = false }
                    structureRevision &+= 1
                    if rows.count > Self.windowLimit {
                        // At the live tail, amortize eviction over a whole page.
                        if following {
                            rows.removeFirst(Self.pageSize)
                            hasEarlier = true
                        } else {
                            trim(toward: .later)
                        }
                        rebuildIndex()
                    }
                }
            }
            changed = true
        }
        if !hidden.isEmpty {
            for i in rows.indices {
                if let reply = rows[i].reply, hidden.contains(reply.itemID) {
                    rows[i].redactReply()
                    changed = true
                }
            }
        }
        if changed { revision &+= 1 }
    }
}

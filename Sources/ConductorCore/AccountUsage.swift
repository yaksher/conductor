import CryptoKit
import Foundation

public struct UsageSample: Codable, Hashable, Sendable {
    public let date: Date
    public let used: Int
    public let resets: Date?
}

public struct DailyTokens: Codable, Hashable, Identifiable, Sendable {
    /// Calendar day supplied by Codex, represented at UTC midnight.
    public let id: Date
    public let count: Int
}

extension AccountSummary {
    public struct UsageWindow: Codable, Hashable, Identifiable, Sendable {
        public struct ID: Codable, Hashable, Sendable {
            public let bucket: String
            public let slot: String
        }
        public let id: ID
        public var name: String?
        public var used: Int
        public var duration: Int?
        public var resets: Date?
        public var samples: [UsageSample] = []
        public var remaining: Int { max(0, 100 - used) }
        public func expired(at date: Date) -> Bool { resets.map { $0 <= date } ?? false }
    }

    public enum TokenHistory: Codable, Equatable, Sendable {
        case idle, loading, unavailable, loaded([DailyTokens])
    }

    /// The compact gauge represents the most constrained current Codex window.
    public func limitingWindow(at date: Date) -> UsageWindow? {
        let codex = windows.filter { $0.id.bucket == "codex" }
        return (codex.isEmpty ? windows : codex).filter { !$0.expired(at: date) }
            .min { $0.remaining < $1.remaining }
    }
}

struct LimitReport: Sendable {
    var accountID: String?
    var windows: [AccountSummary.UsageWindow]
}

extension CodexEventDecoder {
    static func windows(_ rate: JSONValue, bucket: String? = nil) -> [AccountSummary.UsageWindow] {
        let key = bucket ?? rate["limitId"].string ?? "codex"
        return ["primary", "secondary"].compactMap { slot in
            let value = rate[slot]
            guard let used = value["usedPercent"].int, used >= 0 else { return nil }
            let duration = value["windowDurationMins"].int.flatMap { $0 > 0 ? $0 : nil }
            let reset = value["resetsAt"].int.flatMap { (1...253402300799).contains($0) ? Date(timeIntervalSince1970: Double($0)) : nil }
            return .init(id: .init(bucket: key, slot: slot), name: rate["limitName"].string,
                         used: used, duration: duration, resets: reset)
        }
    }

    static func limits(_ response: JSONValue) -> LimitReport {
        let buckets = response["rateLimitsByLimitId"].object ?? [:]
        let keys = buckets.keys.sorted { ($0 == "codex" ? 0 : 1, $0) < ($1 == "codex" ? 0 : 1, $1) }
        var result = keys.flatMap { windows(buckets[$0] ?? .null, bucket: $0) }
        // Older servers supply only the compatibility snapshot. Newer ones may mirror it.
        let legacy = windows(response["rateLimits"])
        result.insert(contentsOf: legacy.filter { window in !result.contains { $0.id == window.id } }, at: 0)
        return LimitReport(accountID: response["accountId"].string, windows: result)
    }

    static func dailyTokens(_ response: JSONValue) -> [DailyTokens]? {
        guard let rows = response["dailyUsageBuckets"].array else { return nil }
        var days: [Date: Int] = [:]
        let format = Date.ISO8601FormatStyle().year().month().day()
        for row in rows {
            guard let start = row["startDate"].string, let count = row["tokens"].int, count >= 0 else { continue }
            // Keep the reported calendar date even if a server sends a full ISO timestamp.
            let day = String(start.prefix(10))
            guard start == day || (try? Date(start, strategy: .iso8601)) != nil,
                  let date = try? format.parse(day), date.formatted(format) == day else { continue }
            days[date] = count
        }
        guard rows.isEmpty || !days.isEmpty else { return nil }
        return days.sorted { $0.key < $1.key }.suffix(30).map { DailyTokens(id: $0.key, count: $0.value) }
    }
}

/// Serialized across project engines. The file contains only opaque series keys and numeric observations.
actor UsageHistory {
    static let shared = UsageHistory(directory: URL.applicationSupportDirectory.appending(path: "Conductor/Usage"))
    private let directory: URL
    private var cache: [String: [UsageSample]]?
    private var file: URL { directory.appending(path: "samples.json") }

    init(directory: URL) { self.directory = directory }

    private static func key(_ fields: [String]) -> String {
        let identity = fields.map { "\($0.utf8.count):\($0)" }.joined()
        return SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func appending(_ sample: UsageSample, to history: [UsageSample]) -> [UsageSample] {
        var history = history
        if let last = history.last {
            guard last.date < sample.date else { return history }
            let interval = sample.date.timeIntervalSince(last.date)
            if last.resets == sample.resets {
                if last.used == sample.used && interval < 300 { return history }
                // Fixed minute boundaries keep a stream of frequent changes from
                // replacing the same point indefinitely.
                if floor(last.date.timeIntervalSince1970 / 60) == floor(sample.date.timeIntervalSince1970 / 60) {
                    history.removeLast()
                }
            }
        }
        history.append(sample)
        return Array(history.suffix(512).filter { sample.date.timeIntervalSince($0.date) <= 30 * 86400 })
    }

    func record(_ windows: [AccountSummary.UsageWindow], userID: String?, accountID: String?,
                at date: Date) -> [AccountSummary.UsageWindow] {
        let persistent = userID?.isEmpty == false && accountID?.isEmpty == false
        if persistent && cache == nil {
            cache = (try? JSONDecoder().decode([String: [UsageSample]].self, from: Data(contentsOf: file))) ?? [:]
        }
        var changed = false
        let result = windows.map { value in
            var window = value
            let key = Self.key([userID ?? "", accountID ?? "", window.id.bucket, window.id.slot, String(window.duration ?? 0)])
            let history = persistent ? cache?[key] ?? [] : window.samples
            let sample = UsageSample(date: date, used: window.used, resets: window.resets)
            window.samples = window.expired(at: date) ? history : Self.appending(sample, to: history)
            if persistent && window.samples != history {
                cache?[key] = window.samples
                changed = true
            }
            return window
        }
        if changed { save(at: date) }
        return result
    }

    private func save(at date: Date) {
        guard let cache else { return }
        // Limit total storage even after switching accounts, workspaces or model buckets.
        let recent = cache.sorted { ($0.value.last?.date ?? .distantPast) > ($1.value.last?.date ?? .distantPast) }
        var trimmed: [String: [UsageSample]] = [:]
        for (key, history) in recent.prefix(32) {
            let points = history.filter { date.timeIntervalSince($0.date) <= 30 * 86400 }
            if !points.isEmpty { trimmed[key] = points }
        }
        self.cache = trimmed
        do {
            let manager = FileManager.default
            try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(trimmed).write(to: file, options: .atomic)
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch {
            // Keep measurements in memory if this Mac can't save history.
        }
    }
}

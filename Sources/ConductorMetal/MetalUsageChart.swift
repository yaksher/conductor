import AppKit
import ConductorCore

extension AccountSummary.UsageWindow {
    var usagePeriod: String {
        guard let duration else { return id.slot.capitalized }
        if duration.isMultiple(of: 1440) { return "\(duration / 1440)d" }
        if duration.isMultiple(of: 60) { return "\(duration / 60)h" }
        return "\(duration)m"
    }

    var usageTitle: String {
        let bucket = name ?? (id.bucket == "codex" ? "Codex" : id.bucket)
        return "\(bucket) · \(usagePeriod)"
    }

    var usageTint: MetalColor { remaining == 0 ? MetalColor.trouble : remaining <= 10 ? MetalColor.warn : accent }

    func usageReset(_ now: Date) -> String {
        guard let resets else { return "Reset time unavailable" }
        if expired(at: now) { return "Reset time passed · awaiting update" }
        return "Resets \(resets.formatted(date: .abbreviated, time: .shortened))"
    }
}

struct MetalUsageChart {
    struct Point {
        let date: Date
        let value: Int
        var segment = 0
    }

    let points: [Point]
    let title: String?
    var daily: Bool { title == nil }
    var span: TimeInterval {
        guard let first = points.first, let last = points.last else { return 0 }
        return last.date.timeIntervalSince(first.date)
    }
    var domain: TimeInterval { max(1, span + (daily ? 86400 : 0)) }
    var maximum: Double { max(daily ? 1 : 100, Double(points.map(\.value).max() ?? 0)) }

    init(days: [DailyTokens]) {
        points = days.map { Point(date: $0.id, value: $0.count) }
        title = nil
    }

    init(window: AccountSummary.UsageWindow) {
        title = window.usageTitle
        var previous: UsageSample?
        var segment = 0
        points = window.samples.map { sample in
            if let previous, previous.resets.map({ $0 <= sample.date }) == true ||
                sample.date.timeIntervalSince(previous.date) > 21600 ||
                (sample.used < previous.used && previous.resets != sample.resets) {
                segment += 1
            }
            previous = sample
            return Point(date: sample.date, value: sample.used, segment: segment)
        }
    }

    func fraction(_ point: Point) -> Double {
        let offset = point.date.timeIntervalSince(points.first?.date ?? point.date)
        return (offset + (daily ? 43200 : 0)) / domain
    }

    func focus(_ cursor: Double?) -> Int? {
        guard let cursor else { return points.indices.last }
        return points.indices.min { abs(fraction(points[$0]) - cursor) < abs(fraction(points[$1]) - cursor) }
    }

    func label(_ date: Date, axis: Bool = false) -> String {
        var format = Date.FormatStyle(timeZone: daily ? .gmt : .current)
        if daily || !axis || span >= 86400 { format = format.month(.abbreviated).day() }
        if !daily && (!axis || span < 86400) { format = format.hour().minute() }
        return date.formatted(format)
    }

    func value(_ point: Point) -> String {
        daily ? "\(point.value.formatted()) tokens" : "\(point.value)% used"
    }

    var caption: String {
        title.map { "\($0) · Observations on this Mac" } ?? "Account tokens · Up to 30 reported days"
    }

    @MainActor
    func draw(_ canvas: Canvas, in frame: Rect, cursor: Double?) -> Rect {
        guard let index = focus(cursor) else { return .zero }
        let current = points[index]
        canvas.label(value(current), frame.minX, frame.minY, frame.width - 103, 14, ink, bold: true)
        canvas.usageText(label(current.date), in: Rect(x: frame.maxX-116, y: frame.minY, width: 116, height: 18), right: true)
        canvas.label(caption, frame.minX, frame.maxY-14, frame.width, 11, muted)
        if !daily && points.count == 1 {
            canvas.usageText("First reading saved. The chart starts with the\nnext observation.", in: frame, size: 12)
            return .zero
        }
        let plot = Rect(x: frame.minX+40, y: frame.minY+32, width: frame.width-44, height: 94)
        let upper = maximum
        let divisions = upper < 4 ? Int(upper) : 4
        for i in 0...divisions {
            let ratio = Double(i) / Double(divisions)
            let y = plot.maxY - ratio * plot.height
            let tick = (upper * ratio).rounded().formatted(.number.notation(.compactName)) + (daily ? "" : "%")
            canvas.usageText(tick, in: Rect(x: frame.minX, y: y-7, width: 36, height: 14), size: 10, right: true)
            for x in stride(from: plot.minX, to: plot.maxX, by: 6) {
                canvas.box(Rect(x: x, y: y, width: 3, height: 1), line)
            }
        }
        let dim = MetalColor.dim
        func position(_ p: Point) -> CGPoint {
            CGPoint(x: plot.minX + fraction(p) * plot.width, y: plot.maxY - Double(p.value) / upper * plot.height)
        }
        if !daily {
            for (a, b) in zip(points, points.dropFirst()) where a.segment == b.segment {
                let start = position(a), end = position(b)
                canvas.box(Rect(x: start.x-1, y: start.y-1, width: end.x-start.x+2, height: 2), accent, 1)
                canvas.box(Rect(x: end.x-1, y: min(start.y,end.y)-1, width: 2, height: abs(end.y-start.y)+2), accent, 1)
            }
            for y in stride(from: plot.minY, to: plot.maxY, by: 6) {
                canvas.box(Rect(x: position(current).x, y: y, width: 1, height: 3), dim)
            }
        }
        for (i, point) in points.enumerated() {
            let p = position(point)
            if daily {
                let width = 0.8 * plot.width * 86400 / domain
                let bar = Rect(x: p.x-width/2, y: p.y, width: width, height: plot.maxY-p.y)
                canvas.box(bar, i == index ? accent : dim, min(3, bar.height/2, width/2))
            } else {
                let radius: CGFloat = i == index ? 3.8 : 1.8
                canvas.box(Rect(x: p.x-radius, y: p.y-radius, width: 2*radius, height: 2*radius), accent, radius)
            }
        }
        var previousLabel = ""
        var right = -CGFloat.infinity
        for ratio in [0.0, 0.5, 1.0] {
            let date = points[0].date.addingTimeInterval((daily ? floor(span / 86400 * ratio) * 86400 : span * ratio))
            let text = label(date, axis: true)
            let x = plot.minX + fraction(Point(date: date, value: 0)) * plot.width
            let left = min(frame.maxX-68, max(frame.minX, x-34))
            guard previousLabel != text, left >= right else { continue }
            canvas.usageText(text, in: Rect(x: left, y: plot.maxY+6, width: 68, height: 15), size: 10)
            previousLabel = text
            right = left+68
        }
        return plot
    }
}

extension Canvas {
    func usageText(_ text: String, in rect: Rect, size: CGFloat = 11, color: MetalColor = muted, right: Bool = false) {
        let lines = text.components(separatedBy: "\n")
        for (i, part) in lines.enumerated() {
            let extent = label(part, 0, 0, rect.width, size, measure: true)
            let x = right ? rect.maxX - extent.width : rect.midX - extent.width/2
            let y = rect.midY + (CGFloat(i) - CGFloat(lines.count)/2) * extent.height
            label(part, x, y, rect.width, size, color)
        }
    }
}

import Charts
import ConductorCore
import SwiftUI

struct UsageChart: View {
    struct Point: Identifiable {
        let id: Date
        let value: Int
        var segment = 0
    }

    let points: [Point]
    private let windowTitle: String?
    @State private var cursor: Date?

    init(days: [DailyTokens]) {
        points = days.map { Point(id: $0.id, value: $0.count) }
        windowTitle = nil
    }

    init(window: AccountSummary.UsageWindow) {
        windowTitle = window.title
        var previous: UsageSample?
        var segment = 0
        points = window.samples.map { sample in
            if let previous, previous.resets.map({ $0 <= sample.date }) == true ||
                sample.date.timeIntervalSince(previous.date) > 6 * 3600 ||
                (sample.used < previous.used && previous.resets != sample.resets) {
                segment += 1
            }
            previous = sample
            return Point(id: sample.date, value: sample.used, segment: segment)
        }
    }

    private var daily: Bool { windowTitle == nil }
    private var timeZone: TimeZone { daily ? .gmt : .current }
    private var span: TimeInterval { (points.last?.id ?? .now).timeIntervalSince(points.first?.id ?? .now) }
    private var maximum: Double { max(daily ? 1 : 100, Double(points.map(\.value).max() ?? 0)) }
    private var selected: Point? {
        guard let cursor else { return points.last }
        return points.min { abs($0.id.timeIntervalSince(cursor)) < abs($1.id.timeIntervalSince(cursor)) }
    }

    private func label(_ date: Date, axis: Bool = false) -> String {
        var format = Date.FormatStyle(timeZone: timeZone)
        if daily || !axis || span >= 86400 { format = format.month(.abbreviated).day() }
        if !daily && (!axis || span < 86400) { format = format.hour().minute() }
        return date.formatted(format)
    }

    private func value(_ point: Point) -> String {
        daily ? "\(point.value.formatted()) tokens" : "\(point.value)% used"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let point = selected {
                HStack {
                    Text(value(point)).font(.system(size: 14, weight: .semibold)).monospacedDigit()
                    Spacer()
                    Text(label(point.id)).font(.caption).foregroundStyle(Color.mutedInk)
                }
            }
            if !daily && points.count == 1 {
                Text("First reading saved. The chart starts with the next observation.")
                    .multilineTextAlignment(.center).font(.callout).foregroundStyle(Color.mutedInk)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                chart
            }
            Text(windowTitle.map { "\($0) · Observations on this Mac" } ?? "Account tokens · Up to 30 reported days")
                .lineLimit(1).font(.caption).foregroundStyle(Color.mutedInk)
        }.frame(height: 172)
    }

    private var chart: some View {
        let focus = selected?.id
        return Chart {
            ForEach(points) { point in
                if daily {
                    BarMark(x: .value("Day", point.id, unit: .day), y: .value("Tokens", point.value))
                        .cornerRadius(3)
                        .foregroundStyle(Color.brand.opacity(focus == point.id ? 1 : 0.50))
                        .accessibilityLabel(label(point.id)).accessibilityValue(value(point))
                } else {
                    LineMark(x: .value("Time", point.id), y: .value("Used", point.value),
                             series: .value("Period", point.segment))
                        .foregroundStyle(Color.brand)
                        .interpolationMethod(.stepEnd)
                        .lineStyle(StrokeStyle(lineWidth: 2, lineJoin: .round))
                        .accessibilityHidden(true)
                    PointMark(x: .value("Time", point.id), y: .value("Used", point.value))
                        .foregroundStyle(Color.brand)
                        .symbolSize(focus == point.id ? 45 : 10)
                        .accessibilityLabel(label(point.id)).accessibilityValue(value(point))
                }
            }
            if !daily, let focus {
                RuleMark(x: .value("Reading", focus))
                    .foregroundStyle(Color.brand.opacity(0.5)).lineStyle(StrokeStyle(dash: [3, 3]))
                    .accessibilityHidden(true)
            }
        }
        .chartYScale(domain: 0...maximum)
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { tick in
                AxisGridLine(stroke: StrokeStyle(dash: [3, 3]))
                if let number = tick.as(Double.self) {
                    AxisValueLabel {
                        Text(number.formatted(.number.notation(.compactName)) + (daily ? "" : "%"))
                    }
                }
            }
        }
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 3)) { tick in
                if let date = tick.as(Date.self) {
                    AxisValueLabel(centered: false) { Text(label(date, axis: true)) }
                }
            }
        }
        .environment(\.timeZone, timeZone)
        .chartXSelection(value: $cursor)
        .chartOverlay { proxy in
            GeometryReader { geometry in
                Color.clear.contentShape(Rectangle())
                    .onContinuousHover { phase in
                        guard case .active(let location) = phase, let frame = proxy.plotFrame else {
                            cursor = nil
                            return
                        }
                        let x = location.x - geometry[frame].minX
                        let date: Date? = proxy.value(atX: x)
                        // Bars span whole days. Compare against each day's center.
                        cursor = date?.addingTimeInterval(daily ? -43200 : 0)
                    }
            }
        }
        .focusable()
        .onMoveCommand { direction in
            guard let index = points.firstIndex(where: { $0.id == focus }) else { return }
            if direction == .left { cursor = points[max(0, index - 1)].id }
            if direction == .right { cursor = points[min(points.count - 1, index + 1)].id }
        }
        .accessibilityLabel(windowTitle.map { "\($0) limit used over time" } ?? "Daily account tokens")
        .help("Hover or use the left and right arrow keys to inspect readings")
    }
}

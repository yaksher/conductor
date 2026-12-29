import AppKit
import ConductorCore

struct MetalUsagePanel {
    enum Control: Equatable {
        case refresh, settings, row(AccountSummary.UsageWindow.ID), mode(Bool)
    }

    var account: AccountSummary
    var now: Date
    var selectedID: AccountSummary.UsageWindow.ID?
    var showTokens: Bool?
    var offset: CGFloat = 0
    var hover = CGPoint(x: -1, y: -1)
    var cursor: Double?
    var plot = Rect.zero
    var hits = [(Rect, Control)]()

    var selected: AccountSummary.UsageWindow? {
        account.windows.first { $0.id == selectedID } ?? account.limitingWindow(at: now) ?? account.windows.first
    }
    var daily: Bool {
        if account.windows.isEmpty { return true }
        if let showTokens { return showTokens }
        if case let .loaded(days) = account.tokens { return !days.isEmpty }
        return false
    }

    var chart: MetalUsageChart? {
        if daily {
            if case let .loaded(days) = account.tokens, !days.isEmpty { return MetalUsageChart(days: days) }
        } else if let selected, !selected.samples.isEmpty { return MetalUsageChart(window: selected) }
        return nil
    }

    var placeholder: String {
        if !daily { return "Waiting for a current limit reading." }
        switch account.tokens {
        case .idle, .loading: return "Loading daily token counts…"
        case .unavailable: return "Daily token counts are unavailable for this\naccount."
        case .loaded: return "No daily token usage reported yet."
        }
    }

    var rows: Rect {
        let count = account.windows.count
        return Rect(x: 18, y: 57, width: 324, height: count == 0 ? 34 : min(150, CGFloat(count)*66-3))
    }
    var limit: CGFloat { max(0, CGFloat(account.windows.count)*66-3-rows.height) }
    var height: CGFloat { rows.maxY+14+1+14+24+14+172+14+1+14+18+18 }
    var loading: Bool { account.loadingLimits || account.tokens == .loading }

    mutating func move(_ direction: Int) {
        guard let chart, let index = chart.focus(cursor) else { return }
        cursor = chart.fraction(chart.points[max(0, min(chart.points.count-1, index+direction))])
    }

    mutating func inspect(_ p: CGPoint) {
        hover = p
        cursor = plot.contains(p) ? (p.x-plot.minX)/plot.width : nil
    }

    mutating func select(_ control: Control) {
        switch control {
        case .row(let id): selectedID = id; showTokens = false
        case .mode(let daily): showTokens = daily
        default: return
        }
        cursor = nil
    }

    @MainActor
    mutating func draw(_ canvas: Canvas) {
        hits.removeAll(keepingCapacity: true)
        let panel = Rect(x: 0, y: 0, width: 360, height: height)
        canvas.box(panel, MetalColor.border, 12)
        canvas.box(panel.insetBy(dx: 1, dy: 1), MetalColor.raised, 11)
        canvas.label("Codex usage", 18, 20, 260, 16, ink, bold: true)
        let reload = Rect(x: 317, y: 18, width: 25, height: 25)
        if loading {
            canvas.usageRing(center: CGPoint(x: reload.midX, y: reload.midY), percent: 70, tint: muted,
                             angle: now.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1)*2 * .pi)
        } else {
            hits.append((reload, .refresh))
            if reload.contains(hover) { canvas.box(reload, line, 6) }
            canvas.label("arrow.clockwise", 322, 23, 15, 15, ink, icon: true)
        }
        if account.windows.isEmpty {
            let message = account.loadingLimits ? "Checking limits…" : account.limitsFailed ?
                "Couldn’t refresh limits. Try again." : "Codex hasn’t reported any limits for this account."
            canvas.label(message, 18, rows.minY, rows.width, 12, muted, wrap: true)
        }
        drawRows(canvas)
        canvas.box(Rect(x: 18, y: rows.maxY+14, width: 324, height: 1), line)
        let picker = Rect(x: 18, y: rows.maxY+29, width: 324, height: 24)
        canvas.box(picker, line, 6)
        for tokens in [false, true] {
            let item = Rect(x: tokens ? 180 : 18, y: picker.minY, width: 162, height: 24)
            let enabled = tokens || !account.windows.isEmpty
            if enabled { hits.append((item, .mode(tokens))) }
            if daily == tokens || (enabled && item.contains(hover)) {
                canvas.box(item.insetBy(dx: 2, dy: 2), daily == tokens ? .segment : backplate, 5)
            }
            canvas.usageText(tokens ? "Daily tokens" : "Limit used", in: item, size: 12, color: daily == tokens ? ink : enabled ? muted : faint)
        }
        let chartArea = Rect(x: 18, y: picker.maxY+14, width: 324, height: 172)
        if let chart {
            plot = chart.draw(canvas, in: chartArea, cursor: cursor)
        } else {
            plot = .zero
            canvas.usageText(placeholder, in: chartArea, size: 13)
        }
        canvas.box(Rect(x: 18, y: chartArea.maxY+14, width: 324, height: 1), line)
        let link = Rect(x: 18, y: chartArea.maxY+27, width: 128, height: 22)
        hits.append((link, .settings))
        canvas.label("Account settings…", 18, link.minY+2, 128, 12, link.contains(hover) ? ink : accent)
        if let date = account.limitsUpdated {
            let time = date.formatted(date: .omitted, time: .shortened)
            canvas.usageText("Limits at \(time)", in: Rect(x: 152, y: link.minY, width: 190, height: 22), size: 12, right: true)
        }
    }

    @MainActor
    private mutating func drawRows(_ canvas: Canvas) {
        let clip = canvas.clip
        canvas.clip = rows.intersection(clip)
        defer { canvas.clip = clip }
        offset = max(0, min(offset, limit))
        let active = daily ? nil : selected?.id
        for (index, window) in account.windows.enumerated() {
            let row = Rect(x: rows.minX, y: rows.minY+CGFloat(index)*66-offset, width: rows.width, height: 63)
            guard row.intersects(rows) else { continue }
            hits.append((row.intersection(rows), .row(window.id)))
            if row.contains(hover) || active == window.id { canvas.box(row, active == window.id ? MetalColor.selection : backplate, 7) }
            let expired = window.expired(at: now)
            canvas.label(window.usageTitle, 26, row.minY+8, 227, 13, ink)
            canvas.usageText(expired ? "—" : "\(window.remaining)% left",
                             in: Rect(x: 254, y: row.minY+7, width: 80, height: 19),
                             size: 13, color: expired ? muted : window.usageTint, right: true)
            var bar = Rect(x: 26, y: row.minY+30, width: 308, height: 5)
            canvas.box(bar, MetalColor.border, 2.5)
            if !expired {
                bar.size.width *= CGFloat(window.remaining)/100
                canvas.box(bar, window.usageTint, min(2.5, bar.width/2))
            }
            canvas.label(window.usageReset(now), 26, row.minY+40, 308, 11, muted)
        }
        if limit > 0 {
            let length = max(16, rows.height*rows.height/(limit+rows.height))
            canvas.box(Rect(x: rows.maxX-3, y: rows.minY+(rows.height-length)*offset/limit, width: 3, height: length), faint, 1.5)
        }
    }
}

extension Canvas {
    func usageRing(center: CGPoint, percent: Int, tint: MetalColor, angle: CGFloat = 0) {
        for index in 0..<64 {
            let theta = CGFloat(index) * .pi / 32 + angle
            let dot = Rect(x: center.x+7.5*sin(theta)-1.25, y: center.y-7.5*cos(theta)-1.25, width: 2.5, height: 2.5)
            box(dot, index*100 < percent*64 ? tint : MetalColor.border, 1.25)
        }
    }
}

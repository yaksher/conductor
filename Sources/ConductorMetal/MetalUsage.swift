import AppKit
import MetalKit
import ConductorCore

@MainActor final class MetalUsageState {
    var anchor = Rect.zero
    var popup: MetalUsagePopup?
    var ticker: Task<Void, Never>?
    deinit { ticker?.cancel() }
}

extension Desktop {
    func installUsageRefresh() {
        view.usageState.ticker?.cancel()
        view.usageState.ticker = Task { [weak self] in
            while !Task.isCancelled {
                if let self, NSApp.isActive, self.view.live, let engine = self.engine {
                    self.view.refresh()
                    await engine.refreshUsage(force: false)
                }
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
            }
        }
    }

    func usage() {
        if view.usageState.popup != nil { view.dismissUsage(); return }
        guard let engine, let account = view.snapshot.account else { showProjectSettings(.account); return }
        if view.sideWidth == 0 { view.action?(.sidebar) }
        let popup = MetalUsagePopup(surface: view, account: account)
        popup.settings = { [weak self] in self?.showProjectSettings(.account) }
        popup.reload = { [weak self] force in
            self?.run {
                if force { await engine.refreshUsage(force: true) }
                await engine.refreshDailyUsage()
            }
        }
        view.usageState.popup = popup
        view.refresh()
    }
}

extension Surface {
    var usageDetail: String {
        let now = Date()
        guard let window = snapshot.account?.limitingWindow(at: now) else {
            return snapshot.account?.loadingLimits == true ? "Checking Codex usage" : "Codex limits unavailable"
        }
        return "\(window.usageTitle) · \(window.remaining)% left\n\(window.usageReset(now))"
    }

    func drawUsageGauge(_ r: Rect) {
        usageState.anchor = r
        hits.append((r, .usage))
        if r.contains(hover) || usageState.popup != nil { canvas.box(r, line, 7) }
        if let window = snapshot.account?.limitingWindow(at: Date()) {
            canvas.usageRing(center: CGPoint(x: r.minX+16, y: r.midY), percent: window.remaining, tint: window.usageTint)
            let width = canvas.label("\(window.remaining)% left", r.minX+31, r.midY-8, 78, 12, ink).width
            canvas.label(window.usagePeriod, r.minX+38+width, r.midY-8, r.width-58-width, 12, muted)
        } else {
            badge("gauge.with.dots.needle.50percent", r.minX+8, r.midY-8)
            let text = snapshot.account?.loadingLimits == true ? "Checking…" : "No limit data"
            canvas.label(text, r.minX+31, r.midY-8, r.width-52, 12, ink)
        }
        badge("chevron.up", r.maxX-17, r.midY-4, 9)
    }

    func dismissUsage() {
        guard let popup = usageState.popup else { return }
        usageState.popup = nil
        popup.removeFromSuperview()
        refresh()
    }

    func layoutUsagePopup() {
        guard let popup = usageState.popup else { return }
        guard live, sideWidth > 0, !projectName.isEmpty, !loading else { dismissUsage(); return }
        popup.update(snapshot.account)
        let anchor = usageState.anchor
        let height = popup.panel.height
        popup.frame = Rect(x: min(anchor.minX, bounds.width-364), y: max(4, anchor.minY-height-7), width: 360, height: height)
        if popup.superview == nil {
            addSubview(popup, positioned: .above, relativeTo: nil)
            window?.makeFirstResponder(popup)
        }
        popup.needsDisplay = true
    }
}

/// A child drawable keeps the panel above native editors while sharing the
/// main renderer and its glyph cache. Clicks outside continue to their target.
@MainActor final class MetalUsagePopup: MTKView, MTKViewDelegate {
    private weak var surface: Surface?
    private var monitor: Any?
    private var previousLoading: Bool?
    private var checking = false
    var panel: MetalUsagePanel
    var reload: ((Bool) -> Void)?
    var settings: (() -> Void)?
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    init(surface: Surface, account: AccountSummary) {
        self.surface = surface
        panel = MetalUsagePanel(account: account, now: Date())
        super.init(frame: .zero, device: surface.device)
        colorPixelFormat = .bgra8Unorm
        delegate = self
        isPaused = true
        enableSetNeedsDisplay = true
        preferredFramesPerSecond = 24
        layer?.cornerRadius = 12
        layer?.masksToBounds = true
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect],
                                       owner: self, userInfo: nil))
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Codex usage")
    }
    required init(coder: NSCoder) { fatalError() }

    func update(_ account: AccountSummary?) {
        checking = account == nil
        if let account {
            panel.account = account
            if previousLoading != account.loadingLimits && !account.loadingLimits { reload?(false) }
        }
        previousLoading = account?.loadingLimits
        isPaused = checking || !panel.loading
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        guard let window else { isPaused = true; return }
        NotificationCenter.default.addObserver(self, selector: #selector(closePopup), name: NSWindow.didResignKeyNotification, object: window)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            guard let self, let surface = self.surface else { return event }
            let p = surface.convert(event.locationInWindow, from: nil)
            if event.window !== self.window || (!self.frame.contains(p) && !surface.usageState.anchor.contains(p)) {
                surface.dismissUsage()
            }
            return event
        }
    }

    @objc private func closePopup() { surface?.dismissUsage() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { needsDisplay = true }
    func draw(in view: MTKView) {
        guard let canvas = surface?.canvas, let drawable = currentDrawable, bounds.width > 0 else { return }
        panel.now = Date()
        canvas.render(drawable.texture, scale: CGFloat(drawable.texture.width)/bounds.width, drawable: drawable, appearance: effectiveAppearance) {
            if checking { canvas.usageText("Checking account…", in: bounds, size: 13) }
            else { panel.draw(canvas) }
        }
        if let chart = panel.chart, let i = chart.focus(panel.cursor), !checking {
            let point = chart.points[i]
            setAccessibilityValue("\(chart.value(point)), \(chart.label(point.date)), \(chart.caption)")
        } else { setAccessibilityValue(checking ? "Checking account…" : panel.placeholder) }
    }

    override func mouseMoved(with event: NSEvent) {
        panel.inspect(convert(event.locationInWindow, from: nil))
        needsDisplay = true
        toolTip = nil
        guard !checking else { return }
        if panel.plot.contains(panel.hover) { toolTip = "Hover or use the left and right arrow keys to inspect readings" }
        switch panel.hits.first(where: { $0.0.contains(panel.hover) })?.1 {
        case .refresh: toolTip = "Refresh usage"
        case .row(let id):
            if let row = panel.account.windows.first(where: { $0.id == id }) { toolTip = "Show \(row.usageTitle) history" }
        default: break
        }
    }

    override func mouseExited(with event: NSEvent) {
        panel.inspect(CGPoint(x: -1, y: -1))
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard !checking else { return }
        let point = convert(event.locationInWindow, from: nil)
        panel.inspect(point)
        if let control = panel.hits.first(where: { $0.0.contains(point) })?.1 {
            switch control {
            case .refresh: if !panel.loading { reload?(true) }
            case .settings: closePopup(); settings?()
            default: panel.select(control)
            }
        }
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) { mouseMoved(with: event) }

    override func scrollWheel(with event: NSEvent) {
        guard panel.rows.contains(convert(event.locationInWindow, from: nil)) else { return }
        panel.offset -= event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 16)
        needsDisplay = true
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53: closePopup()
        case 123, 124: panel.move(event.keyCode == 123 ? -1 : 1); needsDisplay = true
        default: super.keyDown(with: event)
        }
    }
}

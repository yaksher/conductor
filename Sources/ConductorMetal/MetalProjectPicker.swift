import AppKit

/// Transparent event shield. The surface paints the expansion in its final Metal pass.
final class MetalProjectPicker: NSView {
    typealias Model = MetalProjectPickerModel
    private final class AccessibleRow: NSAccessibilityElement {
        var press: (() -> Bool)?
        override func accessibilityPerformPress() -> Bool { press?() ?? false }
    }
    private var accessibleRows = [AccessibleRow]()
    private let model: Model
    private let performCommand: (Model.Command) -> Void
    private weak var previous: NSResponder?
    private var covered = [NSView: CGFloat]()
    private var surface: Surface? { superview as? Surface }
    private var parentIndex: Int?
    private(set) var page = Model.Page.main
    private(set) var selected: Int?
    private(set) var panel = Rect.zero
    private(set) var offset: CGFloat = 0
    private var rows: [Model.Row]
    private var frames = [Rect]()
    private var contentHeight: CGFloat = 0
    private var viewport: Rect { panel.insetBy(dx: 5, dy: 5) }
    private var limit: CGFloat { max(0, contentHeight - viewport.height) }

    static func anchor(_ width: CGFloat) -> Rect { Rect(x: 10, y: 47, width: width-20, height: 37) }

    init(model: Model, perform: @escaping (Model.Command) -> Void) {
        self.model = model
        performCommand = perform
        rows = model.rows(.main)
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.menu)
        setAccessibilityLabel("Switch project")
        autoresizingMask = [.width, .height]
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect],
                                        owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    func present(on view: Surface) {
        frame = view.bounds
        previous = view.window?.firstResponder
        view.projectPicker = self
        view.hover = CGPoint(x: -1, y: -1)
        view.addSubview(self)
        rebuildAccessibility()
        view.window?.makeFirstResponder(self)
        view.refresh()
    }

    // Native text fields otherwise composite above a Metal drawable on narrow windows.
    func coverEditors() {
        guard let surface else { return }
        for editor in surface.subviews where editor !== self {
            if editor.frame.intersects(panel) && !editor.isHidden {
                if covered[editor] == nil { covered[editor] = editor.alphaValue }
                editor.alphaValue = 0
            } else if let alpha = covered.removeValue(forKey: editor) { editor.alphaValue = alpha }
        }
    }

    func dismiss() {
        guard let surface else { return }
        let host = window
        let restore = host?.firstResponder === self
        clearAccessibility()
        surface.projectPicker = nil
        for (editor, alpha) in covered { editor.alphaValue = alpha }
        covered.removeAll()
        removeFromSuperview()
        if restore { host?.makeFirstResponder(previous) }
        surface.refresh()
    }

    private func layoutRows() {
        var y: CGFloat = 0
        frames = rows.map { row in
            if row.divider { y += 9 }
            defer { y += row.height }
            return Rect(x: panel.minX+5, y: y, width: panel.width-10, height: row.height)
        }
        contentHeight = y
    }

    func paint(on view: Surface) {
        let canvas = view.canvas
        let anchor = Self.anchor(view.sideWidth)
        let width = page == .main ? max(205, view.sideWidth > 0 ? anchor.width : view.sidebarWidth-20) : max(320, anchor.width)
        let top: CGFloat = view.sideWidth > 0 ? anchor.maxY + 2 : 10
        let previousHeight = panel.height
        panel = Rect(x: anchor.minX, y: top, width: min(width, canvas.size.width-20), height: 0)
        layoutRows()
        panel.size.height = min(contentHeight+10, canvas.size.height-top-10)
        offset = min(limit, offset)
        if panel.height != previousHeight { revealSelection() }

        updateAccessibleFrames()
        let clip = canvas.clip
        defer { canvas.clip = clip }
        canvas.clip = Rect(origin: .zero, size: canvas.size)
        canvas.box(panel.offsetBy(dx: 0, dy: 2), line, 10)
        canvas.box(panel, .border, 10)
        canvas.box(panel.insetBy(dx: 1, dy: 1), .raised, 9)
        canvas.clip = viewport
        for (index, row) in rows.enumerated() {
            let r = frames[index].offsetBy(dx: 0, dy: viewport.minY-offset)
            if row.divider { canvas.box(Rect(x: r.minX+7, y: r.minY-5, width: r.width-14, height: 1), line) }
            guard viewport.intersects(r) else { continue }
            if selected == index { canvas.box(r, .selection, 6) }
            let current = row.icon == "checkmark"
            let tint: MetalColor = row.command == nil ? .disabled : current ? accent : muted
            view.badge(row.icon, r.minX+8, r.midY-7, 14, tint)
            let expands = row.expands
            if expands { view.badge("chevron.right", r.maxX-18, r.midY-5, 10, muted) }
            let width = r.width - (expands ? 52 : 37)
            canvas.label(row.title, r.minX+30, r.minY+7, width, 13, row.command == nil ? .disabled : ink,
                         bold: current || (page != .main && index == 0), truncateHead: page == .remove && index > 0)
            if let detail = row.detail { canvas.label(detail, r.minX+30, r.minY+24, width, 11, muted, truncateHead: true) }
        }
        if limit > 0 {
            let height = max(22, viewport.height * viewport.height / contentHeight)
            canvas.box(Rect(x: viewport.maxX-3, y: viewport.minY + offset/limit*(viewport.height-height),
                            width: 3, height: height), faint, 1.5)
        }
    }

    private func point(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }
    private func target(_ point: CGPoint) -> Int? {
        guard viewport.contains(point) else { return nil }
        let translated = CGPoint(x: point.x, y: point.y-viewport.minY+offset)
        return frames.firstIndex { $0.contains(translated) }
    }

    private func highlight(_ index: Int?) {
        toolTip = index.map { rows[$0].help ?? rows[$0].title }
        let old = selected
        selected = index.flatMap { rows[$0].command == nil ? nil : $0 }
        if old != selected {
            let active = selected.map { [accessibleRows[$0]] } ?? []
            setAccessibilitySelectedChildren(active)
            NSAccessibility.post(element: self, notification: .selectedChildrenChanged)
        }
        surface?.refresh()
    }

    private func revealSelection() {
        guard let selected else { return }
        let r = frames[selected]
        offset = max(0, min(limit, max(r.maxY-viewport.height, min(offset, r.minY))))
    }

    private func show(_ next: Model.Page) {
        if next != .main { parentIndex = selected }
        page = next
        selected = nil
        rows = model.rows(next)
        rebuildAccessibility()
        layoutRows()
        offset = 0
        highlight(next == .main ? parentIndex : rows.indices.dropFirst().first { rows[$0].command != nil })
        revealSelection()
    }

    private func choose(_ index: Int) {
        guard let command = rows[index].command else { return }
        if case .page(let next) = command { return show(next) }
        dismiss()
        performCommand(command)
    }

    override func mouseMoved(with event: NSEvent) { highlight(target(point(event))) }
    override func mouseExited(with event: NSEvent) { highlight(nil) }
    override func mouseDown(with event: NSEvent) {
        let p = point(event)
        guard panel.contains(p) else { return dismiss() }
        if let index = target(p) { highlight(index); choose(index) }
    }
    override func rightMouseDown(with event: NSEvent) { dismiss() }
    override func otherMouseDown(with event: NSEvent) { dismiss() }
    override func scrollWheel(with event: NSEvent) {
        offset = min(limit, max(0, offset-event.scrollingDeltaY*(event.hasPreciseScrollingDeltas ? 1 : 31)))
        highlight(target(point(event)))
    }
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53: dismiss()
        case 123: if page != .main { show(.main) }
        case 124:
            if page == .main, let selected, case .page(let next) = rows[selected].command { show(next) }
        case 36, 76, 49: if let selected { choose(selected) }
        case 125, 126, 48:
            let up = event.keyCode == 126 || (event.keyCode == 48 && event.modifierFlags.contains(.shift))
            var i = selected ?? (up ? 0 : -1)
            repeat { i = (i + (up ? rows.count-1 : 1)) % rows.count } while rows[i].command == nil
            highlight(i)
            revealSelection()
        default: break
        }
    }
}

private extension MetalProjectPicker {
    func clearAccessibility() {
        for item in accessibleRows {
            item.press = nil
            item.setAccessibilityParent(nil)
            NSAccessibility.post(element: item, notification: .uiElementDestroyed)
        }
        accessibleRows.removeAll()
        setAccessibilityChildren([])
        setAccessibilityVisibleChildren([])
        setAccessibilitySelectedChildren([])
    }

    func rebuildAccessibility() {
        clearAccessibility()
        accessibleRows = rows.enumerated().map { index, row in
            let item = AccessibleRow()
            item.setAccessibilityParent(self)
            item.setAccessibilityRole(.menuItem)
            let back = page != .main && index == 0
            let label = back ? "Back to Switch Project" : row.title
            item.setAccessibilityLabel([label, row.detail].compactMap { $0 }.joined(separator: ", "))
            item.setAccessibilityHelp(row.help)
            item.setAccessibilityEnabled(row.command != nil)
            let current = row.icon == "checkmark"
            item.setAccessibilitySelected(current)
            if current { item.setAccessibilityValue("Current project") }
            if row.command != nil {
                item.press = { [weak self] in
                    guard let self, surface?.projectPicker === self else { return false }
                    highlight(index)
                    choose(index)
                    return true
                }
            }
            return item
        }
        setAccessibilityChildren(accessibleRows)
        NSAccessibility.post(element: self, notification: .layoutChanged)
    }

    func updateAccessibleFrames() {
        var visible = [AccessibleRow]()
        for (index, item) in accessibleRows.enumerated() {
            let frame = frames[index].offsetBy(dx: 0, dy: viewport.minY-offset).intersection(viewport)
            item.setAccessibilityFrameInParentSpace(frame.isNull ? .zero : frame)
            if !frame.isNull { visible.append(item) }
        }
        setAccessibilityVisibleChildren(visible)
    }
}

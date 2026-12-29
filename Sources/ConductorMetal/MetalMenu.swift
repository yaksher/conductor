import MetalKit
import AppKit

/// Non-key child panels leave the text responder and modal sheet session intact.
@MainActor enum MetalMenu {
    static func showChoices(_ titles: [String], selected: Int, from view: NSView,
                            disabled: Set<Int> = [], onSelect: @escaping (Int) -> Void) {
        let picker = view as? NSPopUpButton
        let items = picker?.itemArray
        let oldSelection = picker?.indexOfSelectedItem
        let checked: Set<Int> = titles.indices.contains(selected) ? [selected] : []
        guard let index = track(titles, from: view, checked: checked, disabled: disabled) else { return }
        if let picker {
            guard picker.isEnabled, picker.itemArray == items, picker.indexOfSelectedItem == oldSelection,
                  picker.item(at: index)?.isEnabled == true, picker.itemTitles == titles else { return }
        }
        onSelect(index)
    }

    static func choose(_ titles: [String]) -> Int? {
        guard let view = NSApp.keyWindow?.contentView else { return nil }
        return track(titles, from: view, point: NSEvent.mouseLocation)
    }

    static func popUp(_ menu: NSMenu, at point: CGPoint, in view: NSView) {
        guard let window = view.window else { return }
        let items = menu.items.filter { !$0.isHidden }
        let disabled = Set(items.indices.filter { !items[$0].isEnabled || items[$0].isSeparatorItem })
        let origin = window.convertPoint(toScreen: view.convert(point, to: nil))
        guard let index = track(items.map(\.title), from: view, point: origin,
                                checked: Set(items.indices.filter { items[$0].state == .on }),
                                disabled: disabled, separators: Set(items.indices.filter { items[$0].isSeparatorItem })),
              menu.items.contains(items[index]), items[index].isEnabled, !items[index].isHidden,
              let action = items[index].action else { return }
        NSApp.sendAction(action, to: items[index].target, from: items[index])
    }

    private static var tracking = false

    private static func track(_ titles: [String], from view: NSView, point: CGPoint? = nil,
                              checked: Set<Int> = [], disabled: Set<Int> = [], separators: Set<Int> = []) -> Int? {
        guard !tracking, titles.indices.contains(where: { !disabled.contains($0) }),
              let parent = view.window, let canvas = MetalChrome.canvas else { return nil }
        tracking = true
        defer { tracking = false }
        let desktop = NSApp.delegate as? Desktop
        let session = desktop?.session
        let selected = desktop?.view?.selected
        let scope = desktop?.view?.widgetProjectID
        let loading = desktop?.view?.loading
        let key = NSApp.keyWindow
        let sheet = parent.attachedSheet
        let ownerFrame = parent.frame
        func current() -> Bool {
            NSApp.isActive && parent.isVisible && !parent.isMiniaturized && parent.frame == ownerFrame &&
            view.window === parent && !view.isHiddenOrHasHiddenAncestor && key === NSApp.keyWindow &&
            parent.attachedSheet === sheet && desktop?.session === session &&
            desktop?.view?.selected == selected && desktop?.view?.widgetProjectID == scope &&
            desktop?.view?.loading == loading
        }
        let anchor = point.map { CGRect(origin: $0, size: .zero) }
            ?? parent.convertToScreen(view.convert(view.bounds, to: nil))
        let center = CGPoint(x: anchor.midX, y: anchor.midY)
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? parent.screen,
              current() else { return nil }
        let visible = screen.visibleFrame.insetBy(dx: 5, dy: 5)
        let rows = MetalMenuRows(titles, checked: checked, disabled: disabled, separators: separators)
        let frame = placement(for: rows, anchor: anchor, visible: visible)
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.worksWhenModal = true
        panel.isReleasedWhenClosed = false
        panel.level = .popUpMenu
        panel.hasShadow = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.appearance = parent.appearance
        panel.acceptsMouseMovedEvents = true
        let list = MetalMenuList(frame: CGRect(origin: .zero, size: frame.size), device: canvas.device)
        list.canvas = canvas
        list.rows = rows
        list.isPaused = true
        list.enableSetNeedsDisplay = true
        list.delegate = list
        list.layer?.cornerRadius = 10
        list.layer?.masksToBounds = true
        panel.contentView = list
        parent.addChildWindow(panel, ordered: .above)
        panel.orderFront(nil)
        defer {
            parent.removeChildWindow(panel)
            panel.orderOut(nil)
            list.delegate = nil
        }
        list.prepare()
        while current() && panel.isVisible && !list.finished {
            guard let event = NSApp.nextEvent(matching: .any, until: Date(timeIntervalSinceNow: 0.1),
                                              inMode: .eventTracking, dequeue: true) else { continue }
            if !list.handle(event) { NSApp.sendEvent(event) }
        }
        return current() ? list.result : nil
    }

    static func placement(for rows: MetalMenuRows, anchor: CGRect, visible: CGRect) -> CGRect {
        let width = min(visible.width, max(anchor.width, rows.width))
        let below = anchor.minY - visible.minY - 3
        let above = visible.maxY - anchor.maxY - 3
        let height = min(visible.height, 490, rows.height, max(80, below, above))
        let y = below >= height || below >= above ? anchor.minY - height - 3 : anchor.maxY + 3
        return CGRect(x: min(max(visible.minX, anchor.minX), visible.maxX - width),
                      y: min(max(visible.minY, y), visible.maxY - height), width: width, height: height)
    }
}

struct MetalMenuRows {
    let titles: [String]
    let checked, disabled, separators: Set<Int>
    let offsets: [CGFloat]
    let width, height: CGFloat

    init(_ titles: [String], checked: Set<Int>, disabled: Set<Int>, separators: Set<Int>) {
        self.titles = titles
        self.checked = checked
        self.disabled = disabled
        self.separators = separators
        var top: CGFloat = 5
        offsets = titles.indices.map { i in
            defer { top += separators.contains(i) ? 9 : 29 }
            return top
        }
        height = top + 5
        var longest: CGFloat = 146
        for title in titles {
            longest = max(longest, (String(title.prefix(100)) as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13)]).width)
            if longest >= 555 { break }
        }
        width = min(610, ceil(longest) + 55)
    }

    func next(after start: Int?, direction: Int, matching prefix: String = "") -> Int? {
        for distance in 1..<(titles.count + 1) {
            let index = ((start ?? (direction > 0 ? -1 : 0)) + direction * distance + titles.count) % titles.count
            if disabled.contains(index) { continue }
            let title = titles[index].drop(while: { $0 == "✓" || $0.isWhitespace })
            if prefix.isEmpty || title.range(of: prefix, options: [.caseInsensitive, .diacriticInsensitive, .anchored]) != nil {
                return index
            }
        }
        return nil
    }
}

@MainActor private final class MetalMenuItem: NSAccessibilityElement {
    weak var list: MetalMenuList?
    var index = 0
    override func accessibilityPerformPress() -> Bool {
        guard let list, !list.finished, !list.rows.disabled.contains(index) else { return false }
        list.finish(index)
        return true
    }
}

@MainActor final class MetalMenuList: MTKView, MTKViewDelegate {
    var canvas: Canvas!
    var rows: MetalMenuRows!
    private(set) var result: Int?
    private(set) var finished = false
    private var elements = [MetalMenuItem]()
    private var focus: Int?
    private var offset: CGFloat = 0
    private var search = ""
    private var lastKey: TimeInterval = 0
    private var pressed = false
    private var limit: CGFloat { max(0, rows.height - bounds.height) }
    override var isFlipped: Bool { true }

    func prepare() {
        setAccessibilityElement(true)
        setAccessibilityRole(.menu)
        setAccessibilityLabel("Options")
        elements = rows.titles.indices.compactMap { i -> MetalMenuItem? in
            guard !rows.separators.contains(i) else { return nil }
            let item = MetalMenuItem()
            item.list = self
            item.index = i
            item.setAccessibilityParent(self)
            item.setAccessibilityRole(.menuItem)
            item.setAccessibilityLabel(rows.titles[i])
            item.setAccessibilityEnabled(!rows.disabled.contains(i))
            if rows.checked.contains(i) { item.setAccessibilityValue("✓") }
            return item
        }
        setAccessibilityChildren(elements)
        highlight(rows.checked.sorted().first { rows.titles.indices.contains($0) && !rows.disabled.contains($0) })
    }

    func finish(_ index: Int?) {
        result = index
        finished = true
    }

    override func accessibilityPerformCancel() -> Bool { finish(nil); return true }

    private func rect(_ index: Int) -> CGRect {
        CGRect(x: 5, y: rows.offsets[index] - offset, width: bounds.width - 10,
               height: rows.separators.contains(index) ? 9 : 29)
    }

    private func highlight(_ index: Int?, reveal: Bool = true) {
        focus = index
        if reveal, let index {
            let row = rect(index)
            offset += min(0, row.minY - 5) + max(0, row.maxY - bounds.height + 5)
            offset = min(limit, max(0, offset))
        }
        update()
    }

    private func update() {
        draw()
        guard let window else { return }
        for item in elements {
            item.setAccessibilitySelected(item.index == focus)
            item.setAccessibilityFrame(window.convertToScreen(convert(rect(item.index), to: nil)))
        }
        setAccessibilitySelectedChildren(elements.filter { $0.index == focus })
        NSAccessibility.post(element: self, notification: .selectedChildrenChanged)
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let drawable = currentDrawable, bounds.width > 0 else { return }
        canvas.render(drawable.texture, scale: CGFloat(drawable.texture.width) / bounds.width,
                      drawable: drawable, appearance: effectiveAppearance) { paint() }
    }

    func paint() {
        canvas.box(bounds, .border, 10)
        canvas.box(bounds.insetBy(dx: 1, dy: 1), .raised, 9)
        canvas.clip = bounds.insetBy(dx: 3, dy: 4)
        for i in rows.titles.indices {
            let row = rect(i)
            if row.maxY < 4 { continue }
            if row.minY > bounds.height - 4 { break }
            if rows.separators.contains(i) {
                canvas.box(CGRect(x: 13, y: row.midY, width: bounds.width - 26, height: 1), line)
                continue
            }
            if i == focus { canvas.box(row, .brandSurface, 6) }
            let color = rows.disabled.contains(i) ? faint : i == focus ? accent : ink
            if rows.checked.contains(i) { canvas.label("checkmark", 11, row.minY + 7, 17, 13, accent, icon: true) }
            let left: CGFloat = rows.checked.isEmpty ? 15 : 32
            canvas.label(rows.titles[i], left, row.minY + 6, bounds.width - left - 17, 13, color)
        }
        if limit > 0 {
            let track = bounds.height - 16
            let thumb = max(20, track * bounds.height / rows.height)
            canvas.box(CGRect(x: bounds.width - 7, y: 8 + (track - thumb) * offset / limit,
                              width: 3, height: thumb), faint, 1.5)
        }
    }

    func handle(_ event: NSEvent) -> Bool {
        switch event.type {
        case .keyDown:
            if !event.modifierFlags.intersection([.command, .control]).isEmpty {
                finish(nil)
                return false
            }
            key(event)
        case .scrollWheel:
            let delta = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 29)
            offset = min(limit, max(0, offset - delta))
            highlight(nil)
        case .leftMouseDown, .rightMouseDown, .otherMouseDown, .mouseMoved,
             .leftMouseDragged, .rightMouseDragged, .leftMouseUp, .rightMouseUp, .otherMouseUp:
            guard let window else { finish(nil); return true }
            let location = event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
            let point = convert(window.convertPoint(fromScreen: location), from: nil)
            let index = bounds.contains(point) ? rows.titles.indices.first {
                rect($0).contains(point) && !rows.disabled.contains($0)
            } : nil
            switch event.type {
            case .leftMouseDown, .rightMouseDown, .otherMouseDown:
                if !bounds.contains(point) { finish(nil); return true }
                pressed = true
            case .leftMouseDragged, .rightMouseDragged:
                pressed = true
            case .leftMouseUp, .rightMouseUp, .otherMouseUp:
                if pressed && (index != nil || !bounds.contains(point)) { finish(index) }
                pressed = false
                return true
            default: break
            }
            if focus != index { highlight(index, reveal: false) }
        default: return false
        }
        return true
    }

    private func key(_ event: NSEvent) {
        let code = event.keyCode
        switch code {
        case 48, 53: finish(nil)
        case 36, 76, 49: if let focus { finish(focus) }
        case 125, 126: highlight(rows.next(after: focus, direction: code == 125 ? 1 : -1))
        case 115, 119: highlight(rows.next(after: nil, direction: code == 115 ? 1 : -1))
        case 116, 121:
            let direction = code == 121 ? 1 : -1
            var index = focus
            for _ in 0..<max(1, Int(bounds.height / 29) - 1) {
                guard let next = rows.next(after: index, direction: direction) else { break }
                if let index, (next - index) * direction <= 0 { break }
                index = next
            }
            highlight(index)
        default:
            guard let text = event.characters, !text.isEmpty,
                  text.rangeOfCharacter(from: .controlCharacters) == nil else { return }
            search = (event.timestamp - lastKey < 0.8 ? search : "") + text
            lastKey = event.timestamp
            if let match = rows.next(after: nil, direction: 1, matching: search) {
                highlight(match)
            } else {
                search = text
                if let match = rows.next(after: focus, direction: 1, matching: text) { highlight(match) }
            }
            return
        }
        search = ""
    }
}

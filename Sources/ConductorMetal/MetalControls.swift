import AppKit

private extension Canvas {
    func caption(_ title: String, _ r: CGRect, _ color: MetalColor, pt: CGFloat = 13, bold: Bool = false,
                 alignment: NSTextAlignment = .center, wrap: Bool = false) {
        let size = label(title, 0, 0, r.width, pt, color, bold: bold, wrap: wrap, measure: true, lineSpacing: 0)
        let x = alignment == .center ? r.midX - size.width/2 : alignment == .right ? r.maxX - size.width : r.minX
        label(title, x, max(r.minY, r.midY - size.height/2), r.width, pt, color, bold: bold, wrap: wrap, lineSpacing: 0)
    }

    func glyph(_ name: String, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat, _ color: MetalColor) {
        label(name, x - size/2, y - size/2, size, size, color, icon: true)
    }
}

private extension NSControl {
    var hot: Bool {
        guard isEnabled, let window, window.isKeyWindow else { return false }
        return visibleRect.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
    }

    func plate(_ canvas: Canvas, _ rect: CGRect, field: Bool = false) {
        let focused = window?.firstResponder === self || (field && currentEditor() != nil)
        canvas.box(rect, focused ? accent : .border, 7)
        let fill: MetalColor = field ? .background : isHighlighted ? .selection : hot ? .controlHover : .raised
        canvas.box(rect.insetBy(dx: 1, dy: 1), isEnabled ? fill : .panel, 6)
    }
}

// Keep the original cells for tracking, keyboard equivalents, AX actions and
// target/action dispatch. Their draw pass invalidates the common Metal surface.
@MainActor class MetalButton: NSButton, MetalChromeDrawing {
    enum Role { case normal, primary, destructive }
    var role = Role.normal { didSet { needsDisplay = true } }
    var symbolName: String? { didSet { needsDisplay = true } }
    private var checkbox = false
    override func setButtonType(_ type: NSButton.ButtonType) {
        checkbox = type == .switch
        super.setButtonType(type)
    }
    override func draw(_ dirtyRect: NSRect) { MetalChrome.refresh(in: self) }

    func paintChrome(_ canvas: Canvas, in r: CGRect) {
        let pt = font?.pointSize ?? 13
        if checkbox || accessibilityRole() == .checkBox {
            let b = CGRect(x: r.minX + 1, y: r.midY - 8, width: 16, height: 16)
            let color = isEnabled ? (hot || isHighlighted ? MetalColor.hover : accent) : .disabled
            canvas.box(b, state != .off || hot ? color : .border, 5)
            if state == .off { canvas.box(b.insetBy(dx: 1, dy: 1), .background, 4) }
            else { canvas.glyph(state == .mixed ? "minus" : "checkmark", b.midX, b.midY, 12, dark) }
            canvas.caption(title, r.divided(atDistance: 24, from: .minXEdge).remainder,
                           isEnabled ? ink : muted, pt: pt, alignment: .left)
            return
        }
        var text = isEnabled ? ink : muted
        if role != .normal && isEnabled {
            canvas.box(r, role == .destructive ? .trouble : isHighlighted ? .dim : hot ? .hover : accent, 7)
            text = dark
        } else if isBordered { plate(canvas, r) }
        else if hot || isHighlighted { canvas.box(r, .controlHover, 6) }
        if let symbolName {
            canvas.glyph(symbolName, r.midX, r.midY, min(16, r.height), text)
        } else {
            canvas.caption(title, r.insetBy(dx: isBordered ? 5 : 1, dy: 0), text, pt: pt,
                           bold: role != .normal, alignment: alignment)
        }
    }
}

@MainActor final class MetalSegments: NSSegmentedControl, MetalChromeDrawing {
    override func draw(_ dirtyRect: NSRect) { MetalChrome.refresh(in: self) }

    func paintChrome(_ canvas: Canvas, in r: CGRect) {
        guard segmentCount > 0 else { return }
        canvas.box(r, .border, 8)
        canvas.box(r.insetBy(dx: 1, dy: 1), .panel, 7)
        let width = r.width / CGFloat(segmentCount)
        for index in 0..<segmentCount {
            let rect = CGRect(x: r.minX + CGFloat(index)*width, y: r.minY, width: width, height: r.height)
            let enabled = isEnabled && isEnabled(forSegment: index)
            let selected = isSelected(forSegment: index)
            if selected { canvas.box(rect.insetBy(dx: 2, dy: 2), enabled ? accent : .selection, 6) }
            canvas.caption(label(forSegment: index) ?? "", rect.insetBy(dx: 4, dy: 0),
                           enabled ? (selected ? dark : ink) : muted, pt: font?.pointSize ?? 13, bold: selected)
        }
    }
}

@MainActor final class MetalPicker: NSPopUpButton, MetalChromeDrawing {
    override func draw(_ dirtyRect: NSRect) { MetalChrome.refresh(in: self) }

    func paintChrome(_ canvas: Canvas, in r: CGRect) {
        plate(canvas, r)
        let color = isEnabled ? ink : muted
        canvas.caption(pullsDown ? itemTitles.first ?? title : titleOfSelectedItem ?? title,
                       CGRect(x: r.minX + 9, y: r.minY, width: r.width - 33, height: r.height),
                       color, pt: font?.pointSize ?? 13, alignment: .left)
        canvas.glyph(pullsDown ? "chevron.down" : "chevron.up.chevron.down", r.maxX - 14, r.midY, 12, color)
    }

    override func mouseDown(with event: NSEvent) { performClick(self) }
    override func keyDown(with event: NSEvent) {
        if [36, 49, 76, 125, 126].contains(event.keyCode) { performClick(self) }
        else { super.keyDown(with: event) }
    }
    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        performClick(self)
        return true
    }
    override func performClick(_ sender: Any?) {
        guard isEnabled else { return }
        let disabled = Set(itemArray.indices.filter { !itemArray[$0].isEnabled || (pullsDown && $0 == 0) })
        MetalMenu.showChoices(itemTitles, selected: pullsDown ? -1 : indexOfSelectedItem,
                              from: self, disabled: disabled) { [weak self] index in
            guard let self else { return }
            selectItem(at: index)
            MetalChrome.refresh(in: self)
            sendAction(action, to: target)
        }
    }
}

@MainActor final class MetalStepper: NSStepper, MetalChromeDrawing {
    override func draw(_ dirtyRect: NSRect) { MetalChrome.refresh(in: self) }
    func paintChrome(_ canvas: Canvas, in r: CGRect) {
        plate(canvas, r)
        canvas.box(CGRect(x: r.minX + 1, y: r.midY, width: r.width - 2, height: 1), line)
        canvas.glyph("chevron.up", r.midX, r.midY - r.height/4, 10, isEnabled && (valueWraps || doubleValue < maxValue) ? ink : faint)
        canvas.glyph("chevron.down", r.midX, r.midY + r.height/4, 10, isEnabled && (valueWraps || doubleValue > minValue) ? ink : faint)
    }
}

@MainActor final class MetalSlider: NSSlider, MetalChromeDrawing {
    override func draw(_ dirtyRect: NSRect) { MetalChrome.refresh(in: self) }
    func paintChrome(_ canvas: Canvas, in r: CGRect) {
        let track = CGRect(x: r.minX + 7, y: r.midY - 2, width: max(0, r.width - 14), height: 4)
        let amount = maxValue > minValue ? (doubleValue - minValue)/(maxValue - minValue) : 0
        let length = amount * track.width
        let color = isEnabled ? accent : .disabled
        canvas.box(track, .border, 2)
        canvas.box(CGRect(origin: track.origin, size: CGSize(width: length, height: 4)), color, 2)
        canvas.box(CGRect(x: track.minX + length - 7, y: r.midY - 7, width: 14, height: 14), color, 7)
    }
}

@MainActor final class MetalProgress: NSProgressIndicator, MetalChromeDrawing {
    override func draw(_ dirtyRect: NSRect) { MetalChrome.refresh(in: self) }
    func paintChrome(_ canvas: Canvas, in r: CGRect) {
        canvas.box(r, .selection, r.height/2)
        let width = maxValue > minValue ? r.width * (doubleValue - minValue)/(maxValue - minValue) : 0
        canvas.box(CGRect(origin: r.origin, size: CGSize(width: width, height: r.height)), accent, min(width, r.height)/2)
    }
}

@MainActor final class MetalSymbol: NSImageView, MetalChromeDrawing {
    var symbolName = "" { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) { MetalChrome.refresh(in: self) }
    func paintChrome(_ canvas: Canvas, in r: CGRect) {
        canvas.glyph(symbolName, r.midX, r.midY, min(r.width, r.height), accent)
    }
}

@MainActor class MetalField: NSTextField, MetalChromeDrawing {
    override var isOpaque: Bool { false }
    override func draw(_ dirtyRect: NSRect) {
        MetalChrome.refresh(in: self)
        if isEditable { cell?.drawInterior(withFrame: bounds, in: self) }
    }
    func paintChrome(_ canvas: Canvas, in r: CGRect) {
        if isEditable { plate(canvas, r, field: true); return }
        guard currentEditor() == nil else { return }
        var color = ink
        if let rgb = textColor?.usingColorSpace(.sRGB) {
            let packed = Int(round(rgb.redComponent * 255)) << 16 | Int(round(rgb.greenComponent * 255)) << 8 | Int(round(rgb.blueComponent * 255))
            color = MetalColor(packed, packed)
        }
        let bold = font.map { NSFontManager.shared.weight(of: $0) >= 6 } ?? false
        canvas.caption(stringValue, r, isEnabled ? color : muted, pt: font?.pointSize ?? 13, bold: bold,
                       alignment: alignment, wrap: cell?.wraps == true)
    }
}

@MainActor final class MetalSecureField: NSSecureTextField, MetalChromeDrawing {
    override var isOpaque: Bool { false }
    override func draw(_ dirtyRect: NSRect) {
        MetalChrome.refresh(in: self)
        cell?.drawInterior(withFrame: bounds, in: self)
    }
    func paintChrome(_ canvas: Canvas, in r: CGRect) { plate(canvas, r, field: true) }
}

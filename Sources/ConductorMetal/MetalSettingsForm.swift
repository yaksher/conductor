import AppKit
import ConductorCore

/// A page inside the shared dialog. Keep controls in the same document when editing text.
@MainActor final class MetalSettingsForm: NSView, MetalChromeDrawing, NSTextFieldDelegate, NSTextViewDelegate {
    override var isFlipped: Bool { true }
    private var handlers: [ObjectIdentifier: () -> Void] = [:]
    private var y: CGFloat = 4
    private var width: CGFloat { bounds.width - 8 }

    private var rules: [CGFloat] = []

    func paintChrome(_ canvas: Canvas, in rect: CGRect) {
        for y in rules {
            canvas.box(CGRect(x: rect.minX + 4, y: rect.minY + y, width: width, height: 1), line)
        }
    }

    func clear() {
        rules.removeAll()
        handlers.removeAll()
        subviews.forEach { $0.removeFromSuperview() }
        y = 4
    }

    func bind(_ control: NSControl, _ handler: @escaping () -> Void) {
        control.target = self
        control.action = #selector(trigger)
        handlers[ObjectIdentifier(control)] = handler
    }

    @objc private func trigger(_ sender: AnyObject) { handlers[ObjectIdentifier(sender)]?() }
    func controlTextDidChange(_ obj: Notification) { trigger(obj.object as AnyObject) }
    func textDidChange(_ notification: Notification) { trigger(notification.object as AnyObject) }

    private func place(_ view: NSView, _ height: CGFloat, x: CGFloat = 0, w: CGFloat? = nil, advance: Bool = true) {
        view.frame = NSRect(x: x + 4, y: y, width: w ?? width, height: height)
        addSubview(view)
        if advance { y += height + 9; frame.size.height = y }
    }

    func heading(_ title: String) {
        if y > 4 {
            rules.append(y + 4)
            y += 18
        }
        let field = MetalField(labelWithString: title)
        field.font = .systemFont(ofSize: 14, weight: .semibold)
        field.textColor = ink.native
        place(field, 21)
    }

    func note(_ title: String, warning: Bool = false) {
        guard !title.isEmpty else { return }
        let field = MetalField(wrappingLabelWithString: title)
        field.font = .systemFont(ofSize: 12)
        field.isSelectable = true
        field.textColor = warning ? MetalColor.warn.native : muted.native
        field.preferredMaxLayoutWidth = width
        place(field, ceil(field.cell!.cellSize(forBounds: NSRect(x: 0, y: 0, width: width - 6, height: 10000)).height) + 4)
    }

    func button(_ title: String, enabled: Bool = true, action: @escaping () -> Void) {
        let button = MetalButton(title: title, target: nil, action: nil)
        button.isEnabled = enabled
        bind(button, action)
        place(button, 30, w: min(width, max(84, button.fittingSize.width + 20)))
    }

    func check(_ title: String, on: Bool, enabled: Bool = true, action: @escaping (Bool) -> Void) {
        let button = MetalButton(checkboxWithTitle: title, target: nil, action: nil)
        button.state = on ? .on : .off
        button.isEnabled = enabled
        button.toolTip = title
        bind(button) { action(button.state == .on) }
        place(button, 24)
    }

    func segments(_ name: String, _ titles: [String], _ selected: Int, action: @escaping (Int) -> Void) {
        heading(name)
        let control = MetalSegments(labels: titles, trackingMode: .selectOne, target: nil, action: nil)
        control.segmentDistribution = .fillEqually
        control.selectedSegment = selected
        control.setAccessibilityLabel(name)
        bind(control) { action(control.selectedSegment) }
        place(control, 32)
    }

    func choice(_ name: String, _ titles: [String], _ selected: Int, enabled: Bool = true,
                action: @escaping (Int) -> Void) {
        let picker = MetalPicker()
        for title in titles { picker.menu?.addItem(NSMenuItem(title: title, action: nil, keyEquivalent: "")) }
        picker.selectItem(at: selected)
        picker.setAccessibilityLabel(name)
        picker.isEnabled = enabled
        bind(picker) { action(picker.indexOfSelectedItem) }
        place(MetalField(labelWithString: name), 30, w: 170, advance: false)
        place(picker, 30, x: 174, w: width - 174)
    }

    func limit(_ name: String, _ text: String, change: @escaping (String) -> Void) {
        let field = MetalField(string: text)
        field.setAccessibilityLabel(name)
        field.delegate = self
        field.alignment = .right
        let step = MetalStepper()
        step.minValue = 1
        step.maxValue = 64
        step.valueWraps = false
        step.integerValue = MetalSettingsDefaults.value(text) ?? 1
        step.setAccessibilityLabel(name)
        let update = {
            if let value = MetalSettingsDefaults.value(field.stringValue) {
                step.integerValue = value
                field.textColor = ink.native
            } else { field.textColor = MetalColor.trouble.native }
            change(field.stringValue)
        }
        handlers[ObjectIdentifier(field)] = update
        bind(step) { field.stringValue = String(step.integerValue); update() }
        place(MetalField(labelWithString: name), 28, w: width - 100, advance: false)
        place(field, 28, x: width - 92, w: 62, advance: false)
        place(step, 28, x: width - 24, w: 22)
    }

    func editor(_ name: String, _ value: String, change: @escaping (String) -> Void) {
        heading(name)
        let scroll = NSTextView.scrollableTextView()
        MetalChrome.editor(scroll)
        let editor = scroll.documentView as! NSTextView
        editor.drawsBackground = false
        editor.textColor = ink.native
        editor.insertionPointColor = accent.native
        editor.isRichText = false
        editor.allowsUndo = true
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.font = .systemFont(ofSize: 13)
        editor.textContainerInset = NSSize(width: 10, height: 9)
        editor.string = value
        editor.setAccessibilityLabel(name)
        editor.delegate = self
        handlers[ObjectIdentifier(editor)] = { change(editor.string) }
        place(scroll, 106)
    }

    func progress(_ value: Int) {
        let bar = MetalProgress()
        bar.isIndeterminate = false
        bar.doubleValue = Double(value)
        place(bar, 10)
    }
}

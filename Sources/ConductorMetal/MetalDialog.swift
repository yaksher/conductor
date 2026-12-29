import AppKit
import ConductorCore

/// Shared, window-attached forms. The document is stable across repeated
/// presentations (for instance, backing out of a policy confirmation).
@MainActor final class Dialog: NSObject {
    private final class Document: NSView {
        override var isFlipped: Bool { true }
    }
    private final class Sheet: NSPanel {
        weak var owner: Dialog?
        override func cancelOperation(_ sender: Any?) { owner?.choose(nil) }
        override func performClose(_ sender: Any?) { owner?.choose(nil) }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            // AppKit moves Return from the button to the window's default
            // cell. Single-line field editors sometimes consume it first.
            if event.charactersIgnoringModifiers == "\r",
               event.modifierFlags.intersection([.shift, .control, .option, .command]).isEmpty,
               let button = owner?.buttons.first, button.tag == 0, button.isEnabled,
               defaultButtonCell === button.cell, let editor = firstResponder as? NSTextView,
               editor.isFieldEditor, !editor.hasMarkedText(),
               let field = editor.delegate as? NSTextField, field.action == nil {
                button.performClick(nil)
                return true
            }
            return super.performKeyEquivalent(with: event)
        }
    }

    private let body = Document()
    private let sheet = Sheet(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
    private let error = NSTextField(wrappingLabelWithString: "")
    private let icon: String
    private var y: CGFloat = 0
    private var active = false
    private var modal = false
    private var result: Int?
    private var closing = false
    let width: CGFloat
    weak var focus: NSView?
    var panel: NSPanel { sheet }
    private(set) var buttons = [NSButton]()
    var validate: ((Int) -> String?)?
    var shouldClose: ((Int?) -> Bool)?
    var busy = false {
        didSet { buttons.forEach { $0.isEnabled = !busy } }
    }

    static func color(_ hex: Int) -> NSColor {
        // Keep the canvas palette in dark mode. Native sheet controls follow
        // the app preference, including changes made while Settings is open.
        let light: Int
        switch hex {
        case ink: light = 0x19212d
        case muted, 0xb6bfce: light = 0x526071
        case faint: light = 0x617080
        case accent: light = 0x007253
        case dark: light = 0xffffff
        case backplate: light = 0xf4f6f9
        case line: light = 0xcbd2dc
        case 0x12161e: light = 0xffffff
        default: light = hex
        }
        return NSColor(name: nil) { appearance in
            let value = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? hex : light
            return NSColor(srgbRed: CGFloat(value >> 16 & 255)/255, green: CGFloat(value >> 8 & 255)/255,
                           blue: CGFloat(value & 255)/255, alpha: 1)
        }
    }

    init(_ title: String, _ detail: String = "", icon: String = "square.stack", width: CGFloat = 490) {
        self.width = width
        self.icon = icon
        super.init()
        sheet.owner = self
        sheet.title = title
        sheet.isReleasedWhenClosed = false
        sheet.hidesOnDeactivate = false
        sheet.backgroundColor = Self.color(backplate)
        sheet.titleVisibility = .hidden
        sheet.titlebarAppearsTransparent = true
        sheet.styleMask.insert(.fullSizeContentView)
        if !detail.isEmpty {
            label(detail)
            (body.subviews.last as? NSTextField)?.textColor = Self.color(0xb6bfce)
            y += 6
        }
    }

    private func add(_ view: NSView, height: CGFloat) {
        view.frame = NSRect(x: 0, y: y + 4, width: width, height: height)
        body.addSubview(view)
        y += height + 10
    }

    func custom(_ view: NSView, height: CGFloat) { add(view, height: height) }

    func section(_ title: String, icon: String? = nil) {
        if y > 0 { y += 7 }
        let row = NSView()
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 14, weight: .semibold)
        label.textColor = Self.color(ink)
        let offset: CGFloat = icon == nil ? 0 : 24
        label.frame = NSRect(x: offset, y: 0, width: width-offset, height: 20)
        label.toolTip = title
        row.addSubview(label)
        if let icon { row.addSubview(symbol(icon, size: 17, x: 0, y: 2)) }
        add(row, height: 21)
    }

    private func symbol(_ name: String, size: CGFloat, x: CGFloat, y: CGFloat) -> NSImageView {
        let image = NSImageView(frame: NSRect(x: x, y: y, width: size, height: size))
        image.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        image.symbolConfiguration = .init(pointSize: size * 0.8, weight: .medium)
        image.contentTintColor = Self.color(accent)
        return image
    }

    func tabs(_ titles: [String], selected: Int = 0) -> NSSegmentedControl {
        let tabs = NSSegmentedControl(labels: titles, trackingMode: .selectOne, target: nil, action: nil)
        tabs.segmentDistribution = .fillEqually
        tabs.selectedSegment = titles.indices.contains(selected) ? selected : -1
        add(tabs, height: 28)
        return tabs
    }

    func label(_ text: String) {
        guard !text.isEmpty else { return }
        let label = NSTextField(wrappingLabelWithString: text)
        label.isSelectable = true
        label.textColor = Self.color(ink)
        label.font = .systemFont(ofSize: 13)
        label.preferredMaxLayoutWidth = width
        add(label, height: ceil(label.cell!.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 10000)).height))
    }

    func field(_ name: String, _ text: String = "", secure: Bool = false) -> NSTextField {
        label(name)
        let input = secure ? NSSecureTextField() : NSTextField()
        input.controlSize = .large
        input.bezelStyle = .roundedBezel
        input.stringValue = text
        input.placeholderString = name
        input.setAccessibilityLabel(name)
        add(input, height: 30)
        if focus == nil { focus = input }
        return input
    }

    func date(_ value: Date) -> NSDatePicker {
        let picker = NSDatePicker()
        picker.datePickerElements = [.yearMonthDay, .hourMinute]
        picker.dateValue = value
        add(picker, height: 26)
        return picker
    }

    func check(_ title: String, on: Bool = false) -> NSButton {
        let button = NSButton(checkboxWithTitle: title, target: nil, action: nil)
        button.state = on ? .on : .off
        add(button, height: 20)
        return button
    }

    func picker(_ options: [String], selected: Int = 0) -> NSPopUpButton {
        let picker = NSPopUpButton()
        // NSPopUpButton drops duplicate titles. Indices must stay aligned
        // when agents or schema choices share the same display name.
        for title in options {
            picker.menu?.addItem(NSMenuItem(title: title, action: nil, keyEquivalent: ""))
        }
        picker.selectItem(at: selected)
        add(picker, height: 26)
        return picker
    }

    @discardableResult
    func text(_ value: String, edit: Bool = false, height: CGFloat = 175) -> NSTextView {
        let scroll = NSTextView.scrollableTextView()
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 8
        scroll.layer?.borderWidth = 1
        scroll.layer?.borderColor = Self.color(line).cgColor
        scroll.hasHorizontalScroller = false
        add(scroll, height: height)
        let input = scroll.documentView as! NSTextView
        input.backgroundColor = Self.color(0x12161e)
        input.textColor = Self.color(ink)
        input.insertionPointColor = Self.color(accent)
        input.isRichText = false
        input.isEditable = edit
        input.allowsUndo = edit
        input.isAutomaticQuoteSubstitutionEnabled = false
        input.isAutomaticDashSubstitutionEnabled = false
        input.isAutomaticTextReplacementEnabled = false
        input.textContainerInset = NSSize(width: 5, height: 6)
        input.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        input.string = value
        input.setSelectedRange(NSRange(location: 0, length: 0))
        if edit && focus == nil { focus = input }
        return input
    }

    func problem(_ message: String) {
        error.stringValue = message
        error.toolTip = message
        if !message.isEmpty {
            NSAccessibility.post(element: sheet, notification: .announcementRequested,
                                 userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        }
    }

    @objc private func clicked(_ sender: NSButton) {
        choose(sender.tag < 0 ? nil : sender.tag)
    }

    private func choose(_ index: Int?) {
        guard active, !busy, !closing, sheet.attachedSheet == nil else { return }
        if let index, let message = validate?(index) {
            problem(message)
            return
        }
        guard shouldClose?(index) != false else { return }
        result = index
        finish()
    }

    func dismiss() {
        guard active, !closing else { return }
        result = nil
        finish()
    }

    private func finish() {
        closing = true
        if modal {
            if NSApp.modalWindow === sheet { NSApp.stopModal() }
        } else {
            sheet.sheetParent?.endSheet(sheet)
        }
    }

    private func layout(_ actions: [String], close: String, cautious: Bool, parent: NSWindow) {
        let root = Document()
        let inset: CGFloat = 24
        let total = width + 2 * inset
        let title = NSTextField(labelWithString: sheet.title)
        title.font = .systemFont(ofSize: 19, weight: .semibold)
        title.textColor = Self.color(ink)
        title.lineBreakMode = .byTruncatingTail
        title.toolTip = sheet.title
        title.frame = NSRect(x: inset + 34, y: 20, width: width - 34, height: 26)
        root.addSubview(symbol(icon, size: 24, x: inset, y: 20))
        root.addSubview(title)
        let cancel = actions.isEmpty && close == "Cancel" ? "Close" : close
        buttons = (actions + [cancel]).enumerated().map { index, name in
            let button = NSButton(title: name, target: self, action: #selector(clicked(_:)))
            let isCancel = index == actions.count
            button.tag = isCancel ? -1 : index
            button.controlSize = .large
            button.bezelStyle = .rounded
            button.font = .systemFont(ofSize: 13, weight: .medium)
            button.isEnabled = !busy
            button.toolTip = name
            if isCancel { button.keyEquivalent = "\u{1b}" }
            else if index == 0 {
                if !cautious { button.keyEquivalent = "\r" }
                button.bezelColor = Self.color(accent)
                button.contentTintColor = Self.color(dark)
            }
            return button
        }
        var x = total - inset
        var row: CGFloat = 0
        for button in buttons {
            let size = min(width, max(84, button.intrinsicContentSize.width + 8))
            if x - size < inset {
                row += 38
                x = total - inset
            }
            button.frame = NSRect(x: x - size, y: row, width: size, height: 34)
            x -= size + 6
            root.addSubview(button)
        }
        let top: CGFloat = 58
        let footer = row + 56
        let errorHeight: CGFloat = validate != nil || shouldClose != nil ? 38 : 8
        let available = (parent.screen?.visibleFrame.height ?? 800) - 96 - top - footer - errorHeight
        let visible = min(y, max(90, available))
        let height = top + visible + errorHeight + footer
        let scroll = NSScrollView(frame: NSRect(x: inset, y: top, width: width + 16, height: visible))
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = y > visible
        body.frame.size = NSSize(width: width, height: y)
        scroll.documentView = body
        root.addSubview(scroll)
        error.frame = NSRect(x: inset, y: top + visible, width: width, height: errorHeight)
        error.textColor = .systemOrange
        error.font = .systemFont(ofSize: 12, weight: .medium)
        error.isSelectable = true
        root.addSubview(error)
        for button in buttons { button.frame.origin.y = height - 50 - button.frame.minY }
        root.frame.size = NSSize(width: total, height: height)
        sheet.contentView = root
        sheet.setContentSize(root.frame.size)
        sheet.initialFirstResponder = focus ?? (cautious ? buttons.last : nil)
        sheet.recalculateKeyViewLoop()
    }

    private func host(_ parent: NSWindow?) -> NSWindow? {
        var host = parent ?? NSApp.keyWindow ?? NSApp.mainWindow
        while let nested = host?.attachedSheet { host = nested }
        return host === sheet ? nil : host
    }

    /// Nonblocking presentation for live forms. AppKit retains this completion
    /// through external endSheet calls as well as button-driven dismissal.
    func present(_ actions: [String] = [], close: String = "Cancel", cautious: Bool = false,
                 parent: NSWindow? = nil, completion: @escaping (Int?) -> Void) {
        guard !active, let host = host(parent) else { completion(nil); return }
        active = true
        closing = false
        result = nil
        layout(actions, close: close, cautious: cautious, parent: host)
        host.beginSheet(sheet) { [self] _ in
            active = false
            completion(result)
        }
    }

    /// Synchronous compatibility for existing action handlers. End the modal
    /// loop before detaching, so a subsequent confirmation has the same host.
    func show(_ actions: [String] = [], close: String = "Cancel", cautious: Bool = false,
              parent: NSWindow? = nil) -> Int? {
        guard !active, let host = host(parent) else { return nil }
        active = true
        closing = false
        result = nil
        modal = true
        layout(actions, close: close, cautious: cautious, parent: host)
        host.beginSheet(sheet) { [weak sheet] _ in
            if let sheet, sheet.sheetParent == nil, NSApp.modalWindow === sheet { NSApp.abortModal() }
        }
        let response = NSApp.runModal(for: sheet)
        modal = false
        if sheet.sheetParent === host { host.endSheet(sheet) }
        active = false
        return response == .abort ? nil : result
    }

    func confirm(_ action: String) -> Bool { show([action], cautious: true) == 0 }
}

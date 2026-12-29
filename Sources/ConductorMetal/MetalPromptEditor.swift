import AppKit
import ConductorCore

private final class PromptRows: NSView, MetalChromeDrawing {
    override var isFlipped: Bool { true }
    var selected = false

    func paintChrome(_ canvas: Canvas, in rect: CGRect) {
        guard selected else { return }
        canvas.box(rect, .brandSurface, 7)
        canvas.box(CGRect(x: rect.minX, y: rect.minY + 8, width: 3, height: rect.height - 16), accent, 1.5)
    }
}

private final class PromptButton: MetalButton {
    var invoke: (() -> Void)?
    @objc func clicked() { invoke?() }
}

final class MetalPromptEditor: NSView, MetalChromeDrawing, NSTextFieldDelegate, NSTextViewDelegate {
    override var isFlipped: Bool { true }
    private var draft: MetalPromptDraft
    private let standing: String
    private let pasteboard: NSPasteboard
    private let savedDefaults: PromptLibrary?
    private let onChange: (PromptLibrary) -> Void
    var onSelection: ((AgentRole, String?) -> Void)?
    private var renderedSize = NSSize.zero
    private weak var selectedRow: NSButton?
    private weak var nameField: NSTextField?
    private weak var instructions: NSTextView?
    private weak var list: NSScrollView?

    init(library: PromptLibrary, standing: String, role: AgentRole, selectedID: String? = nil,
         savedDefaults: PromptLibrary? = MetalPromptDefaults.saved, pasteboard: NSPasteboard = .general,
         onChange: @escaping (PromptLibrary) -> Void) {
        draft = MetalPromptDraft(library: library, role: role, selectedID: selectedID)
        self.standing = standing
        self.pasteboard = pasteboard
        self.savedDefaults = savedDefaults
        self.onChange = onChange
        super.init(frame: NSRect(x: 0, y: 0, width: 744, height: 435))
        refresh(reveal: draft.selectedID)
    }

    required init?(coder: NSCoder) { fatalError() }

    func paintChrome(_ canvas: Canvas, in rect: CGRect) {
        canvas.box(CGRect(x: rect.minX + 224, y: rect.minY + 41, width: 1, height: rect.height - 90), line)
        canvas.box(CGRect(x: rect.minX, y: rect.maxY - 43, width: rect.width, height: 1), line)
    }

    override func layout() {
        super.layout()
        if bounds.size != renderedSize && bounds.width >= 650 && bounds.height >= 374 {
            refresh(reveal: draft.selectedID)
        }
    }

    @discardableResult
    private func label(_ text: String, _ frame: NSRect, heading: Bool = false, in parent: NSView? = nil) -> NSTextField {
        let label = MetalField(wrappingLabelWithString: text)
        label.frame = frame
        label.font = .systemFont(ofSize: heading ? 13 : 12, weight: heading ? .semibold : .regular)
        label.textColor = Dialog.color(heading ? ink : muted)
        (parent ?? self).addSubview(label)
        return label
    }

    @discardableResult
    private func button(_ title: String, _ frame: NSRect, in parent: NSView? = nil, icon: String? = nil,
                        action: @escaping (MetalPromptEditor) -> Void) -> NSButton {
        let button = PromptButton(frame: frame)
        button.title = title
        button.bezelStyle = .rounded
        button.target = button
        button.action = #selector(PromptButton.clicked)
        button.invoke = { [weak self] in if let self { action(self) } }
        if let icon {
            button.isBordered = false
            button.symbolName = icon
            button.image = NSImage(systemSymbolName: icon, accessibilityDescription: title)
            button.imagePosition = .imageOnly
            button.toolTip = title
            button.setAccessibilityLabel(title)
        }
        (parent ?? self).addSubview(button)
        return button
    }

    private func refresh(changed: Bool = false, reveal: String? = nil) {
        let offset = list?.contentView.bounds.origin ?? .zero
        subviews.forEach { $0.removeFromSuperview() }
        renderedSize = bounds.size
        let w = bounds.width, h = bounds.height
        let tabs = MetalSegments(labels: AgentRole.allCases.map(\.title), trackingMode: .selectOne,
                                      target: self, action: #selector(changeRole(_:)))
        tabs.frame = NSRect(x: 0, y: 0, width: w - 152, height: 30)
        tabs.segmentDistribution = .fillEqually
        tabs.selectedSegment = AgentRole.allCases.firstIndex(of: draft.role) ?? 0
        tabs.setAccessibilityLabel("Role")
        addSubview(tabs)
        button(draft.previewing ? "Edit prompts" : "Preview prompt", .init(x: w - 146, y: 0, width: 146, height: 30)) {
            $0.draft.previewing.toggle()
            $0.refresh()
        }
        buildList(offset: offset, reveal: reveal)
        if draft.previewing { preview() }
        else if let prompt = draft.selected { editor(prompt) }
        else {
            label("Add a prompt to get started.", .init(x: 242, y: 56, width: 246, height: 20))
            button("New prompt", .init(x: 238, y: 80, width: 124, height: 30)) { $0.create() }
        }
        label("Prompts are joined in order, followed by standing instructions. Changes apply next turn.",
              .init(x: 2, y: h - 32, width: w - 132, height: 32))
        let menu = MetalPicker(frame: .init(x: w - 120, y: h - 37, width: 120, height: 30), pullsDown: true)
        menu.addItems(withTitles: ["Defaults", "Load saved defaults…", "Restore built-in prompts…"])
        menu.autoenablesItems = false
        menu.item(at: 1)?.isEnabled = savedDefaults != nil
        menu.target = self
        menu.action = #selector(replace(_:))
        addSubview(menu)
        MetalChrome.refresh(in: self)
        onSelection?(draft.role, draft.selectedID)
        if changed { onChange(draft.library) }
    }

    @objc private func changeRole(_ control: NSSegmentedControl) {
        guard AgentRole.allCases.indices.contains(control.selectedSegment) else { return }
        draft.choose(AgentRole.allCases[control.selectedSegment])
        refresh(reveal: draft.selectedID)
    }

    private func buildList(offset: NSPoint, reveal: String?) {
        let h = bounds.height
        label("Assigned to \(draft.role.rawValue)", .init(x: 4, y: 45, width: 187, height: 20), heading: true)
        button("Create and assign a new prompt", .init(x: 190, y: 41, width: 24, height: 24), icon: "plus") { $0.create() }
        button("New prompt", .init(x: 0, y: h - 77, width: 210, height: 30)) { $0.create() }
        let scroller = NSScrollView(frame: .init(x: 0, y: 70, width: 215, height: h - 152))
        scroller.hasVerticalScroller = true
        scroller.drawsBackground = false
        addSubview(scroller)
        list = scroller
        let rows = PromptRows()
        let assigned = draft.assigned, others = draft.others
        var y: CGFloat = 0
        var target: NSRect?
        func row(_ prompt: InstructionPrompt, position: Int?) {
            let id = prompt.id
            let active = id == draft.selectedID && !draft.previewing
            let frame = NSRect(x: 0, y: y, width: 199, height: 36)
            if id == reveal { target = frame }
            let background = PromptRows(frame: frame)
            rows.addSubview(background)
            background.selected = active
            let select = button(rowTitle(prompt, position: position),
                                .init(x: 5, y: 0, width: position == nil ? 167 : 143, height: 36), in: background) {
                $0.draft.select(id)
                $0.refresh(reveal: id)
            }
            select.alignment = .left
            select.isBordered = false
            select.font = .systemFont(ofSize: 12, weight: active ? .medium : .regular)
            select.cell?.wraps = true
            select.cell?.truncatesLastVisibleLine = true
            select.toolTip = prompt.name
            if active { selectedRow = select }
            if let position {
                for direction in [-1, 1] {
                    let up = direction < 0
                    let arrow = button("Move \(prompt.name) " + (up ? "earlier" : "later"),
                                       .init(x: up ? 150 : 174, y: 6, width: 24, height: 24), in: background,
                                       icon: up ? "chevron.up" : "chevron.down") {
                        $0.draft.move(id, by: direction)
                        $0.refresh(changed: true, reveal: id)
                    }
                    arrow.isEnabled = assigned.indices.contains(position + direction)
                }
            } else {
                button("Assign \(prompt.name) to \(draft.role.rawValue)",
                       .init(x: 173, y: 6, width: 24, height: 24), in: background, icon: "plus.circle") {
                    $0.draft.assignToCurrentRole(id)
                    $0.refresh(changed: true, reveal: id)
                }
            }
            y += 38
        }
        if assigned.isEmpty {
            label("No prompts assigned", .init(x: 5, y: 3, width: 190, height: 20), in: rows)
            y += 25
        }
        for (index, prompt) in assigned.enumerated() { row(prompt, position: index) }
        if !others.isEmpty {
            label("Other prompts", .init(x: 4, y: y + 9, width: 190, height: 20), heading: true, in: rows)
            y += 32
            for prompt in others { row(prompt, position: nil) }
        }
        rows.frame.size = NSSize(width: 199, height: y)
        scroller.documentView = rows
        rows.scroll(offset)
        if let target { rows.scrollToVisible(target) }
    }

    private func rowTitle(_ prompt: InstructionPrompt, position: Int?) -> String {
        (position.map { "\($0 + 1)   " } ?? "") + (prompt.name.isEmpty ? "Untitled" : prompt.name)
    }

    private func create(copying prompt: InstructionPrompt? = nil) {
        draft.create(copying: prompt)
        refresh(changed: true, reveal: draft.selectedID)
        nameField?.selectText(nil)
    }

    private func editor(_ prompt: InstructionPrompt) {
        let w = bounds.width, h = bounds.height
        let name = MetalField(frame: .init(x: 241, y: 42, width: w - 304, height: 25))
        name.font = .systemFont(ofSize: 13, weight: .medium)
        name.placeholderString = "Prompt name"
        name.setAccessibilityLabel("Prompt name")
        name.stringValue = prompt.name
        name.delegate = self
        addSubview(name)
        nameField = name
        button("Duplicate prompt", .init(x: w - 57, y: 42, width: 25, height: 25), icon: "plus.square.on.square") {
            $0.create(copying: $0.draft.selected)
        }
        button("Delete prompt", .init(x: w - 27, y: 42, width: 25, height: 25), icon: "trash") {
            $0.remove(prompt.id)
        }
        label("Use for", .init(x: 242, y: 76, width: 150, height: 18), heading: true)
        let roles = draft.library.roles(for: prompt.id)
        var x: CGFloat = 241
        for (index, role) in AgentRole.allCases.enumerated() {
            let check = MetalButton(checkboxWithTitle: role.title, target: self, action: #selector(toggleRole(_:)))
            check.controlSize = .small
            check.font = .systemFont(ofSize: 11)
            check.frame.size = NSSize(width: ceil((role.title as NSString).size(withAttributes: [.font: check.font!]).width) + 30, height: 22)
            check.frame.origin = NSPoint(x: x, y: 98)
            check.tag = index
            check.state = roles.contains(role) ? .on : .off
            x += check.frame.width + 4
            addSubview(check)
        }
        label("Instructions", .init(x: 242, y: 127, width: 150, height: 18), heading: true)
        textArea(prompt.text, y: 149, editable: true, title: "Instructions for \(prompt.name)")
        let hint = roles.count > 1 ? "Edits update all \(roles.count) selected roles." :
            roles.isEmpty ? "This prompt is saved in the library only." : "Check another role to share this prompt."
        label(hint, .init(x: 242, y: h - 70, width: w - 242, height: 25))
    }

    private func preview() {
        let w = bounds.width, h = bounds.height
        let text = draft.library.systemPrompt(for: draft.role, standingInstructions: standing)
        let title = "\(draft.role.title) system prompt"
        label(title, .init(x: 242, y: 48, width: w - 335, height: 20), heading: true)
        button("Copy", .init(x: w - 82, y: 40, width: 82, height: 30)) { editor in
            editor.pasteboard.clearContents()
            editor.pasteboard.setString(text, forType: .string)
        }.isEnabled = !text.isEmpty
        textArea(text.isEmpty ? "No custom system prompt." : text, y: 76, editable: false, title: title)
        label("Codex also receives the thread identity and tool instructions from Conductor.",
              .init(x: 242, y: h - 70, width: w - 242, height: 32))
    }

    private func textArea(_ text: String, y: CGFloat, editable: Bool, title: String) {
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = .init(x: 241, y: y, width: bounds.width - 243, height: bounds.height - y - 77)
        MetalChrome.editor(scroll)
        scroll.hasHorizontalScroller = false
        let input = scroll.documentView as! NSTextView
        input.drawsBackground = false
        input.textColor = Dialog.color(ink)
        input.insertionPointColor = Dialog.color(accent)
        input.isRichText = false
        input.isEditable = editable
        input.isSelectable = true
        input.allowsUndo = editable
        input.isAutomaticQuoteSubstitutionEnabled = false
        input.isAutomaticDashSubstitutionEnabled = false
        input.isAutomaticTextReplacementEnabled = false
        input.textContainerInset = .init(width: 7, height: 8)
        input.font = .systemFont(ofSize: 13)
        input.string = text
        input.setAccessibilityLabel(title)
        input.setSelectedRange(.init(location: 0, length: 0))
        if editable {
            instructions = input
            input.delegate = self
        }
        addSubview(scroll)
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let nameField, notification.object as? NSTextField === nameField, var prompt = draft.selected else { return }
        prompt.name = nameField.stringValue
        draft.update(prompt)
        selectedRow?.title = rowTitle(prompt, position: draft.assigned.firstIndex(of: prompt))
        selectedRow?.toolTip = prompt.name
        MetalChrome.refresh(in: self)
        instructions?.setAccessibilityLabel("Instructions for \(prompt.name)")
        onChange(draft.library)
    }

    func textDidChange(_ notification: Notification) {
        guard let instructions, notification.object as? NSTextView === instructions, var prompt = draft.selected else { return }
        prompt.text = instructions.string
        draft.update(prompt)
        onChange(draft.library)
    }

    @objc private func toggleRole(_ sender: NSButton) {
        guard let id = draft.selectedID else { return }
        draft.assign(id, to: AgentRole.allCases[sender.tag], enabled: sender.state == .on)
        refresh(changed: true, reveal: id)
    }

    private func remove(_ id: String) {
        let dialog = Dialog("Remove this prompt from the project?",
                            "This deletes the prompt for every role. To remove it from one role, uncheck that role instead.")
        guard dialog.show(["Delete prompt"], cautious: true, parent: window) == 0 else { return }
        draft.remove(id)
        refresh(changed: true, reveal: draft.selectedID)
    }

    @objc private func replace(_ sender: NSPopUpButton) {
        guard [1, 2].contains(sender.indexOfSelectedItem),
              let replacement = sender.indexOfSelectedItem == 1 ? savedDefaults : PromptLibrary.defaults else { return }
        let dialog = Dialog("Replace the project’s prompts and role assignments?",
                            "This replaces the whole prompt library. Cancel project settings to discard changes.")
        guard dialog.show(["Replace prompts"], cautious: true, parent: window) == 0 else { return }
        draft.replace(with: replacement)
        refresh(changed: true, reveal: draft.selectedID)
    }
}

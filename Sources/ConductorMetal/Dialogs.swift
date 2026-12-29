import AppKit
import ConductorCore

/// Simple AppKit forms shared by the Metal actions. Keep the decision buttons
/// outside the scrollable content, even for large schemas and small displays.
@MainActor final class Dialog {
    private final class Document: NSView {
        override var isFlipped: Bool { true }
    }

    private let body = Document()
    private let width: CGFloat = 490
    private var y: CGFloat = 0
    private weak var focus: NSView?
    private let alert = NSAlert()
    private var prepared = false

    init(_ title: String, _ detail: String = "") {
        alert.messageText = title
        alert.informativeText = detail
    }

    private func add(_ view: NSView, height: CGFloat) {
        view.frame = NSRect(x: 5, y: y + 4, width: width, height: height)
        body.addSubview(view)
        y += height + 9
    }

    func label(_ text: String) {
        guard !text.isEmpty else { return }
        let label = NSTextField(wrappingLabelWithString: text)
        label.isSelectable = true
        label.preferredMaxLayoutWidth = width
        add(label, height: ceil(label.cell!.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 10000)).height))
    }

    func field(_ name: String, _ text: String = "", secure: Bool = false) -> NSTextField {
        label(name)
        let input = secure ? NSSecureTextField() : NSTextField()
        input.stringValue = text
        input.placeholderString = name
        input.setAccessibilityLabel(name)
        add(input, height: 24)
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
        scroll.borderType = .bezelBorder
        scroll.hasHorizontalScroller = false
        add(scroll, height: height)
        let input = scroll.documentView as! NSTextView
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

    /// Returns the index in actions. Escape, window dismissal and the close
    /// button return nil. Sensitive prompts never bind Return to consent.
    func show(_ actions: [String] = [], close: String = "Cancel", cautious: Bool = false) -> Int? {
        // Reading NSAlert.buttons before adding any buttons installs an
        // implicit "OK", which would collide with the first real decision.
        if !prepared {
            prepared = true
            let buttons = actions.map { alert.addButton(withTitle: $0) }
            let cancel = alert.addButton(withTitle: actions.isEmpty ? "Close" : close)
            if cautious { buttons.first?.keyEquivalent = "" }
            cancel.keyEquivalent = "\u{1b}"
            if y > 0 {
                let maxHeight = max(220, (NSScreen.main?.visibleFrame.height ?? 800) - 335)
                body.frame.size = NSSize(width: width + 10, height: y)
                let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: width + 26, height: min(y, maxHeight)))
                scroll.drawsBackground = false
                scroll.hasVerticalScroller = y > maxHeight
                scroll.documentView = body
                alert.accessoryView = scroll
            }
            if let focus { alert.window.initialFirstResponder = focus }
        }
        let i = alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        return actions.indices.contains(i) ? i : nil
    }

    func confirm(_ action: String) -> Bool { show([action], cautious: true) == 0 }
}

/// Expose invisible direction changes and control characters in untrusted
/// review text. The response itself always comes from ConductorCore.
func reviewText(_ text: String) -> String {
    var result = ""
    for scalar in text.unicodeScalars {
        switch scalar.value {
        case 9, 10: result.unicodeScalars.append(scalar)
        case 0...31, 127...159, 0x061c, 0x200b...0x200f, 0x202a...0x202e, 0x2066...0x2069, 0xfeff:
            result += "\\u{\(String(scalar.value, radix: 16))}"
        default: result.unicodeScalars.append(scalar)
        }
    }
    return result
}

extension Desktop {
    func review(_ pending: PendingApproval, engine: ProjectEngine) {
        let request = pending.request
        let agent = view.snapshot.state.agents[pending.agentID]?.path ?? pending.agentID
        let dialog = Dialog("Review request", reviewText(agent))
        dialog.label(reviewText(request.title))
        var context = [String]()
        if let reason = request.params["reason"].string { context.append(reason) }
        if let message = request.params["message"].string { context.append(message) }
        if let network = request.params["networkApprovalContext"].object {
            dialog.label("This may cover multiple pending connections to the destination.")
            context.append(JSONValue.object(network).pretty)
        }
        if let command = request.command { context.append(command) }
        if let directory = request.params["cwd"].string ?? request.item["cwd"].string {
            context.append("Working directory\n" + directory)
        }
        if let root = request.params["grantRoot"].string { context.append("Requested access\n" + root) }
        for change in request.fileChanges {
            let destination = change.destination.map { " → " + $0 } ?? ""
            context.append("\(change.operation) \(change.path)\(destination)\n\(change.diff)")
        }
        context.append("Request \(request.id.compact)\n\(request.params.pretty)")
        // A write to stdin or a nested command can share the terminal's
        // parent item. Never substitute the parent command for this request.
        if request.kind == .files, request.item != .null { context.append("Item\n" + request.item.pretty) }
        dialog.text(reviewText(context.joined(separator: "\n\n")), height: 240)

        let options = request.options
        var labels = options.map { option in
            option.title + (option.detail.map { " — " + reviewText($0) } ?? "")
        }
        var submit: (() -> JSONValue?)?
        var submitTitle = "Submit answers"
        if !request.hasReviewContext {
            dialog.label("This request is incomplete or unsupported. You can decline or leave it pending.")
        } else if request.kind == .permissions {
            let toggles = request.capabilities.keys.sorted().map { ($0, dialog.check($0)) }
            let scope = dialog.picker(["This turn", "This session"])
            let strict = dialog.check("Auto-review every remaining command this turn")
            submitTitle = "Grant selected permissions"
            submit = {
                let names = Set(toggles.filter { $0.1.state == .on }.map { $0.0 })
                return request.permissionResponse(scope: scope.indexOfSelectedItem == 0 ? "turn" : "session",
                                                  including: names, strictAutoReview: strict.state == .on)
            }
        } else if let fields = request.fields {
            if let url = request.elicitationURL {
                dialog.label("Open this address only if you trust the destination.")
                dialog.text(reviewText(url.absoluteString), height: 72)
                submitTitle = "Open in browser"
            } else if request.kind == .elicitation {
                dialog.label("Keep passwords, tokens and payment details out of this form.")
                submitTitle = "Accept and submit"
            }
            let entries = fields.map { ($0.id, dialog.answer($0)) }
            submit = { request.formResponse(Dictionary(uniqueKeysWithValues: entries.map { ($0.0, $0.1()) })) }
        }
        if submit != nil { labels.append(submitTitle) }
        dialog.label("Decision")
        let decision = dialog.picker(["Choose a response…"] + labels)
        let actions = request.canAskAboutCommand ? ["Continue", "Ask about command…"] : ["Continue"]
        while let action = dialog.show(actions, close: "Later", cautious: true) {
            guard self.engine === engine, !view.loading else { return }
            if action == 1 {
                let filtered = pending.agentID == Agent.mainID && view.filtered
                let state = view.sideChat
                run { [self] in
                    let id = try await engine.askAboutCommand(pending, forUserOnly: filtered)
                    if state === view.sideChat { view.action?(.sideChat(.show(id))) }
                }
                return
            }
            let index = decision.indexOfSelectedItem - 1
            guard labels.indices.contains(index) else { NSSound.beep(); continue }
            let response: JSONValue
            var url: URL?
            if options.indices.contains(index) {
                let option = options[index]
                response = option.response
                if option.effect == .session || option.effect == .rule {
                    let warning = option.effect == .rule
                        ? "This saves a policy for future requests."
                        : "This allows matching requests for the rest of the session."
                    let confirm = Dialog(option.title, warning)
                    confirm.text(reviewText([agent, option.detail ?? request.command, response.pretty]
                        .compactMap { $0 }.joined(separator: "\n\n")))
                    guard confirm.confirm(option.effect == .rule ? "Save Rule" : "Allow for Session") else { continue }
                }
            } else {
                guard let result = submit?() else {
                    let error = request.kind == .permissions ? "Select permissions to grant." : "Check required answers and formats."
                    _ = Dialog(error).show()
                    continue
                }
                if request.kind == .permissions {
                    let confirm = Dialog("Grant access?", reviewText(agent))
                    confirm.text(reviewText(result.pretty))
                    guard confirm.confirm("Grant Access") else { continue }
                }
                response = result
                url = request.elicitationURL
            }
            run { [self] in
                guard self.engine === engine, await engine.snapshot().approvals.contains(pending),
                      self.engine === engine else { notify("This request has expired."); return }
                if let url, !NSWorkspace.shared.open(url) { throw ConductorError("Couldn’t open the browser.") }
                try await engine.respond(pending.id, result: response, lifetimeID: pending.lifetimeID)
            }
            return
        }
    }
}

private extension Dialog {
    func answer(_ field: Approval.Field) -> () -> JSONValue {
        label(reviewText(field.title) + (field.required ? " (required)" : " (optional)"))
        if let detail = field.detail { label(reviewText(detail)) }
        let choices = field.choices
        let initial = field.initialValue
        let titles = choices.enumerated().map { i, choice in
            let title = "\(i + 1). " + reviewText(choice.label)
            if let detail = choice.detail { label(title + " — " + reviewText(detail)) }
            else if title.count > 45 { label(title) }
            return title
        }
        if field.multiple {
            let checks = choices.enumerated().map { i, choice in
                check(titles[i], on: initial.array?.contains(choice.id) == true)
            }
            return {
                let values = choices.indices.filter { checks[$0].state == .on }.map { choices[$0].id }
                return values.isEmpty && !field.required ? .null : .array(values)
            }
        }
        let index = choices.firstIndex { $0.id == initial }
        let selection = choices.isEmpty ? nil : picker(["Choose…"] + titles, selected: (index ?? -1) + 1)
        let value = initial == .null || index != nil ? "" : initial.string ?? initial.compact
        if selection != nil && field.acceptsText { label("A typed answer overrides the selection.") }
        let input = field.acceptsText ? self.field(field.placeholder, value, secure: field.secure) : nil
        return {
            if let input, !input.stringValue.isEmpty { return .string(input.stringValue) }
            let i = (selection?.indexOfSelectedItem ?? 0) - 1
            return choices.indices.contains(i) ? choices[i].id : .null
        }
    }
}

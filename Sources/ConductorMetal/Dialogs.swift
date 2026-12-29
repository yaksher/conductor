import AppKit
import ConductorCore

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
    func review(_ pending: PendingApproval, engine: ProjectEngine, inline: MetalApprovalAction? = nil) {
        let state = view.chatState
        run { [self] in
            guard view.chatState === state, !state.responded.contains(pending.lifetimeID),
                  state.reviewing.insert(pending.lifetimeID).inserted else { return }
            view.refresh()
            defer { state.reviewing.remove(pending.lifetimeID); view.refresh() }
            try await reviewPending(pending, engine: engine, state: state, inline: inline)
        }
    }

    private func reviewPending(_ pending: PendingApproval, engine: ProjectEngine, state: MetalChat,
                               inline: MetalApprovalAction?) async throws {
        func current() -> Bool {
            self.engine === engine && view.chatState === state && !view.loading && view.canControl &&
                view.selected == pending.agentID && view.snapshot.approvals.contains(pending) &&
                activeAgents.contains { $0.id == pending.agentID } &&
                (inline == nil || (view.editable && view.snapshot.approvals.first { $0.agentID == view.selected } == pending))
        }
        func verify() async throws {
            guard current(), await engine.snapshot().approvals.contains(pending), current() else {
                throw ConductorError("This request is no longer available.")
            }
        }
        guard current() else { return }
        let request = pending.request
        let agent = view.snapshot.state.agents[pending.agentID]?.path ?? pending.agentID
        func ask(chooseModel: Bool) async throws -> Bool {
            guard request.canAskAboutCommand else { return false }
            var selection: ModelSelection?
            if chooseModel {
                let ask = Dialog("Ask about this command", icon: "bubble.left.and.text.bubble.right")
                let fields = ActionModelFields(ask, models: view.snapshot.models, fallback: "Project default")
                guard await ask.decision(["Ask subagent"], parent: window, close: "Back") == 0 else { return false }
                if fields.selection != .init() { selection = fields.selection }
            }
            let side = view.sideChat
            try await verify()
            let filtered = pending.agentID == Agent.mainID && view.filtered
            let id = try await engine.askAboutCommand(pending, selection: selection, forUserOnly: filtered)
            if current(), side === view.sideChat { view.action?(.sideChat(.show(id))) }
            return true
        }

        func confirmed(_ option: Approval.Option) async -> Bool {
            let warning: String
            let action: String
            switch option.effect {
            case .once, .decline: return true
            case .rule:
                warning = "This saves a policy for future requests."
                action = "Save Rule"
            case .session:
                warning = "This allows matching requests for the rest of the session."
                action = "Allow for Session"
            case .cancel:
                warning = "This cancels the request and may stop the current turn."
                action = option.title
            }
            let confirm = Dialog(option.title, warning, icon: request.reviewIcon)
            confirm.label(reviewText(agent))
            if let scope = option.detail { confirm.code(scope) }
            if let destination = request.reviewDestination { confirm.code(destination) }
            confirm.code(option.response.pretty)
            return await confirm.decision([action], parent: window, close: "Back") == 0
        }

        func send(_ response: JSONValue, url: URL? = nil) async throws {
            try await verify()
            if let url, !NSWorkspace.shared.open(url) { throw ConductorError("Couldn’t open the browser.") }
            try await engine.respond(pending.id, result: response, lifetimeID: pending.lifetimeID)
            state.responded.insert(pending.lifetimeID)
        }

        if let inline {
            switch inline {
            case .ask(let chooseModel): _ = try await ask(chooseModel: chooseModel)
            case .respond(let option):
                guard request.options.contains(option), await confirmed(option) else { return }
                try await send(option.response)
            }
            return
        }
        let dialog = Dialog(reviewText(request.title), reviewText(agent), icon: request.reviewIcon, width: 560)
        dialog.reviewDetails(request)

        let options = request.options
        var labels = options.map { option in
            option.title + (option.detail.map { " — " + reviewText($0) } ?? "")
        }
        var submit: (() -> JSONValue?)?
        var invalidField: (() -> String?)?
        var submitTitle = "Submit answers"
        if !request.hasReviewContext {
            dialog.label(request.params["mode"] == "openai/userVerification"
                ? "Complete device verification in a supported Codex client."
                : "This request is incomplete or unsupported. You can decline or leave it pending.")
        } else if request.kind == .permissions {
            dialog.section("Choose permissions to grant", icon: "lock.shield")
            let toggles = request.capabilities.keys.sorted().map { key in
                let check = dialog.check(key == "network" ? "Network access" : "File access")
                if let value = request.capabilities[key], key == "fileSystem" {
                    dialog.code(value.pretty)
                }
                return (key, check)
            }
            dialog.label("Duration")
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
            invalidField = {
                for (field, entry) in zip(fields, entries) where !field.accepts(entry.1()) {
                    return "Check the answer and format for “" + reviewText(field.title) + "”."
                }
                return nil
            }
            submit = { request.formResponse(Dictionary(uniqueKeysWithValues: entries.map { ($0.0, $0.1()) })) }
        }
        if submit != nil { labels.append(submitTitle) }
        dialog.section("Decision", icon: "checkmark.circle")
        let decision = dialog.picker(["Choose a response…"] + labels)
        decision.setAccessibilityLabel("Decision")
        dialog.validate = { action in
            guard action == 0 else { return nil }
            let index = decision.indexOfSelectedItem - 1
            guard labels.indices.contains(index) else { return "Choose a response to continue." }
            if !options.indices.contains(index) {
                if let message = invalidField?() { return message }
                if submit?() == nil { return request.kind == .permissions
                    ? "Select permissions to grant." : "Check required answers and formats." }
            }
            return nil
        }
        let chat = view.snapshot.sideChats.first { $0.approvalID == pending.lifetimeID }
        var actions = ["Continue"]
        if request.canAskAboutCommand {
            actions.append(chat == nil ? "Ask subagent" : "Open side chat")
            if chat == nil && !view.snapshot.models.isEmpty { actions.append("Choose model…") }
            dialog.label(chat?.isRunning == true ? "Review in progress…" :
                "Ask about purpose and risks without running or approving this command.")
        }
        while current(), let action = await dialog.decision(actions, parent: window) {
            guard current() else { throw ConductorError("This request has expired.") }
            if action != 0 {
                if try await ask(chooseModel: action == 2) { return }
                continue
            }
            let index = decision.indexOfSelectedItem - 1
            guard labels.indices.contains(index) else { continue }
            let response: JSONValue
            var url: URL?
            if options.indices.contains(index) {
                let option = options[index]
                response = option.response
                guard await confirmed(option) else { continue }
            } else {
                guard let result = submit?() else { continue }
                if request.kind == .permissions {
                    let confirm = Dialog("Grant access?", reviewText(agent))
                    confirm.text(reviewText(result.pretty))
                    guard await confirm.decision(["Grant Access"], parent: window, close: "Back") == 0 else { continue }
                }
                response = result
                url = request.elicitationURL
            }
            try await send(response, url: url)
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

extension Approval {
    var reviewIcon: String {
        switch kind {
        case .command, .legacyCommand: return params["networkApprovalContext"] == .null ? "terminal" : "globe"
        case .files, .legacyPatch: return "doc.badge.plus"
        case .permissions: return "lock.shield"
        case .question: return "questionmark.bubble"
        case .elicitation: return "puzzlepiece.extension"
        }
    }

    // Keep the reviewed payload separate from the parent terminal item.
    var reviewDestination: String? {
        let network = params["networkApprovalContext"]
        if network != .null {
            guard let host = network["host"].string, let transport = network["protocol"].string else { return nil }
            return reviewText(transport + " • " + host)
        }
        return command.map(reviewText)
    }
}

@MainActor private final class RequestDetailsButton: MetalButton {
    var request: Approval?

    @objc func showDetails() {
        guard let request, let window else { return }
        let details = Dialog("Request details", reviewText(request.id.compact), icon: "doc.text", width: 560)
        details.section("Parameters")
        details.text(reviewText(request.params.pretty), height: 290)
        if request.kind == .files, request.item != .null {
            details.section("File change item")
            details.text(reviewText(request.item.pretty))
        }
        details.present(parent: window) { _ in }
    }
}

private extension Dialog {
    func decision(_ actions: [String], parent: NSWindow, close: String = "Later") async -> Int? {
        await withCheckedContinuation { continuation in
            present(actions, close: close, cautious: true, parent: parent) { continuation.resume(returning: $0) }
        }
    }

    func code(_ value: String, diff: Bool = false) {
        let rendered = reviewText(value)
        let rows = rendered.split(separator: "\n", omittingEmptySubsequences: false)
        let lines = rows.reduce(0) { $0 + max(1, ($1.utf16.count + 69) / 70) }
        let input = text(rendered, height: min(240, CGFloat(lines) * 16 + 24))
        guard diff, rendered.utf8.count <= 16384 else { return }
        var offset = 0
        for row in rows {
            let length = row.utf16.count
            let tint: NSColor?
            switch row.first {
            case "+": tint = .systemGreen
            case "-": tint = .systemRed
            case "@": tint = .secondaryLabelColor
            default: tint = nil
            }
            if let tint {
                input.textStorage?.addAttribute(.foregroundColor, value: tint,
                                                range: NSRange(location: offset, length: length))
            }
            offset += length + 1
        }
    }

    func reviewDetails(_ request: Approval) {
        let params = request.params
        if let reason = params["reason"].string { label(reviewText(reason)) }
        if let message = params["message"].string { label(reviewText(message)) }
        if let destination = request.reviewDestination { code(destination) }
        if params["networkApprovalContext"] != .null {
            label("This decision can cover multiple pending connections to this destination.")
        }
        if params["kind"] == "humanCommand" { label("A person must review this action each time.") }
        if let extra = params["additionalPermissions"].object?.filter({ $0.value != .null }), !extra.isEmpty {
            section("Additional access", icon: "lock")
            code(JSONValue.object(extra).pretty)
        }
        if let root = params["grantRoot"].string {
            section("Requested write access")
            code(root)
        }
        for change in request.fileChanges {
            let destination = change.destination.map { " → " + $0 } ?? ""
            label(reviewText(change.operation.capitalized + "  " + change.path + destination))
            code(change.diff, diff: true)
        }
        if let cwd = params["cwd"].string ?? request.item["cwd"].string { label("In " + reviewText(cwd)) }
        if let environment = params["environmentId"].string { label("Environment • " + reviewText(environment)) }
        let details = RequestDetailsButton(title: "View full request…", target: nil, action: nil)
        details.request = request
        details.target = details
        details.action = #selector(RequestDetailsButton.showDetails)
        details.isBordered = false
        details.alignment = .left
        custom(details, height: 24)
    }
}

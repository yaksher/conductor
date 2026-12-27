import AppKit
import SwiftUI
import ConductorCore

/// Each RPC gets its own form state. Nothing is approved on appear, timeout
/// or dismissal. The host owns the request lifetime.
public struct ApprovalCard: View {
    private let approval: Approval
    private let chat: SideChat?
    private let models: [ModelOption]
    private let ask: ((ModelSelection?) -> Void)?
    private let respond: (JSONValue) -> Void

    public init(approval: Approval, chat: SideChat? = nil, ask: (() -> Void)? = nil,
                respond: @escaping (JSONValue) -> Void) {
        self.approval = approval
        self.chat = chat
        self.models = []
        self.ask = ask.map { action in { _ in action() } }
        self.respond = respond
    }

    public init(approval: Approval, chat: SideChat?, models: [ModelOption],
                askWithModel: @escaping (ModelSelection?) -> Void, respond: @escaping (JSONValue) -> Void) {
        self.approval = approval
        self.chat = chat
        self.models = models
        self.ask = askWithModel
        self.respond = respond
    }

    public var body: some View {
        RequestPanel(request: approval, chat: chat, models: models, ask: ask, respond: respond)
            .id(approval.id)
            .id(approval.turnID)
            .id(approval.threadID)
    }
}

private struct CommandReviewPicker: View {
    let models: [ModelOption]
    let ask: (ModelSelection?) -> Void
    @State private var presented = false
    @State private var selection = ModelSelection()

    var body: some View {
        Button {
            selection = .init()
            presented = true
        } label: {
            Label("Choose review model and effort", systemImage: "chevron.down").labelStyle(.iconOnly)
        }
        .help("Choose a model and reasoning effort before asking about this command.")
        .popover(isPresented: $presented) {
            VStack(alignment: .leading, spacing: 14) {
                Text("Ask about this command").font(.headline)
                ModelFields(models: models, selection: $selection, fallback: "Project default")
                HStack {
                    Spacer()
                    Button("Cancel") { presented = false }
                    Button("Ask subagent") {
                        presented = false
                        ask(selection == .init() ? nil : selection)
                    }.buttonStyle(.borderedProminent)
                }
            }
            .padding(16).frame(width: 410)
        }
    }
}

private struct RequestPanel: View {
    let request: Approval
    let chat: SideChat?
    let models: [ModelOption]
    let ask: ((ModelSelection?) -> Void)?
    let respond: (JSONValue) -> Void
    let fields: [Approval.Field]?
    @State private var values: [String: JSONValue]
    @State private var permissions: Set<String> = []
    @State private var scope = "turn"
    @State private var strictAutoReview = false
    @State private var confirmation: Approval.Option?
    @State private var sent = false
    @State private var browserError = false
    @State private var reviewHeight: CGFloat = 72

    init(request: Approval, chat: SideChat?, models: [ModelOption], ask: ((ModelSelection?) -> Void)?,
         respond: @escaping (JSONValue) -> Void) {
        self.request = request
        self.chat = chat
        self.models = models
        self.ask = ask
        self.respond = respond
        let fields = request.fields
        self.fields = fields
        _values = State(initialValue: Dictionary(uniqueKeysWithValues: (fields ?? []).compactMap { field in
            let value = field.initialValue
            return value == .null ? nil : (field.id, value)
        }))
    }

    private var icon: String {
        switch request.kind {
        case .command, .legacyCommand: return request.params["networkApprovalContext"] == .null ? "terminal" : "globe"
        case .files, .legacyPatch: return "doc.badge.plus"
        case .permissions: return "lock.shield"
        case .question: return "questionmark.bubble"
        case .elicitation: return "puzzlepiece.extension"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: icon)
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
                Text(verbatim: reviewText(request.title))
                    .font(.system(size: 14, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                    .lineLimit(3)
                Spacer(minLength: 0)
                if let ask, request.canAskAboutCommand, confirmation == nil {
                    if chat?.isRunning == true { ProgressView().controlSize(.small) }
                    Button { ask(nil) } label: {
                        Label(chat == nil ? "Ask subagent" : "Open side chat", systemImage: "bubble.left.and.text.bubble.right")
                    }
                    .help("Ask about this command, its purpose and risks without running or approving it.")
                    if chat == nil, !models.isEmpty {
                        CommandReviewPicker(models: models, ask: ask)
                    }
                }
                if sent { ProgressView().controlSize(.small) }
            }

            // Keep the same subtree as disclosures expand so focus, scroll
            // position and form state survive the transition into scrolling.
            OverflowScrollView {
                review.padding(.trailing, 8)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { reviewHeight = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(310, ceil(reviewHeight)))
            Divider()
            if let confirmation {
                HStack {
                    Button("Back") { self.confirmation = nil }
                    Spacer()
                    Button(confirmation.effect == .rule ? "Save rule" : "Allow for session") {
                        submit(confirmation.response)
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else {
                DecisionFlow { decisions(request.options) }
            }
        }
        .padding(15)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14))
        .overlay { RoundedRectangle(cornerRadius: 14).stroke(.quaternary, lineWidth: 1) }
        .disabled(sent)
    }

    private var review: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let option = confirmation {
                Text(verbatim: option.title).fontWeight(.semibold)
                if let detail = option.detail ?? request.params["networkApprovalContext"]["host"].string ?? request.command {
                    ReviewCode(detail)
                }
                if option.effect == .rule {
                    Text("Codex will remember this policy for future requests. Review its full scope before saving.")
                } else {
                    Text("This also permits matching requests for the rest of this session.")
                }
            } else {
                if let reason = request.params["reason"].string, !reason.isEmpty {
                    Text(verbatim: reviewText(reason)).textSelection(.enabled)
                }
                switch request.kind {
                case .command, .legacyCommand: commandReview
                case .files, .legacyPatch: fileReview
                case .permissions: permissionReview
                case .elicitation, .question: formReview
                }
                if let cwd = request.params["cwd"].string ?? request.item["cwd"].string {
                    Text(verbatim: "In " + reviewText(cwd))
                        .font(.callout.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                }
                if let environment = request.params["environmentId"].string {
                    Text(verbatim: "Environment • " + reviewText(environment))
                        .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(3)
    }

    @ViewBuilder private var commandReview: some View {
        let params = request.params
        let network = params["networkApprovalContext"]
        if let host = network["host"].string, let transport = network["protocol"].string {
            ReviewCode("\(transport) • \(host)")
            Text("This decision can cover multiple pending connections to this destination.")
                .font(.callout).foregroundStyle(.secondary)
        } else if let command = request.command {
            ReviewCode(command)
        }
        if params["kind"] == "humanCommand" {
            Label("A person must review this action each time.", systemImage: "person.crop.circle")
                .font(.callout).foregroundStyle(.secondary)
        }
        if let extra = params["additionalPermissions"].object?.filter({ $0.value != .null }), !extra.isEmpty {
            Text("Additional access").font(.callout.bold())
            ReviewCode(JSONValue.object(extra).pretty)
        }
        if !request.hasReviewContext {
            unsupported("Codex didn’t include a complete command or destination. Decline this request and ask for the details.")
        }
    }

    @ViewBuilder private var fileReview: some View {
        let changes = request.fileChanges
        if changes.isEmpty {
            unsupported("The patch is unavailable. Decline this request and ask for a new patch.")
        }
        if let root = request.params["grantRoot"].string {
            Text("Requested write access").font(.callout.bold())
            ReviewCode(root)
        }
        ForEach(changes) { change in
            FileChangeView(change: change, showByDefault: changes.count == 1 && change.diff.utf8.count <= 4096)
        }
    }

    @ViewBuilder private var permissionReview: some View {
        let capabilities = request.capabilities
        if capabilities.isEmpty {
            unsupported("Conductor can’t grant this permission.")
        } else {
            Text("Choose which permissions to grant.").foregroundStyle(.secondary)
            ForEach(capabilities.keys.sorted(), id: \.self) { key in
                Toggle(key == "network" ? "Network access" : "File access", isOn: Binding(
                    get: { permissions.contains(key) },
                    set: { if $0 { permissions.insert(key) } else { permissions.remove(key) } }
                ))
                if key == "fileSystem", let detail = capabilities[key] {
                    ReviewCode(fileAccessSummary(detail))
                }
            }
            Picker("Duration", selection: $scope) {
                Text("This turn").tag("turn")
                Text("This session").tag("session")
            }
            .pickerStyle(.segmented)
            .fixedSize()
            Toggle("Auto-review every remaining command this turn", isOn: $strictAutoReview)
        }
    }

    @ViewBuilder private var formReview: some View {
        if let message = request.params["message"].string {
            Text(verbatim: reviewText(message)).textSelection(.enabled)
        }
        if let fields {
            if let url = request.elicitationURL {
                Label(reviewText(url.host ?? url.absoluteString), systemImage: "safari")
                    .font(.body.weight(.semibold))
                DisclosureGroup("Show full address") { ReviewCode(url.absoluteString) }
                Text("Continue in your browser only if you trust this destination.")
                    .font(.callout).foregroundStyle(.secondary)
                if browserError { unsupported("Couldn’t open this link in your browser.") }
            } else {
                if request.kind == .elicitation, fields.contains(where: { $0.acceptsText }) {
                    Text("Keep passwords, access tokens and payment details out of this form.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                ForEach(fields) { field in
                    FormEntry(field: field, value: Binding(
                        get: { values[field.id] ?? .null },
                        set: {
                            if $0 == .null { values.removeValue(forKey: field.id) }
                            else { values[field.id] = $0 }
                        }
                    ))
                }
            }
        } else if request.params["mode"] == "openai/userVerification" {
            unsupported("This service requires device verification. Complete the action in a supported Codex client.")
        } else {
            unsupported("Conductor can’t display all fields in this request.")
        }
    }

    private func unsupported(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle")
            .foregroundStyle(.secondary).font(.callout)
    }

    @ViewBuilder private func decisions(_ options: [Approval.Option]) -> some View {
        if request.kind == .permissions, !request.capabilities.isEmpty {
            let result = request.permissionResponse(scope: scope, including: permissions, strictAutoReview: strictAutoReview)
            Button(scope == "turn" ? "Grant for turn" : "Grant for session") {
                if let result { submit(result) }
            }
            .buttonStyle(.borderedProminent)
            .disabled(result == nil)
        } else if fields != nil {
            let result = request.formResponse(values)
            Button(request.elicitationURL != nil ? "Open in browser" : (request.kind == .question ? "Submit" : "Accept")) {
                guard let result else { return }
                if let url = request.elicitationURL, !NSWorkspace.shared.open(url) {
                    browserError = true
                    return
                }
                submit(result)
            }
            .buttonStyle(.borderedProminent)
            .disabled(result == nil)
        }
        ForEach(options) { option in
            switch option.effect {
            case .once:
                Button(option.title) { submit(option.response) }.buttonStyle(.borderedProminent)
            case .session, .rule:
                if let prefix = option.commandPrefix {
                    VStack(alignment: .leading, spacing: 6) {
                        ReviewCode(prefix)
                            .fixedSize(horizontal: false, vertical: true)
                        Button(option.title + "…") { confirmation = option }
                            .accessibilityValue(Text(verbatim: reviewText(prefix)))
                    }
                    .padding(8)
                    .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary) }
                    .accessibilityElement(children: .contain)
                    .layoutValue(key: DecisionFullRow.self, value: true)
                } else {
                    Button(option.title + "…") { confirmation = option }
                }
            case .decline, .cancel:
                Button(option.title) { submit(option.response) }
            }
        }
    }

    private func submit(_ result: JSONValue) {
        guard !sent else { return }
        sent = true
        values.removeAll()
        respond(result)
    }
}

private struct DecisionFullRow: LayoutValueKey {
    static let defaultValue = false
}

/// Keep the server's decision order when action labels wrap on narrow windows.
private struct DecisionFlow: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        positions(proposal.width ?? .infinity, subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let placements = positions(bounds.width, subviews).placements
        for (view, placement) in zip(subviews, placements) {
            let point = placement.origin
            view.place(at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y),
                       anchor: .topLeading, proposal: placement.proposal)
        }
    }

    private typealias Placement = (origin: CGPoint, proposal: ProposedViewSize)

    private func positions(_ width: CGFloat, _ subviews: Subviews) -> (size: CGSize, placements: [Placement]) {
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0, usedWidth: CGFloat = 0
        var placements: [Placement] = []
        var previousFilledRow = false
        for view in subviews {
            let fillsRow = view[DecisionFullRow.self]
            let proposal = fillsRow && width.isFinite ? ProposedViewSize(width: width, height: nil) : .unspecified
            let size = view.sizeThatFits(proposal)
            if x > 0, previousFilledRow || fillsRow || x + size.width > width {
                y += row + 7
                row = 0
                x = 0
            }
            placements.append((CGPoint(x: x, y: y), proposal))
            row = max(row, size.height)
            usedWidth = max(usedWidth, x + size.width)
            x += size.width + 8
            previousFilledRow = fillsRow
        }
        return (CGSize(width: usedWidth, height: y + row), placements)
    }
}

/// Quote each path separately, including newlines. Never omit a deny entry
/// from a visible scope when presenting the grant to the user.
private func fileAccessSummary(_ request: JSONValue) -> String {
    var lines = ["read", "write"].flatMap { key in
        (request[key].array ?? []).map { key.capitalized + "  " + $0.compact }
    }
    for entry in request["entries"].array ?? [] {
        let resource = entry["path"]
        let access = entry["access"].string?.capitalized ?? ""
        switch resource["type"] {
        case "path": lines.append(access + "  " + resource["path"].compact)
        case "glob_pattern": lines.append(access + " matching  " + resource["pattern"].compact)
        case "special": lines.append(access + "  " + resource["value"].compact)
        default: return request.pretty
        }
    }
    if let depth = request["globScanMaxDepth"].int { lines.append("Glob depth  \(depth)") }
    return lines.joined(separator: "\n")
}

private struct FormEntry: View {
    let field: Approval.Field
    @Binding var value: JSONValue
    @State private var typing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(verbatim: reviewText(field.title))
                    .fontWeight(.medium).fixedSize(horizontal: false, vertical: true)
                if !field.required {
                    Text("Optional").foregroundStyle(.secondary).font(.caption)
                }
            }
            if let detail = field.detail, !detail.isEmpty {
                Text(verbatim: reviewText(detail)).foregroundStyle(.secondary).font(.callout)
            }
            ForEach(field.choices) { choice in
                let selected = field.multiple ? value.array?.contains(choice.id) == true : !typing && choice.id == value
                Button {
                    typing = false
                    if field.multiple {
                        var entries = value.array ?? []
                        if selected { entries.removeAll { $0 == choice.id } }
                        else { entries.append(choice.id) }
                        value = entries.isEmpty && !field.required ? .null : .array(entries)
                    } else {
                        value = selected && !field.required ? .null : choice.id
                    }
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Image(systemName: field.multiple
                              ? (selected ? "checkmark.square.fill" : "square")
                              : (selected ? "largecircle.fill.circle" : "circle"))
                            .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: reviewText(choice.label))
                            if let detail = choice.detail, !detail.isEmpty {
                                Text(verbatim: reviewText(detail))
                                    .foregroundStyle(.secondary)
                                    .font(.callout)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(7)
                    .background(selected ? Color.accentColor.opacity(0.09) : Color.secondary.opacity(0.06),
                                in: RoundedRectangle(cornerRadius: 7))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            if field.acceptsText {
                if field.secure {
                    SecureField(field.placeholder, text: input).privacySensitive()
                } else {
                    TextField(field.placeholder, text: input)
                }
            }
            if value != .null && !field.accepts(value) {
                Text("Check the format and allowed range.").font(.caption).foregroundStyle(.orange)
            }
        }
        .padding(.vertical, 3)
    }

    private var input: Binding<String> {
        Binding {
            if !typing, field.choices.contains(where: { $0.id == value }) { return "" }
            return value.string ?? (value == .null ? "" : value.compact)
        } set: { text in
            typing = true
            value = text.isEmpty ? .null : .string(text)
        }
    }
}

private struct FileChangeView: View {
    let change: Approval.FileChange
    @State private var expanded: Bool

    init(change: Approval.FileChange, showByDefault: Bool) {
        self.change = change
        _expanded = State(initialValue: showByDefault)
    }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            if expanded {
                ReviewCode(change.diff, isDiff: change.operation == "update")
            }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: change.operation.capitalized)
                    .foregroundStyle(change.operation == "delete" ? Color.red : Color.secondary).font(.caption)
                Text(verbatim: reviewText(change.path))
                    .font(.callout.monospaced())
                if let path = change.destination {
                    Text(verbatim: "→ " + reviewText(path)).font(.callout.monospaced())
                }
            }
        }
    }
}

private struct ReviewCode: View {
    let content: Text

    init(_ source: String, isDiff: Bool = false) {
        let text = reviewText(source)
        guard isDiff, source.utf8.count <= 16 * 1024 else {
            content = Text(verbatim: text)
            return
        }
        var diff = AttributedString()
        typealias Ink = AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute
        for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            var span = AttributedString((index == 0 ? "" : "\n") + line)
            switch line.first {
            case "+": span[Ink.self] = Color(nsColor: .systemGreen)
            case "-": span[Ink.self] = Color(nsColor: .systemRed)
            case "@": span[Ink.self] = Color.secondary
            default: break
            }
            diff += span
        }
        content = Text(diff)
    }

    var body: some View {
        content
            .font(.system(size: 12, design: .monospaced))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(9)
            .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// Render terminal controls and invisible direction changes literally in the
/// preview. No transformation is applied to the value sent to Codex.
func reviewText(_ text: String) -> String {
    var result = ""
    result.reserveCapacity(text.utf8.count)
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

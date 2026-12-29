import AppKit
import ConductorCore

enum MetalApprovalAction: Hashable {
    case ask(chooseModel: Bool)
    case respond(Approval.Option)
}

/// Cache the escaped, bounded preview across frames. An action references this
/// exact card so an old hit cannot operate on a replacement request.
@MainActor final class MetalApprovalCard {
    let pending: PendingApproval
    let explanation: String
    let summary: String
    let options: [Approval.Option]
    let needsDetails: Bool
    let detailTitle: String
    var actions = Set<MetalApprovalAction>()

    init(_ pending: PendingApproval) {
        self.pending = pending
        let request = pending.request
        let params = request.params
        options = request.options
        var parts = [String]()
        var expanded = !request.hasReviewContext
        var title = "Details"
        let reason = [params["reason"].string, params["message"].string]
            .compactMap { $0 }.filter { !$0.isEmpty }.map(reviewText).joined(separator: "\n")
        explanation = String(reason.prefix(500))
        if explanation != reason { expanded = true }
        switch request.kind {
        case .command, .legacyCommand:
            if let destination = request.reviewDestination { parts.append(destination) }
            if params["networkApprovalContext"] != .null {
                parts.append("May cover multiple pending connections to this destination.")
            }
            if params["kind"] == "humanCommand" { parts.append("A person must review this action each time.") }
            if let extra = params["additionalPermissions"].object?.filter({ $0.value != .null }), !extra.isEmpty {
                parts.append("Additional access • " + reviewText(JSONValue.object(extra).compact))
            }
        case .files, .legacyPatch:
            if let root = params["grantRoot"].string { parts.append("Write access • " + reviewText(root)) }
            let changes = request.fileChanges
            for change in changes.prefix(3) {
                let destination = change.destination.map { " → " + $0 } ?? ""
                parts.append(reviewText(change.operation.capitalized + "  " + change.path + destination))
                if changes.count == 1 { parts.append(reviewText(change.diff)) }
            }
            if changes.count > 1 {
                parts.append("Review all \(changes.count) changes before allowing.")
                expanded = true
            }
            title = "View patch"
        case .permissions:
            title = "Choose access"
            parts.append(request.capabilities.keys.sorted().map { $0 == "network" ? "Network access" : "File access" }
                .joined(separator: "  ·  "))
        case .question, .elicitation:
            if let url = request.elicitationURL {
                title = "Review link"
                parts.append(reviewText(url.absoluteString))
            } else if let fields = request.fields {
                title = request.kind == .question ? "Answer" : "Review form"
                parts.append(contentsOf: fields.prefix(3).map { reviewText($0.title) })
                if fields.count > 3 { parts.append("and \(fields.count - 3) more…") }
            }
        }
        if !request.hasReviewContext {
            parts.insert("Incomplete or unsupported request. Only refusal is available.", at: 0)
        }
        if let cwd = params["cwd"].string ?? request.item["cwd"].string { parts.append("In " + reviewText(cwd)) }
        if let environment = params["environmentId"].string { parts.append("Environment • " + reviewText(environment)) }
        for option in options where option.effect == .rule {
            if let scope = option.detail { parts.append(option.title + " • " + reviewText(scope)) }
        }
        let text = parts.filter { !$0.isEmpty }.joined(separator: "\n")
        let bounded = String(text.prefix(1200))
        needsDetails = expanded || bounded != text
        summary = bounded
        detailTitle = title
    }

    func decisions(fullyVisible: Bool) -> [Approval.Option] {
        options.filter { option in
            switch option.effect {
            case .decline, .cancel: return true
            case .once, .rule, .session: return fullyVisible && !needsDetails
            }
        }
    }
}

extension Surface {
    /// Keep the entire action row in view. When the command or diff would
    /// clip, consent is only available after opening the complete review.
    func drawApproval(_ card: MetalApprovalCard, x: CGFloat, bottom: CGFloat,
                      width: CGFloat, available: CGFloat) -> CGFloat {
        let pending = card.pending
        let request = pending.request
        let busy = chatState.reviewing.contains(pending.lifetimeID) || chatState.responded.contains(pending.lifetimeID)
        let enabled = editable && !busy && !inspectorOverlay
        card.actions.removeAll(keepingCapacity: true)
        let review: Action? = enabled ? .chat(.review(pending)) : nil
        func action(_ choice: MetalApprovalAction) -> Action? {
            guard enabled else { return nil }
            card.actions.insert(choice)
            return .chat(.approval(card, choice))
        }
        let title = reviewText(request.title)
        if available < 126 || width < 265 {
            button(Rect(x: x, y: bottom - 34, width: width, height: 34), review,
                   "Review  ·  " + title, request.reviewIcon, fill: backplate, tint: accent)
            return 34
        }
        let contentWidth = width - 48
        let measured = canvas.label(card.summary, 0, 0, contentWidth, 13, measure: true,
                                    style: .literal).height
        let reasonHeight = canvas.label(card.explanation, 0, 0, width - 28, 13, wrap: true, measure: true).height
        let reasonSpace = reasonHeight == 0 ? 0 : min(reasonHeight + 8, 64, available - 126)
        let bodyHeight = min(max(20, measured), min(200, available - 106 - reasonSpace))
        let complete = measured <= bodyHeight && (reasonHeight == 0 || reasonHeight + 8 <= reasonSpace) && !card.needsDetails
        let height = bodyHeight + reasonSpace + 106
        let r = Rect(x: x, y: bottom - height, width: width, height: height)
        canvas.box(r, line, 14)
        canvas.box(r.insetBy(dx: 1, dy: 1), backplate, 13)
        let left = x + 14
        let right = r.maxX - 14
        var end = right
        let top = r.minY + 9
        if busy {
            end -= 78
            canvas.label("Reviewing…", end, top + 6, 78, 12, muted)
        } else if request.canAskAboutCommand {
            let chat = snapshot.sideChats.first { $0.approvalID == pending.lifetimeID }
            if chat == nil && !snapshot.models.isEmpty {
                end -= 28
                button(Rect(x: end, y: top, width: 28, height: 28), action(.ask(chooseModel: true)),
                       "", "chevron.down", tint: muted)
            }
            let name = chat == nil ? "Ask subagent" : "Open side chat"
            let askWidth: CGFloat = width < 420 ? 30 : 136
            end -= askWidth
            button(Rect(x: end, y: top, width: askWidth, height: 28), action(.ask(chooseModel: false)),
                   askWidth > 30 ? name : "", chat?.isRunning == true ? "ellipsis.bubble" : "bubble.left.and.bubble.right",
                   tint: accent)
        }
        badge(request.reviewIcon, left, top + 6, 16, accent)
        canvas.label(title, left + 24, top + 5, end - left - 29, 14, ink, bold: true)

        let clip = canvas.clip
        if reasonSpace > 8 {
            let reason = Rect(x: left, y: top + 36, width: width - 28, height: reasonSpace - 8)
            canvas.clip = clip.intersection(reason)
            canvas.label(card.explanation, left, reason.minY, reason.width, 13, muted, wrap: true)
            canvas.clip = clip
        }
        let box = Rect(x: left, y: top + 36 + reasonSpace, width: width - 28, height: bodyHeight + 12)
        canvas.box(box, line, 8)
        canvas.clip = clip.intersection(box.insetBy(dx: 10, dy: 6))
        canvas.label(card.summary, left + 10, box.minY + 6, contentWidth, 13, ink, style: .literal)
        canvas.clip = clip

        let y = bottom - 40
        let more = complete ? card.detailTitle : "Review full request"
        let detailWidth = min(width * 0.52, canvas.label(more, 0, 0, 240, 13, measure: true).width + 42)
        button(Rect(x: right - detailWidth, y: y, width: detailWidth, height: 29), review,
               more, "chevron.right", fill: complete ? nil : line, tint: accent)
        var next = left
        for option in card.decisions(fullyVisible: complete) {
            let confirm = option.effect == .rule || option.effect == .session || option.effect == .cancel
            let name = option.title + (confirm ? "…" : "")
            let size = canvas.label(name, 0, 0, 300, 13, measure: true).width + 23
            guard next + size <= right - detailWidth - 6 else { continue }
            let primary = option.effect == .once && enabled
            button(Rect(x: next, y: y, width: size, height: 29), action(.respond(option)),
                   name, fill: primary ? accent : line, tint: primary ? dark : enabled ? ink : muted)
            next += size + 6
        }
        return height
    }
}

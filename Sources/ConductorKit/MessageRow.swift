import AppKit
import ConductorCore
import SwiftUI

struct ReplyPreview: View {
    let project: ProjectWindow
    let reply: ReplyReference
    var composing = false

    var body: some View {
        Button { project.showOriginal(reply) } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Symbol("arrowshape.turn.up.left", size: 11)
                    Text(verbatim: (composing ? "Replying to " : "") + (reply.kind == .user ? "You" : reply.authorName))
                        .fontWeight(.semibold).lineLimit(1)
                }.foregroundStyle(Color.brand)
                Text(verbatim: reply.excerpt.split(whereSeparator: \.isWhitespace).joined(separator: " "))
                    .lineLimit(2).foregroundStyle(Color.mutedInk)
            }
            .font(.callout).multilineTextAlignment(.leading)
            .padding(.leading, 9).padding(.vertical, 2)
            .overlay(alignment: .leading) { Capsule().fill(Color.brand).frame(width: 2) }
            .contentShape(Rectangle())
        }.buttonStyle(.plain).help("Jump to original message")
            .accessibilityHint("Jump to original message")
    }
}

struct MessageRow: View {
    var project: ProjectWindow
    var row: TranscriptItem
    @State private var expanded = false
    @State private var hover = false
    private var fullStream: Bool { row.agentID == Agent.mainID && project.streamMode == .fullStream }

    @ViewBuilder private var internalLabel: some View {
        if fullStream && !row.isForUser {
            Text("Internal")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color.mutedInk)
                .padding(.horizontal, 7).padding(.vertical, 2)
                .background(Color.panel, in: Capsule())
                .fixedSize()
        }
    }

    var body: some View {
        Group {
            switch row.kind {
            case .user: user
            case .assistant, .update: response
            case .problem: problem
            case .plan: plan
            case .report: attributedResponse
            case .result:
                if source?.role == .subagent { attributedResponse }
                else { delivery }
            case .direct, .assignment: delivery
            case .command, .changes, .tool, .review, .notice: operation
            }
        }
        .onHover { hover = $0 }
        .contextMenu {
            if !project.remoteMode, !row.streaming, [.user, .assistant, .update].contains(row.kind) {
                Button("Delete Message…", role: .destructive) {
                    project.sheet = .deleteMessage(row, queued: project.agent.queue.contains { $0.id == row.id })
                }
                Divider()
            }
            if canEdit { Button("Edit Message…", action: edit) }
            if canReply { Button("Reply in This Chat") { project.reply(to: row) } }
            if !row.streaming && !row.text.isEmpty {
                Button("Start Side Chat from Message") { project.newSideChat(from: row) }
                Divider()
            }
            Button("Copy Text") { project.copy(row.text) }
            if let detail = row.detail { Button("Copy Details") { project.copy(detail) } }
            if let linked = row.linkedAgent { Button("Go to Thread") { project.show(linked) } }
            if let path = row.author?.path { Button("Copy Sender Path") { project.copy(path) } }
        }
    }

    private var canEdit: Bool { row.kind == .user && canReply }

    private func edit() {
        let queued = project.agent.queue.contains { $0.id == row.id }
        project.sheet = .editMessage(row, queued: queued)
    }

    private var canReply: Bool { project.canReply(to: row) }

    private var replyButton: some View {
        IconButton("arrowshape.turn.up.left", "Reply in this chat", size: 12) { project.reply(to: row) }
    }

    private var source: Agent? {
        row.linkedAgent.flatMap { project.state.agents[$0] }
    }

    private var attributedResponse: some View {
        let model = row.producingModel ?? source?.actualModel ?? source?.model.model ?? "Codex"
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 7) {
                if let source {
                    Button { project.show(source.id) } label: {
                        HStack(spacing: 5) {
                            Symbol(source.role.symbol, size: 13)
                            Text(row.author?.name ?? source.name).fontWeight(.semibold).lineLimit(1)
                            Symbol("arrow.up.right", size: 9)
                        }.padding(.vertical, 3)
                    }.buttonStyle(HoverStyle()).help("Open \(source.path)")
                }
                Text(verbatim: model).font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .lineLimit(1).truncationMode(.middle).padding(.horizontal, 7).padding(.vertical, 3)
                    .background(Color.brandSurface, in: Capsule()).help(model)
                if row.kind == .report {
                    Text("to you").foregroundStyle(Color.mutedInk).lineLimit(1).fixedSize()
                }
                internalLabel
                Spacer(minLength: 0)
            }
            .font(.system(size: 12.5)).foregroundStyle(Color.brand)
            markdown
            attachments
            copyStrip.opacity(hover ? 1 : 0.72)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 14).padding(.vertical, 4)
        .overlay(alignment: .leading) {
            Capsule().fill(Color.brand.opacity(0.33)).frame(width: 2)
        }
    }

    // Avoid filesystem checks for ordinary prose and in-flight responses.
    private var shellReview: ((String) -> Void)? {
        guard !row.streaming, row.agentID == project.selectedID,
              row.text.contains("```") || row.text.contains("~~~") else { return nil }
        return project.onRunShell
    }

    private var markdown: some View {
        TranscriptMarkdown(text: row.text, streaming: row.streaming, compact: row.kind == .user,
                           onLocalLink: { project.follow($0, from: row) },
                           onRevealLocalLink: { project.follow($0, from: row, revealOnly: true) },
                           onRunShell: shellReview)
    }

    private var attachments: some View {
        MessageAttachments(project: project, artifacts: project.artifacts(for: row))
    }

    private var user: some View {
        HStack(alignment: .top) {
            Spacer(minLength: 38)
            VStack(alignment: .trailing, spacing: 6) {
                VStack(alignment: .trailing, spacing: 6) {
                    if let reply = row.reply, reply.canDisplay(in: row.agentID) {
                        ReplyPreview(project: project, reply: reply)
                    }
                    attachments
                    if !row.text.isEmpty {
                        markdown
                    }
                }
                .padding(.horizontal, 15).padding(.vertical, 11)
                .background(Color.messageSurface, in: RoundedRectangle(cornerRadius: 17, style: .continuous))
                copyStrip.opacity(hover ? 1 : 0)
            }
        }.padding(.top, 13)
    }

    private var response: some View {
        VStack(alignment: .leading, spacing: 6) {
            if fullStream {
                HStack(spacing: 6) {
                    Text(row.isForUser ? "Conductor to you" : "Conductor")
                        .font(.system(size: 12, weight: .medium)).foregroundStyle(Color.mutedInk)
                    internalLabel
                }
            }
            if !row.text.isEmpty {
                markdown
            }
            attachments
            if !row.streaming && (row.kind == .assistant || canReply) {
                copyStrip.opacity(hover ? 1 : 0.72)
            }
        }
    }

    private var copyStrip: some View {
        HStack(spacing: 6) {
            if row.kind == .user { Text(row.timestamp, style: .time) }
            if canEdit { IconButton("pencil", "Edit message", size: 12) { edit() } }
            if canReply { replyButton }
            IconButton("doc.on.doc", "Copy", size: 12) { project.copy(row.text) }
            if !row.text.isEmpty {
                IconButton("bubble.left.and.bubble.right", "Start side chat from message", size: 12) {
                    project.newSideChat(from: row)
                }
            }
            if row.kind != .user { Text(row.timestamp, style: .time) }
        }.font(.system(size: 11)).foregroundStyle(Color.faintInk).frame(height: 18)
    }

    private var delivery: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                if !row.isConductorMessage {
                    Symbol(row.kind == .result ? "arrow.turn.up.left" : "arrow.down.right", size: 13)
                    Text(row.kind == .direct ? "Direct message" : row.kind == .assignment ? "Assignment" : "Result")
                        .fontWeight(.medium)
                }
                if let agent = source {
                    if !row.isConductorMessage { Text("from") }
                    Button(row.author?.name ?? agent.name) { project.show(agent.id) }
                        .buttonStyle(.borderless).lineLimit(1)
                        .help("\(agent.role.title) · \(row.author?.path ?? agent.path)")
                } else if row.author?.role == "user" {
                    Text("from you")
                } else if let sender = row.detail { Text(sender).lineLimit(1) }
                if row.isConductorMessage {
                    Symbol("arrow.right", size: 11)
                    Text("Conductor").fontWeight(.medium)
                }
                internalLabel
                if let model = row.producingModel { Text(verbatim: model).lineLimit(1).truncationMode(.middle) }
                Spacer()
                if row.kind == .direct, !row.isConductorMessage, let source, !source.retired {
                    Button("Board DM…") { project.sheet = .message(to: source.id) }.buttonStyle(.borderless)
                        .help("Send a public direct message on the board")
                }
                if canReply { replyButton }
                Text(row.timestamp, style: .time)
            }
            .font(.system(size: 12)).foregroundStyle(Color.mutedInk)
            if let tags = row.tags, !tags.isEmpty {
                Text(tags.map { "#" + $0 }.joined(separator: " ")).font(.callout).foregroundStyle(Color.brand)
            }
            if row.text.count < 2_400 || expanded {
                markdown
            } else {
                Text(verbatim: String(row.text.prefix(500)) + "…").lineLimit(5).textSelection(.enabled)
                Button("Read full message") { expanded = true }.buttonStyle(.borderless)
            }
            attachments
        }
        .padding(13).background(Color.tintPanel, in: RoundedRectangle(cornerRadius: 12))
    }

    private var problem: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
            Text(verbatim: row.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(Color.trouble).font(.callout)
    }

    private var plan: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label("Plan", systemImage: "checklist").fontWeight(.medium)
                internalLabel
            }
            if let detail = row.detail { Text(detail).foregroundStyle(Color.mutedInk).textSelection(.enabled) }
            markdown
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(13)
        .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(Color.stroke))
    }

    private var icon: String {
        switch row.kind {
        case .command: "terminal"
        case .changes: "doc.text"
        case .tool: "wrench.and.screwdriver"
        case .review: "shield.lefthalf.filled"
        case .notice: row.linkedAgent != nil ? "arrow.turn.down.right" : "info.circle"
        default: "gear"
        }
    }

    private var operation: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                if let linked = row.linkedAgent { project.show(linked) }
                else { expanded.toggle() }
            } label: {
                HStack(spacing: 7) {
                    if row.streaming { ProgressView().controlSize(.mini).frame(width: 16) }
                    else { Symbol(row.failed ? "xmark.circle" : icon, size: 13) }
                    internalLabel
                    Text(verbatim: row.text.isEmpty ? "Working…" : row.text)
                        .font(row.kind == .command ? .system(size: 12, design: .monospaced) : .system(size: 13))
                        .lineLimit(1).truncationMode(.middle)
                    if let id = row.linkedAgent, let linked = project.state.agents[id] {
                        StateMark(agent: linked, approval: project.snapshot.approvals.contains { $0.agentID == id })
                        Symbol("arrow.up.right", size: 10)
                    } else if row.detail != nil || row.text.count > 50 {
                        Symbol(expanded ? "chevron.down" : "chevron.right", size: 9)
                    }
                    Spacer()
                }
                .foregroundStyle(row.failed ? Color.trouble : Color.mutedInk)
                .padding(.horizontal, 5).frame(height: 23)
            }.buttonStyle(HoverStyle()).disabled(row.linkedAgent == nil && row.detail == nil && row.text.count <= 50)
            if expanded {
                OverflowScrollView([.horizontal, .vertical]) {
                    Text(verbatim: row.text + (row.detail.map { "\n\n" + $0 } ?? ""))
                        .font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled).lineSpacing(3).padding(10)
                }.frame(maxHeight: 220)
                    .background(Color.tintPanel, in: RoundedRectangle(cornerRadius: 9))
            }
        }
    }
}

struct SubagentsRow: View {
    let project: ProjectWindow
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            GroupHeading("Subagents")
            ForEach(project.children.filter { $0.role == .subagent }) { agent in
                Button { project.show(agent.id) } label: {
                    HStack(spacing: 7) {
                        Symbol("arrow.turn.down.right", size: 12)
                        Text(agent.name).fontWeight(.medium).lineLimit(1)
                        Spacer()
                        Text(agent.status).foregroundStyle(Color.mutedInk)
                        StateMark(agent: agent, approval: project.snapshot.approvals.contains { $0.agentID == agent.id })
                        Symbol("chevron.right", size: 10)
                    }.padding(7)
                }.buttonStyle(HoverStyle())
            }
        }
        .padding(11).background(Color.tintPanel, in: RoundedRectangle(cornerRadius: 12))
    }
}

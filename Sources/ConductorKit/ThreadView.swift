import AppKit
import ConductorCore
import SwiftUI

struct ThreadView: View {
    @Bindable var project: ProjectWindow
    @State private var approvalHeight: CGFloat = 180
    private var agent: Agent { project.agent }
    private var visibleAgent: Agent { agent.id == Agent.mainID ? project.visibleConductor : agent }
    private var isNew: Bool {
        project.conversation.loaded && project.conversation.isEmpty && visibleAgent.run == nil
            && project.pending.isEmpty && agent.failure == nil && !agent.retired
    }

    var body: some View {
        VStack(spacing: 0) {
            if isNew {
                Spacer(minLength: 14)
                welcome
            } else {
                TranscriptView(project: project, conversation: project.conversation)
                    .id(ObjectIdentifier(project.conversation))
            }
            VStack(alignment: .leading, spacing: 9) {
                if project.canUseAgentControls && agent.hasOlderTools && agent.canStartFreshSession {
                    HStack {
                        Text("This session uses an older set of project tools.").font(.callout).foregroundStyle(Color.mutedInk)
                        Spacer()
                        Button("New Codex Session…") { project.sheet = .freshSession(agent) }
                    }.padding(.horizontal, 8)
                }
                if agent.paused || agent.failure != nil { paused }
                if let request = project.pending.first {
                    OverflowScrollView {
                        let chat = project.snapshot.sideChats.first { $0.approvalID == request.lifetimeID }
                        ApprovalCard(approval: request.request, chat: chat, models: project.snapshot.models, askWithModel: { choice in
                            let filtered = project.streamMode.filters(request.agentID)
                            project.run {
                                let id = try await project.client.askAboutCommand(request, selection: choice, forUserOnly: filtered)
                                project.showSideChat(id)
                            }
                        }) { answer in
                            project.run {
                                try await project.client.respond(request.id, result: answer, lifetimeID: request.lifetimeID)
                            }
                        }.id(request.lifetimeID)
                        .disabled(project.reconnecting)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { approvalHeight = $0 }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(maxHeight: min(288, ceil(approvalHeight)))
                }
                let messages = visibleAgent.queue
                if !messages.isEmpty { queue(messages).disabled(!project.canUseAgentControls) }
                if agent.retired {
                    HStack {
                        Symbol("checkmark.circle").foregroundStyle(Color.success)
                        Text(agent.role == .subagent ? "This subagent has finished." : "This worktree has been removed.")
                        Spacer()
                        if let parent = agent.parentID {
                            Button("Parent thread") { project.show(parent) }
                        }
                    }
                    .font(.callout).padding(14).background(Color.panel, in: RoundedRectangle(cornerRadius: 12))
                } else if project.canUseAgentControls {
                    Composer(project: project)
                } else {
                    HStack {
                        Text("Reconnect to continue working in this thread.").font(.callout)
                        Spacer()
                        Button("Multiplayer…") { project.sheet = .multiplayer }
                    }.padding(10).background(Color.panel, in: RoundedRectangle(cornerRadius: 12))
                }
                if isNew && agent.role == .conductor {
                    suggestions
                }
            }
            .frame(maxWidth: isNew ? 704 : 770)
            .padding(.horizontal, 26)
            .padding(.top, isNew ? 26 : 9)
            .padding(.bottom, isNew ? 15 : 22)
            .layoutPriority(project.pending.isEmpty ? 0 : 1)
            if isNew {
                Spacer(minLength: 20)
                Spacer().frame(maxHeight: 78)
            }
        }
    }

    private var welcome: some View {
        VStack(spacing: 10) {
            if agent.role == .conductor {
                ConductorMark(size: 49, colored: true).padding(.bottom, 5)
                Text("What should we work on?")
                    .font(.system(size: 29, weight: .semibold)).tracking(-0.8)
                    .multilineTextAlignment(.center)
            } else {
                Symbol(agent.role.symbol, size: 27).foregroundStyle(Color.brand).padding(.bottom, 6)
                Text(agent.name).font(.system(size: 26, weight: .semibold)).tracking(-0.5).lineLimit(2)
                Text(agent.role == .coordinator ? "Coordinate work across this project." : "Work in \(project.workspace?.name ?? project.location.name).")
                    .font(.system(size: 14)).foregroundStyle(Color.mutedInk)
            }
        }.padding(.horizontal, 22)
    }

    private var suggestions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 5) { starterButtons }.fixedSize()
            VStack(alignment: .leading, spacing: 0) { starterButtons }
        }
        .frame(maxWidth: .infinity).padding(.top, 5)
    }

    @ViewBuilder private var starterButtons: some View {
        suggestion("list.bullet.indent", "Plan a feature", "Break this feature into tickets with dependencies and acceptance criteria. Show me the plan before dispatching workers.\n\n")
        suggestion("point.3.connected.trianglepath.dotted", "Map the codebase", "Explore this repository and explain its architecture, key entry points, and how to run the tests.")
        suggestion("arrow.triangle.branch", "Review changes", "Review the current changes and recent commits. Flag correctness issues and gaps in test coverage.")
    }

    private func suggestion(_ icon: String, _ label: String, _ text: String) -> some View {
        Button { project.draft.insert(text) } label: {
            HStack(spacing: 6) { Symbol(icon, size: 12); Text(label) }
                .font(.system(size: 12)).foregroundStyle(Color.mutedInk)
                .padding(.horizontal, 10).frame(height: 28)
        }.buttonStyle(HoverStyle()).help(text)
    }

    private var paused: some View {
        HStack(spacing: 10) {
            Symbol(agent.failure == nil ? "pause.circle" : "exclamationmark.triangle")
                .foregroundStyle(agent.failure == nil ? Color.warn : Color.trouble)
            Text(agent.failure ?? "Thread paused").font(.callout).lineLimit(3).textSelection(.enabled)
            Spacer(minLength: 5)
            Button(agent.failure == nil ? "Resume" : "Retry") { project.control(agent.id, .resume) }
                .disabled(!project.connected || project.state.paused || !project.canUseAgentControls)
        }.padding(10).background(Color.panel, in: RoundedRectangle(cornerRadius: 12))
    }

    @State private var expandedQueue = false
    private func queue(_ messages: [DispatchMessage]) -> some View {
        VStack(spacing: 4) {
            Button { expandedQueue.toggle() } label: {
                HStack(spacing: 6) {
                    Symbol("clock", size: 12)
                    Text("\(messages.count) queued").fontWeight(.medium)
                    if let author = messages.first?.author {
                        Text("from \(author.name)").lineLimit(1).foregroundStyle(Color.brand).help(author.path)
                    }
                    Text(messages.first?.text ?? "").lineLimit(1)
                    Spacer(minLength: 2)
                    Symbol(expandedQueue ? "chevron.up" : "chevron.down", size: 10)
                }.font(.callout).foregroundStyle(Color.mutedInk).padding(.horizontal, 8).frame(height: 22)
            }.buttonStyle(HoverStyle())
            if expandedQueue {
                OverflowScrollView {
                    ForEach(messages) { message in
                        HStack {
                            if let author = message.author {
                                Text(author.name).lineLimit(1).foregroundStyle(Color.brand).help(author.path)
                            }
                            Text(message.text).lineLimit(3).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                            if let id = message.ticketID { Text(id).font(.caption.monospaced()).foregroundStyle(Color.mutedInk) }
                            if message.origin == .user {
                                IconButton("pencil", "Edit queued message", size: 11) {
                                    let id = agent.id
                                    project.run {
                                        let row = try await project.client.replySource(message.id, in: id)
                                        project.sheet = .editMessage(row, queued: true)
                                    }
                                }
                            }
                            IconButton("xmark", "Remove from queue", size: 11) {
                                project.run { try await project.client.removeQueued(message.id, from: agent.id) }
                            }
                        }.font(.callout).padding(.horizontal, 8)
                    }
                }.frame(maxHeight: 102).scrollBounceBehavior(.basedOnSize)
            }
        }
    }
}

struct TranscriptView: View {
    let project: ProjectWindow
    let conversation: Conversation

    private var readingLatest: Bool {
        project.agent.hasUnread && conversation.following && !conversation.hasLater && conversation.loaded
    }

    var body: some View {
        TranscriptScrollView(project: project, conversation: conversation, revision: conversation.revision)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onChange(of: conversation.rows.last?.sequence) { _, _ in
                project.rememberLatest(in: conversation)
            }
            .task(id: readingLatest) {
                project.rememberLatest(in: conversation)
                if readingLatest && !Task.isCancelled { try? await project.client.markRead(project.agent.id) }
            }
            .overlay(alignment: .bottom) {
                if !conversation.following || conversation.hasLater {
                    Button { project.showLatest(project.agent.id) } label: {
                        HStack(spacing: 5) {
                            Symbol("arrow.down", size: 12)
                            Text("Latest").font(.callout)
                            if project.agent.hasUnread { Circle().fill(Color.brand).frame(width: 7, height: 7) }
                        }.padding(8).background(.regularMaterial, in: Capsule()).shadow(radius: 2, y: 1)
                    }.buttonStyle(.plain).padding(.bottom, 8).help("Jump to latest")
                }
            }
    }
}

import ConductorCore
import SwiftUI

struct BoardPage: View {
    @Bindable var project: ProjectWindow
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                SearchEntry(text: $project.boardQuery, prompt: "Search messages, #tags or agent paths")
                    .onChange(of: project.boardQuery) { project.loadBoard() }
                Button { project.sheet = .message(to: nil) } label: { Label("Post message", systemImage: "square.and.pencil") }
                    .buttonStyle(FilledStyle())
                    .disabled(project.remoteMode && project.snapshot.multiplayer.mode != .joined)
            }.padding(.horizontal, 24).padding(.top, 10).padding(.bottom, 14)
            HStack {
                Label("Everyone in this project can read direct messages.", systemImage: "person.2")
                Spacer()
                Button { project.copy("\"$CONDUCTOR_CTL\" board --limit 200 | grep '#build'") } label: {
                    Label("Shell example", systemImage: "terminal")
                }.buttonStyle(.borderless)
            }.foregroundStyle(Color.mutedInk).font(.callout).padding(.horizontal, 26).padding(.bottom, 12)
            Line()
            if project.board.isEmpty {
                ContentUnavailableView {
                    Label(project.boardQuery.isEmpty ? "No messages yet" : "No matches", systemImage: "bubble.left.and.bubble.right")
                } description: {
                    Text(project.boardQuery.isEmpty ? "Post a shared update or steer a specific agent." : "Try another search.")
                }
            } else {
                OverflowScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(project.board.reversed()) { post in
                            BoardRow(project: project, post: post)
                            Line()
                        }
                        if project.boardHasEarlier {
                            Button("Load older posts") { project.loadBoard(more: true) }
                                .buttonStyle(.borderless).padding(.vertical, 12).frame(maxWidth: .infinity)
                        }
                    }.padding(.horizontal, 26)
                }
            }
        }
    }
}

private struct BoardRow: View {
    var project: ProjectWindow
    var post: BoardPost
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Symbol(post.recipient == nil ? "megaphone" : "arrow.up.right", size: 13)
                    .foregroundStyle(post.recipient == nil ? Color.mutedInk : Color.brand)
                path(post.sender)
                if let target = post.recipient { Symbol("arrow.right", size: 11); path(target) }
                Spacer(minLength: 2)
                Text(post.timestamp, format: .dateTime.month(.abbreviated).day().hour().minute())
                    .font(.caption).foregroundStyle(Color.faintInk)
            }
            Text(verbatim: post.text).textSelection(.enabled).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                .font(.system(size: 14))
            if !post.tags.isEmpty || post.sender != "/user" {
                HStack {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack {
                            ForEach(Array(post.tags.enumerated()), id: \.offset) { _, tag in
                                Button("#\(tag)") { project.boardQuery = "#" + tag }
                                    .buttonStyle(.plain).foregroundStyle(Color.brand)
                            }
                        }
                    }.scrollBounceBehavior(.basedOnSize)
                    if let recipient = replyRecipient {
                        Button("Reply") { project.sheet = .message(to: recipient) }.buttonStyle(.borderless)
                    }
                }.font(.callout).frame(height: 20)
            }
        }.padding(.vertical, 16)
    }

    private var replyRecipient: String? {
        let status = project.snapshot.multiplayer
        if project.remoteMode && status.mode != .joined { return nil }
        if let author = post.author, let machine = author.machineID, machine != status.machineID {
            return status.agents.first { $0.path == author.path && $0.machineID == machine &&
                status.peers.contains { $0.id == machine && $0.connected } }?.path
        }
        return project.visibleAgents.first { $0.path == post.sender && !$0.retired }?.id
    }

    private func path(_ name: String) -> some View {
        Button {
            if let id = project.state.agent(name)?.id { project.show(id) }
        } label: {
            Text(name).lineLimit(1).truncationMode(.middle).font(.system(size: 12, weight: .medium, design: .monospaced))
        }.buttonStyle(.plain).help(tooltip(name)).contextMenu { Button("Copy Path") { project.copy(name) } }
    }

    private func tooltip(_ path: String) -> String {
        if let author = post.author, author.path == path {
            return "\(author.name) · \(author.role)\n\(path)" + (author.model.map { "\n" + $0 } ?? "")
        }
        if let agent = project.state.agent(path) { return "\(agent.name) · \(agent.role.rawValue)\n\(path)" }
        return path
    }
}

struct OverviewPage: View {
    var project: ProjectWindow
    private var agents: [Agent] { project.visibleAgents.filter { !$0.retired } }
    private var reviews: [Ticket] { project.tickets.filter { [.review, .blocked].contains($0.status) } }
    private var tasksDone: Int { project.tickets.filter { $0.status == .done }.count }
    private var taskCount: Int { project.tickets.filter { $0.status != .cancelled }.count }

    var body: some View {
        OverflowScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(project.location.name).font(.system(size: 23, weight: .semibold)).lineLimit(1)
                        Text(project.location.root.path).font(.callout).lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(Color.mutedInk).textSelection(.enabled)
                    }
                    Spacer()
                    if !project.remoteMode {
                        Button { project.addWorker() } label: { Label("New worker", systemImage: "plus") }
                            .buttonStyle(FilledStyle())
                    }
                }.padding(.bottom, 6)
                if project.snapshot.multiplayer.isRemote {
                    HStack {
                        Label("Remote · " + project.snapshot.multiplayer.displayMode, systemImage: "network")
                            .fontWeight(.medium)
                        Spacer()
                        Button("Multiplayer…") { project.sheet = .multiplayer }.buttonStyle(.borderless)
                    }.font(.callout).foregroundStyle(Color.brand)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 10)], spacing: 14) {
                    metric("Workers", "\(project.state.liveWorkers) / \(project.state.settings.maxWorkers)")
                        .help("Running workers")
                    metric("Coordinators", "\(project.state.liveCoordinators) / \(project.state.settings.maxCoordinators)")
                        .help("Running coordinators")
                    metric("Subagents", "\(project.snapshot.liveSubagents) / \(project.state.settings.maxSubagents)")
                        .help("Running one-shot subagents and active side chat replies")
                    metric("In queue", "\(project.visibleQueueCount)")
                    metric("Tickets done", "\(tasksDone) / \(taskCount)")
                    let worktrees = project.remoteMode ? Set(agents.compactMap(\.workspaceID)).count : project.state.workspaces.count
                    metric("Worktrees", "\(worktrees)")
                }.padding(17).background(Color.tintPanel, in: RoundedRectangle(cornerRadius: 13))
                if !project.snapshot.approvals.isEmpty {
                    GroupHeading("Needs your input").padding(.top, 12)
                    ForEach(project.snapshot.approvals) { pending in
                        Button { project.show(pending.agentID) } label: {
                            HStack {
                                Symbol("hand.raised").foregroundStyle(Color.warn)
                                Text(pending.request.title).fontWeight(.medium)
                                Spacer()
                                Text(project.state.agents[pending.agentID]?.name ?? "").foregroundStyle(Color.mutedInk)
                                Symbol("chevron.right", size: 11)
                            }.padding(12)
                        }.buttonStyle(HoverStyle()).background(Color.warn.opacity(0.08), in: RoundedRectangle(cornerRadius: 9))
                    }
                }
                GroupHeading("Threads").padding(.top, 12)
                ForEach(agents) { agent in
                    HStack(spacing: 12) {
                        Button { project.show(agent.id) } label: {
                            HStack(spacing: 12) {
                                if agent.role == .conductor { ConductorMark(size: 21) }
                                else { Symbol(agent.role.symbol, size: 16).frame(width: 21).foregroundStyle(Color.mutedInk) }
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(agent.name).fontWeight(.medium).lineLimit(1)
                                    Text(project.preview(for: agent) ?? agent.failure ?? project.state.workspace(for: agent)?.git.branch ?? agent.role.title)
                                        .lineLimit(1).truncationMode(.tail).font(.callout).foregroundStyle(Color.mutedInk)
                                }
                                Spacer()
                                StateMark(agent: agent, approval: project.snapshot.approvals.contains { $0.agentID == agent.id })
                                Text(agent.status).font(.callout).foregroundStyle(Color.mutedInk)
                            }.padding(.vertical, 8).padding(.horizontal, 6)
                        }.buttonStyle(HoverStyle())
                        Menu { AgentMenu(project: project, agent: agent) } label: { Symbol("ellipsis") }
                            .discreetMenu().accessibilityLabel("\(agent.name) actions")
                    }
                    Line()
                }
                if !reviews.isEmpty {
                    GroupHeading("Review and blockers").padding(.top, 12)
                    ForEach(reviews) { ticket in
                        Button { project.sheet = .ticket(ticket) } label: {
                            HStack {
                                Symbol(ticket.status.icon).foregroundStyle(ticket.status.color)
                                Text(ticket.title).lineLimit(1)
                                Spacer()
                                Text(ticket.status.title).font(.callout).foregroundStyle(ticket.status.color)
                            }.padding(6)
                        }.buttonStyle(HoverStyle())
                    }
                }
                if !project.remoteMode { schedules }
            }.frame(maxWidth: 900).padding(28).frame(maxWidth: .infinity)
        }
    }

    private var schedules: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                GroupHeading("Schedules")
                Spacer()
                Button("Add schedule…") { project.sheet = .schedule(nil) }.buttonStyle(.borderless)
            }.padding(.top, 12)
            if project.state.schedules.isEmpty {
                Text("No scheduled work").foregroundStyle(Color.mutedInk).font(.callout)
            }
            ForEach(project.state.schedules) { schedule in
                Button { project.sheet = .schedule(schedule) } label: {
                    HStack {
                        Symbol("calendar").foregroundStyle(Color.mutedInk)
                        Text(schedule.title)
                        Spacer()
                        if schedule.enabled {
                            Text(schedule.nextRun, format: .dateTime.month().day().hour().minute())
                        } else { Text("Off") }
                    }.padding(.vertical, 8).foregroundStyle(Color.mutedInk)
                }.buttonStyle(HoverStyle())
            }
        }
    }

    private func metric(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).font(.callout).foregroundStyle(Color.mutedInk).lineLimit(1)
            Text(value).font(.system(size: 21, weight: .medium)).monospacedDigit().lineLimit(1)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

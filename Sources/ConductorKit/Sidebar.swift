import AppKit
import ConductorCore
import SwiftUI

extension ProjectState {
    /// Slot usage can include coordinators and interrupted runs awaiting shutdown.
    var runningWorkerCount: Int {
        guard !paused else { return 0 }
        return agents.values.count {
            isCurrentMember($0) && $0.role == .worker && !$0.retired && !$0.paused && $0.run?.interrupting == false
        }
    }
}

struct RunningWorkerCount: View {
    let count: Int

    var body: some View {
        let description = count == 1 ? "1 worker running" : "\(count) workers running"
        ViewThatFits(in: .horizontal) {
            Text(description)
            Text("\(count) running")
        }
        .font(.caption).monospacedDigit().lineLimit(1)
        .foregroundStyle(count > 0 ? Color.success : Color.mutedInk)
        .accessibilityLabel(description)
        .help("\(description) across this project. Excludes coordinators and subagents.")
    }
}

struct Sidebar: View {
    var studio: Studio
    @Bindable var project: ProjectWindow
    @State private var historyExpanded = false
    private var state: ProjectState { project.state }

    var body: some View {
        let agents = project.visibleAgents
        let coordinators = agents.filter { $0.role == .coordinator && !$0.retired }
        let archived = agents.filter { $0.retired && $0.role != .subagent }
        let workers = Dictionary(grouping: agents.filter { $0.role == .worker && !$0.retired }, by: \.workspaceID)
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Spacer()
                IconButton("sidebar.left", "Hide sidebar (⌃⌘S)") { studio.sidebarVisible = false }
                if !project.remoteMode {
                    IconButton("square.and.pencil", "New worker (⌘N)") { project.addWorker() }
                }
            }
            .foregroundStyle(Color.mutedInk)
            .padding(.trailing, 12).frame(height: 47)
            .background(TitlebarBackground())
            VStack(spacing: 2) {
                projectPicker.padding(.bottom, 9)
                sidebarButton("Search", "magnifyingglass", trailing: "⌘K") { project.sheet = .search }
                sidebarButton("Overview", "rectangle.3.group", page: .overview,
                              trailing: project.snapshot.approvals.isEmpty ? "" : "\(project.snapshot.approvals.count)") {
                    project.select(.overview)
                }
                sidebarButton("Tickets", "checklist", page: .tickets, trailing: ticketCount) { project.select(.tickets) }
                sidebarButton("Message board", "rectangle.3.group.bubble.left", page: .board) { project.select(.board) }
            }.padding(.horizontal, 10)
            Line().padding(.vertical, 12).padding(.horizontal, 17)
            OverflowScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if project.humanChat.status != nil {
                        HumanChatSidebar(project: project).padding(.bottom, 10)
                    }
                    if !project.remoteMode {
                        agentRow(state.conductor)
                        ForEach(coordinators) { agent in agentRow(agent) }
                        Button {
                            project.sheet = .dispatch(.coordinator, parent: Agent.mainID, workspace: nil, ticket: nil)
                        } label: {
                            HStack(spacing: 8) {
                                Symbol("plus", size: 13)
                                Text("Add coordinator")
                                Spacer()
                            }.padding(.horizontal, 10).frame(height: 31)
                        }.buttonStyle(HoverStyle()).foregroundStyle(Color.mutedInk)
                    }
                    HStack(spacing: 4) {
                        GroupHeading("Worktrees").fixedSize()
                        Spacer(minLength: 0)
                        RunningWorkerCount(count: state.runningWorkerCount)
                        if !project.remoteMode {
                            IconButton("plus", "New worktree and worker", size: 13) { project.addWorker() }
                        }
                    }.padding(.leading, 10).padding(.trailing, 5).padding(.top, 18).foregroundStyle(Color.mutedInk)
                    let worktrees = state.workspaces.filter { !project.remoteMode || workers[$0.id] != nil }
                    if worktrees.isEmpty {
                        Text(project.remoteMode ? "Host assignments will appear here." : "Delegated work will appear here.")
                            .font(.system(size: 12))
                            .foregroundStyle(Color.faintInk).padding(.horizontal, 10).padding(.top, 4)
                    }
                    ForEach(worktrees) { tree in worktreeSection(tree, occupants: workers[tree.id] ?? []) }
                    if !archived.isEmpty {
                        Button { historyExpanded.toggle() } label: {
                            HStack {
                                GroupHeading("History")
                                Spacer()
                                Symbol(historyExpanded ? "chevron.down" : "chevron.right", size: 10)
                            }.padding(.horizontal, 10).frame(height: 27)
                        }.buttonStyle(HoverStyle()).padding(.top, 18)
                        if historyExpanded {
                            ForEach(archived) { agent in agentRow(agent) }
                        }
                    }
                }.padding(.horizontal, 10).padding(.bottom, 20)
            }
            if !project.snapshot.approvals.isEmpty {
                Button {
                    if let approval = project.snapshot.approvals.first { project.show(approval.agentID) }
                } label: {
                    HStack {
                        Symbol("hand.raised")
                        Text("\(project.snapshot.approvals.count) awaiting review").fontWeight(.medium)
                        Spacer()
                        Symbol("arrow.right", size: 11)
                    }.foregroundStyle(Color.warn).padding(10)
                        .background(Color.warn.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                }.buttonStyle(HoverStyle()).padding(.horizontal, 10).padding(.vertical, 5)
            }
            accountBar
        }.background(Color.panel)
    }

    private var ticketCount: String {
        let count = project.tickets.lazy.filter { !$0.status.terminal }.count
        return count == 0 ? "" : String(count)
    }

    private var projectPicker: some View {
        Menu {
            ForEach(studio.projectPaths, id: \.self) { path in
                let url = URL(fileURLWithPath: path)
                Button { studio.open(url) } label: {
                    Label(url.lastPathComponent, systemImage: path == studio.selected ? "checkmark" : "folder")
                }.help(path)
            }
            Divider()
            Button("Open Project…") { studio.choose() }
            Button("New Project…") { studio.create() }
            Menu("Remove from Projects") {
                ForEach(studio.projectPaths, id: \.self) { path in
                    Button { studio.forget(path) } label: {
                        Text(verbatim: (path as NSString).abbreviatingWithTildeInPath)
                    }
                }
            }.disabled(studio.projectPaths.isEmpty)
                .help("Remove from the list without closing the project or deleting files")
            Divider()
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([project.location.root]) }
            if !project.remoteMode {
                Menu("Project Widgets") {
                    Button("Add Install App Widget") {
                        project.run { try await project.client.installAppWidget() }
                    }.disabled(project.state.widgets?.contains { $0.name == "Install App" } == true)
                    Button("Ask Conductor to Create a Widget…") {
                        project.show(Agent.mainID)
                        if project.draft.isEmpty { project.draft.insert("Create a project widget that ") }
                        else { project.draft.focus() }
                    }
                    if let widgets = project.state.widgets, !widgets.isEmpty {
                        Divider()
                        ForEach(widgets) { item in
                            Button(item.name) { project.sheet = .widget(item, nil, review: true) }
                        }
                    }
                }
            }
            Button("Project Settings…") { project.sheet = .settings(.project) }
            Button("Mobile Control…") { studio.showingMobile = true }
        } label: {
            HStack(spacing: 9) {
                Symbol("folder", size: 15, weight: .medium)
                Text(project.location.name).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                Spacer()
                Symbol("chevron.up.chevron.down", size: 11).foregroundStyle(Color.mutedInk)
            }.padding(.horizontal, 11).frame(maxWidth: .infinity).frame(height: 37)
                .background(Color.raised, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.stroke, lineWidth: 0.8))
        }
        .menuStyle(.button).buttonStyle(HoverStyle()).menuIndicator(.hidden).accessibilityLabel("Switch project")
        .help(project.location.root.path)
    }

    private func sidebarButton(_ title: String, _ symbol: String, page: Destination? = nil, trailing: String = "",
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Symbol(symbol).foregroundStyle(Color.mutedInk).frame(width: 18)
                Text(title).lineLimit(1)
                Spacer()
                if !trailing.isEmpty {
                    Text(trailing).monospacedDigit().font(.system(size: 12)).foregroundStyle(Color.faintInk)
                }
            }.padding(.horizontal, 10).frame(height: 32)
        }
        .buttonStyle(HoverStyle(selected: page == project.page))
    }

    private func agentRow(_ agent: Agent, indent: CGFloat = 0) -> some View {
        let visible = agent.id == Agent.mainID ? project.visibleConductor : agent
        let active = project.selectedID == agent.id
        let needsInput = project.snapshot.approvals.contains { $0.agentID == agent.id }
        return Button { project.show(agent.id) } label: {
            HStack(spacing: 8) {
                if agent.role == .conductor {
                    ConductorMark(size: 19)
                } else {
                    Symbol(agent.role.symbol, size: agent.role == .coordinator ? 14 : 12)
                        .foregroundStyle(Color.mutedInk).frame(width: 18)
                }
                Text(agent.name).font(.system(size: 13, weight: active || agent.role == .conductor ? .medium : .regular))
                    .lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 2)
                if !active || needsInput || visible.run != nil || visible.paused || !visible.queue.isEmpty {
                    StateMark(agent: visible, approval: needsInput)
                }
            }
            .padding(.leading, 10 + indent).padding(.trailing, 10)
            .frame(height: agent.role == .conductor ? 34 : 31)
        }
        .buttonStyle(HoverStyle(selected: active))
        .help("\(agent.path) · \(visible.status)")
        .contextMenu {
            if case .humanChat(let id) = project.page {
                Button("Open Alongside Chat") {
                    project.show(agent.id)
                    project.openChatBeside(id)
                }
                Divider()
            }
            AgentMenu(project: project, agent: agent)
        }
    }

    @ViewBuilder private func worktreeSection(_ tree: Workspace, occupants: [Agent]) -> some View {
        let collapsed = project.collapsedTrees.contains(tree.id)
        HStack(spacing: 1) {
            Button {
                if collapsed { project.collapsedTrees.remove(tree.id) }
                else { project.collapsedTrees.insert(tree.id) }
            } label: {
                HStack(spacing: 7) {
                    Symbol(collapsed ? "chevron.right" : "chevron.down", size: 9)
                    Symbol("arrow.triangle.branch", size: 12)
                    Text(tree.name).fontWeight(.medium).lineLimit(1)
                    Spacer(minLength: 2)
                }.frame(height: 29).padding(.leading, 6)
            }.buttonStyle(HoverStyle())
            if !project.remoteMode {
                IconButton("plus", "Add a worker in \(tree.name)", size: 12) { project.addWorker(workspace: tree.id) }
            }
        }.padding(.top, 3).padding(.trailing, 4).foregroundStyle(Color.mutedInk)
            .help(tree.git.branch)
            .contextMenu {
                Button("Show Changes") { project.sheet = .diff(workspace: tree.id) }
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([tree.git.path]) }
                Button("Copy Branch") { project.copy(tree.git.branch) }
                Button("Copy Path") { project.copy(tree.git.path.path) }
                Divider()
                if !project.remoteMode {
                    Button("Remove Worktree…", role: .destructive) { project.sheet = .remove(tree) }
                }
            }
        if !collapsed {
            ForEach(occupants) { agent in agentRow(agent, indent: 16) }
        }
    }

    private var accountBar: some View {
        HStack(spacing: 4) {
            if project.connected {
                UsageMeter(project: project)
            } else {
                Button { project.sheet = .settings(.account) } label: {
                    HStack(spacing: 9) {
                        Circle().fill(Color.faintInk).frame(width: 7, height: 7)
                        Text(status).font(.system(size: 12, weight: .medium)).lineLimit(1)
                        Spacer()
                    }.padding(.horizontal, 10).frame(height: 30)
                }.buttonStyle(HoverStyle()).help("Account and usage")
            }
            IconButton("gearshape", "Project settings (⌘,)") { project.sheet = .settings(.project) }
        }.padding(.horizontal, 11).padding(.bottom, 12).padding(.top, 7).foregroundStyle(Color.mutedInk)
    }

    private var status: String {
        if project.reconnecting { return "Reconnecting…" }
        return switch project.snapshot.connection {
        case .ready: "Codex · ChatGPT"
        case .connecting: "Connecting…"
        case .signedOut: "Sign in to Codex"
        case .signingIn: "Signing in…"
        default: "Codex offline"
        }
    }
}

struct AgentMenu: View {
    var project: ProjectWindow
    var agent: Agent
    var body: some View {
        Button("Open Thread") { project.show(agent.id) }
        Button("Copy Agent Path") { project.copy(agent.path) }
        if let thread = agent.threadID { Button("Copy Codex Thread ID") { project.copy(thread) } }
        if project.canUseAgentControls && agent.canStartFreshSession {
            Button("New Codex Session…") { project.sheet = .freshSession(agent) }
        }
        if project.canUseAgentControls && !agent.retired {
            Divider()
            Button("Send Direct Message…") { project.sheet = .message(to: agent.id) }
            Button(agent.paused ? "Resume Thread" : "Pause Thread") {
                project.control(agent.id, agent.paused ? .resume : .pause)
            }
            if agent.run != nil { Button("Stop Turn") { project.control(agent.id, .stop) } }
            if agent.role.canSpawnSubagents {
                Button("Spawn Subagent…") {
                    project.sheet = .dispatch(.subagent, parent: agent.id, workspace: agent.workspaceID, ticket: nil)
                }
            }
        }
    }
}

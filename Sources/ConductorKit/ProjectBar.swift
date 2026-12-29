import AppKit
import ConductorCore
import SwiftUI

struct ProjectBar: View {
    let studio: Studio
    let project: ProjectWindow
    private var title: String {
        switch project.page {
        case .conversation: project.agent.name
        case .overview: "Overview"
        case .tickets: "Tickets"
        case .board: "Message board"
        case .humanChat: "Multiplayer chat"
        }
    }
    private var branch: String { project.workspace?.git.branch ?? project.branch }
    var body: some View {
        GeometryReader { proxy in
            let available = proxy.size.width - (studio.showingSidebar ? 21 : 83)
            controls(compact: available < 680, narrow: available < 465 && project.selectedID == Agent.mainID)
        }
        .frame(height: 49)
        .background(TitlebarBackground())
    }

    private func controls(compact: Bool, narrow: Bool) -> some View {
        HStack(spacing: compact ? 3 : 8) {
            if !studio.showingSidebar {
                IconButton("sidebar.left", "Show sidebar (⌃⌘S)") { studio.toggleSidebar() }
            }
            if let parent = project.agent.parentID, project.selectedID != nil,
               project.visibleAgents.contains(where: { $0.id == parent }) {
                IconButton("chevron.left", "Go to parent") { project.show(parent) }
            }
            if !narrow {
                Text(title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                    .truncationMode(.middle).frame(minWidth: 45, alignment: .leading)
            }
            if project.splitChannelID != nil {
                Menu {
                    ForEach(project.humanChat.channels) { channel in
                        if channel.id != project.splitChannelID {
                            Button { project.select(.humanChat(channel.id)) } label: {
                                Label(channel.name, systemImage: channel.isDirect ? "person.circle" : "number")
                            }
                        }
                    }
                    Divider()
                    ForEach(project.visibleAgents) { agent in
                        Button(agent.name) { project.show(agent.id) }
                    }
                } label: { Symbol("arrow.left.arrow.right", size: 13) }
                    .discreetMenu().help("Switch main conversation").accessibilityLabel("Switch main conversation")
            }
            if project.selectedID != nil {
                Menu {
                    AgentMenu(project: project, agent: project.agent)
                    Divider()
                    if narrow {
                        Button("Review changes") { project.sheet = .diff(workspace: project.agent.workspaceID) }
                    }
                    Button("Preview HTML…") { project.chooseDemo() }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([project.directory]) }
                } label: { Symbol(narrow ? "ellipsis" : "chevron.down", size: narrow ? 13 : 10) }
                    .discreetMenu().foregroundStyle(Color.mutedInk).accessibilityLabel("Thread actions")
                if !compact, !branch.isEmpty {
                    Line(vertical: true).frame(height: 15).padding(.horizontal, 3)
                    Button { project.sheet = .diff(workspace: project.agent.workspaceID) } label: {
                        HStack(spacing: 5) {
                            Symbol("arrow.triangle.branch", size: 12)
                            Text(branch).lineLimit(1).truncationMode(.middle).font(.system(size: 12))
                        }.padding(4)
                    }.buttonStyle(HoverStyle()).foregroundStyle(Color.mutedInk).help("Show changes on \(branch)")
                }
            }
            Spacer(minLength: 3)
            if project.selectedID == Agent.mainID {
                Picker("Conductor messages", selection: Binding(get: { project.streamMode }, set: project.setStreamMode)) {
                    Text("For You").tag(StreamMode.forYou)
                    Text("Full Stream").tag(StreamMode.fullStream)
                }
                .labelsHidden().pickerStyle(.segmented).controlSize(.small).fixedSize()
                .help("For You shows your requests, replies and reports. Full Stream also shows internal messages and tools.")
            }
            Button { project.sheet = .multiplayer } label: {
                let multiplayer = project.snapshot.multiplayer
                let title = multiplayer.isRemote ? "Remote" : multiplayer.mode == .hosting ? "Hosting" : "Multiplayer"
                HStack(spacing: 4) {
                    Image(systemName: "network")
                    if !compact { Text(title) }
                }
                    .accessibilityLabel(title).fixedSize()
                    .font(.system(size: 12, weight: multiplayer.isRemote ? .semibold : .regular))
                    .foregroundStyle(multiplayer.isRemote ? Color.brand : Color.mutedInk)
                    .padding(.horizontal, 6).padding(.vertical, 4)
                    .background(multiplayer.isRemote ? Color.brand.opacity(0.12) : .clear, in: Capsule())
            }.buttonStyle(HoverStyle()).help("Multiplayer · \(project.snapshot.multiplayer.displayMode)")
            if studio.mobile.running {
                Button { studio.showingMobile = true } label: {
                    HStack(spacing: 4) {
                        Symbol("iphone", size: 13)
                        if !narrow { Text("\(studio.mobile.devices.count)").monospacedDigit() }
                    }.padding(5)
                }
                .buttonStyle(HoverStyle())
                .foregroundStyle(studio.mobile.allowsApprovals ? Color.warn : Color.brand)
                .accessibilityLabel("Mobile control on, \(studio.mobile.devices.count) paired devices")
                .help("Manage mobile control for all Conductor projects")
            }
            if project.snapshot.activeCount > 0 {
                Button { project.select(.overview) } label: {
                    HStack(spacing: 6) {
                        Circle().fill(Color.success).frame(width: 6, height: 6)
                        if !narrow {
                            Text(compact ? "\(project.snapshot.activeCount)" : "\(project.snapshot.activeCount) active")
                                .monospacedDigit().font(.system(size: 12)).fixedSize()
                        }
                    }.padding(5).accessibilityLabel("\(project.snapshot.activeCount) active")
                }.buttonStyle(HoverStyle()).foregroundStyle(Color.mutedInk)
            }
            HStack(spacing: compact ? 3 : 6) {
                IconButton("bubble.left.and.bubble.right", "Side chats", size: 15) {
                    project.toggleSideChats()
                }
                .foregroundStyle(project.activeSideChat != nil ? Color.brand : Color.mutedInk)
                .overlay(alignment: .topTrailing) {
                    if project.snapshot.sideChats.contains(where: \.isRunning) {
                        Circle().fill(Color.brand).frame(width: 6, height: 6).allowsHitTesting(false)
                    }
                }
                IconButton(project.state.paused ? "play" : "pause", project.state.paused ? "Resume project" : "Pause project", size: 13) {
                    project.togglePause()
                }
                if project.selectedID != nil {
                    if !narrow {
                        IconButton("doc.text.magnifyingglass", "Review changes", size: 14) {
                            project.sheet = .diff(workspace: project.agent.workspaceID)
                        }
                    }
                    IconButton("sidebar.right", "Toggle inspector (⌥⌘I)", size: 15) {
                        project.inspectorVisible.toggle()
                    }.foregroundStyle(project.inspectorVisible ? Color.brand : Color.mutedInk)
                } else {
                    IconButton("arrow.clockwise", "Refresh") {
                        project.refreshBranch()
                        if case .humanChat = project.page { project.humanChat.reload() }
                        else if project.page == .board { project.loadBoard() }
                        else if !project.remoteMode { project.run { try await project.client.refreshTickets() } }
                    }
                }
            }.foregroundStyle(Color.mutedInk)
        }
        .padding(.leading, studio.showingSidebar ? 21 : 83)
        .padding(.trailing, 16)
        .frame(height: 49)
    }
}

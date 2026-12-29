import AppKit
import ConductorCore
import SwiftUI

@MainActor
struct StudioCommands: Commands {
    @Bindable var studio: Studio
    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Project…") { studio.create() }.keyboardShortcut("n", modifiers: [.command, .shift])
            Button("Open Project…") { studio.choose() }.keyboardShortcut("o")
            Menu("Open Recent") {
                ForEach(studio.recent, id: \.self) { path in
                    Button(path) { studio.open(URL(fileURLWithPath: path)) }
                }
            }.disabled(studio.recent.isEmpty)
            Divider()
            Button("New Worker…") { studio.current?.addWorker() }.keyboardShortcut("n")
                .disabled(studio.current?.remoteMode != false)
            Button("New Ticket…") { studio.current?.sheet = .ticket(Ticket(title: "")) }
                .keyboardShortcut("t").disabled(studio.current?.remoteMode != false)
            Button("Search Project…") { studio.current?.sheet = .search }
                .keyboardShortcut("k").disabled(studio.current == nil)
        }
        CommandGroup(replacing: .appSettings) {
            Button("Project Settings…") { studio.current?.sheet = .settings(.project) }
                .keyboardShortcut(",").disabled(studio.current == nil)
            SettingsLink { Text("Global Settings…") }
            Button("Mobile Control…") { studio.showingMobile = true }
                .disabled(studio.showingMobile || studio.current?.sheet != nil || studio.setup != nil || studio.opening != nil)
        }
        CommandMenu("Project") {
            Button("Conductor") { studio.current?.show(Agent.mainID) }.keyboardShortcut("1")
                .disabled(studio.current?.remoteMode != false)
            Button("Overview") { studio.current?.select(.overview) }.keyboardShortcut("2")
            Button("Tickets") { studio.current?.select(.tickets) }.keyboardShortcut("3")
            Button("Board") { studio.current?.select(.board) }.keyboardShortcut("4")
            Button("Multiplayer…") { studio.current?.sheet = .multiplayer }.disabled(studio.current == nil)
            Divider()
            Button(studio.current?.state.paused == true ? "Resume Project" : "Pause Project") { studio.current?.togglePause() }
                .keyboardShortcut("p", modifiers: [.shift, .command])
            Button("Preview HTML…") { studio.current?.chooseDemo() }
            Button("Show in Finder") {
                if let path = studio.current?.directory { NSWorkspace.shared.activateFileViewerSelecting([path]) }
            }
            Divider()
            Button("New Side Chat") { studio.current?.newSideChat() }
                .keyboardShortcut("j", modifiers: [.command, .option]).disabled(studio.current == nil)
            Button("Toggle Sidebar") { studio.toggleSidebar() }.keyboardShortcut("s", modifiers: [.control, .command])
            Button("Toggle Inspector") { studio.current?.inspectorVisible.toggle() }.keyboardShortcut("i", modifiers: [.command, .option])
        }
    }
}

struct StudioView: View {
    @Bindable var studio: Studio
    @AppStorage("sidebarWidth") private var sidebarWidth = 244.0
    @State private var startWidth: Double?
    @State private var resizeHover = false

    var body: some View {
        GeometryReader { geometry in
            let width = min(geometry.size.width * 0.34, sidebarWidth)
            Group {
                if let project = studio.current {
                    HStack(spacing: 0) {
                        if studio.showingSidebar {
                            Sidebar(studio: studio, project: project).frame(width: width)
                                .overlay(alignment: .trailing) { resizeHandle }
                        }
                        MainPane(studio: studio, project: project)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        if let chat = project.activeSideChat, let draft = project.sideChats.drafts[chat.id] {
                            let available = geometry.size.width - (studio.showingSidebar ? width : 0)
                            Line(vertical: true)
                            SideChatPanel(project: project, chat: chat, draft: draft)
                                .id(chat.id)
                                .frame(width: min(420, available * 0.38))
                        }
                    }
                    .id(project.location.id)
                    .sheet(item: Binding(get: { project.sheet }, set: { project.sheet = $0 })) { sheet in
                        ProjectSheet(sheet: sheet, project: project)
                    }
                    .overlay(alignment: .top) {
                        if let message = project.announcement {
                            Text(message).font(.callout).padding(.horizontal, 15).padding(.vertical, 8)
                                .foregroundStyle(Color.canvas).background(Color.ink, in: Capsule())
                                .padding(.top, 58).allowsHitTesting(false)
                        }
                    }
                } else {
                    Welcome(studio: studio)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onChange(of: geometry.size.width - width >= 860, initial: true) {
                studio.sidebarFitsWithChat = geometry.size.width - width >= 860
            }
            .overlay {
                if studio.opening != nil || studio.restoring {
                    HStack(spacing: 12) {
                        ProgressView().controlSize(.small)
                        if let opening = studio.opening {
                            Text("Opening \(opening.lastPathComponent)…").lineLimit(1)
                        } else {
                            Text("Reconnecting to projects…")
                        }
                    }
                    .padding(22).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 15))
                }
            }
        }
        .background(Color.canvas)
        .foregroundStyle(Color.ink)
        .tint(Color.brand)
        .ignoresSafeArea()
        .sheet(isPresented: $studio.showingMobile) {
            MobileControlSheet(mobile: studio.mobile)
        }
        .sheet(item: $studio.setup) { plan in
            ProjectSetupSheet(plan: plan) {
                studio.setup = nil
                studio.open(plan.location.root)
            }
        }
        .alert("Conductor", isPresented: Binding(get: { studio.error != nil || studio.current?.error != nil }, set: {
            if !$0 { studio.error = nil; studio.current?.error = nil }
        })) {
            if studio.restoreIncomplete, studio.error != nil {
                Button("Reconnect") { studio.restore(arguments: []) }
            }
            Button("OK") {}
        } message: {
            Text(studio.error ?? studio.current?.error ?? "")
        }
    }

    private var resizeHandle: some View {
        Line(vertical: true).frame(width: 7)
            .contentShape(Rectangle())
            .onHover { hover in
                guard resizeHover != hover else { return }
                resizeHover = hover
                if hover { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
            }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { drag in
                    if startWidth == nil { startWidth = sidebarWidth }
                    sidebarWidth = min(max(209, (startWidth ?? sidebarWidth) + drag.translation.width), 355)
                }
                .onEnded { _ in startWidth = nil })
            .offset(x: 3)
    }
}

struct TitlebarBackground: NSViewRepresentable {
    final class DragRegion: NSView {
        override var mouseDownCanMoveWindow: Bool { true }
        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 { window?.performZoom(nil) }
            else { window?.performDrag(with: event) }
        }
    }
    func makeNSView(context: Context) -> NSView { DragRegion() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

private struct Welcome: View {
    let studio: Studio
    var body: some View {
        VStack(spacing: 0) {
            TitlebarBackground().frame(height: 45)
            Spacer()
            ConductorMark(size: 62, colored: true).padding(.bottom, 16)
            Text("Conductor").font(.system(size: 34, weight: .semibold)).tracking(-1)
            Text("Plan with Codex and run agents in local Git worktrees.")
                .font(.system(size: 15)).foregroundStyle(Color.mutedInk).padding(.top, 10)
            HStack(spacing: 9) {
                Button { studio.choose() } label: { Label("Open Project…", systemImage: "folder") }
                    .buttonStyle(FilledStyle())
                Button { studio.create() } label: { Label("New Project…", systemImage: "plus") }
                    .buttonStyle(FilledStyle(prominent: false))
            }.padding(.top, 27)
            Button { studio.showingMobile = true } label: {
                Label(studio.mobile.running ? "Mobile Control On…" : "Mobile Control…", systemImage: "iphone")
            }.buttonStyle(.link).padding(.top, 14)
            if !studio.recent.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    GroupHeading("Recent projects").padding(8)
                    ForEach(studio.recent.prefix(5), id: \.self) { path in
                        let url = URL(fileURLWithPath: path)
                        Button { studio.open(url) } label: {
                            HStack {
                                Symbol("folder")
                                Text(url.lastPathComponent).fontWeight(.medium)
                                Spacer()
                                Text(url.deletingLastPathComponent().path).truncationMode(.head).lineLimit(1)
                                    .foregroundStyle(Color.mutedInk)
                                Symbol("chevron.right", size: 10)
                            }.padding(8)
                        }.buttonStyle(HoverStyle()).contextMenu {
                            Button("Remove from Recent") { studio.forget(path) }
                        }
                    }
                }.frame(width: 440).padding(.top, 32)
            }
            Spacer()
            Text("Uses your ChatGPT sign-in through Codex").font(.callout).foregroundStyle(Color.faintInk)
                .padding(.bottom, 32)
        }
    }
}

struct MainPane: View {
    var studio: Studio
    @Bindable var project: ProjectWindow
    var body: some View {
        GeometryReader { proxy in
            let canShowInspector = proxy.size.width >= 790
            VStack(spacing: 0) {
                ProjectBar(studio: studio, project: project)
                if project.reconnecting {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("Reconnecting to the project service…")
                        Spacer()
                    }.font(.callout).padding(.horizontal, 18).frame(height: 36).background(Color.warn.opacity(0.10))
                } else if project.state.paused {
                    HStack(spacing: 10) {
                        Symbol("pause.circle", size: 13)
                        Text("Project paused").fontWeight(.medium)
                        Text("\(project.visibleQueueCount) queued").foregroundStyle(.secondary)
                        Spacer()
                        Button("Resume") { project.togglePause() }.buttonStyle(.borderless)
                    }.font(.callout).padding(.horizontal, 18).frame(height: 36).background(Color.warn.opacity(0.10))
                }
                HStack(spacing: 0) {
                    Group {
                        switch project.page {
                        case .conversation(let id): ThreadView(project: project).id(id)
                        case .humanChat(let id):
                            HumanChatThread(project: project, channelID: id, onRunShell: project.onRunProjectShell).id(id)
                        case .overview: OverviewPage(project: project)
                        case .tickets: TicketPage(project: project)
                        case .board: BoardPage(project: project)
                        }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    if project.selectedID != nil, !project.remoteMode, let widgets = project.state.widgets, !widgets.isEmpty {
                        let width = proxy.size.width - (project.splitChannelID != nil ? floor(proxy.size.width * 0.47) :
                            (project.inspectorVisible && canShowInspector ? 284 : 0))
                        WidgetRail(project: project, widgets: widgets, available: width)
                    }
                    if let id = project.splitChannelID {
                        Line(vertical: true)
                        SplitHumanChat(project: project, id: id)
                            .frame(width: floor(proxy.size.width * 0.47))
                    } else if project.inspectorVisible && canShowInspector && project.selectedID != nil {
                        Line(vertical: true)
                        Inspector(project: project).frame(width: 283)
                    }
                }
                .overlay(alignment: .trailing) {
                    if project.inspectorVisible && !canShowInspector && project.selectedID != nil {
                        Inspector(project: project).frame(width: 285).background(Color.canvas)
                            .shadow(color: Color.black.opacity(0.08), radius: 18)
                    }
                }
            }
        }
    }
}

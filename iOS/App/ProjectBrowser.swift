import SwiftUI

struct ProjectBrowser: View {
    @Environment(MobileStore.self) private var store

    var body: some View {
        Group {
            if store.projectID != nil {
                WorkspaceTabs()
            } else {
                ProjectPicker()
            }
        }
        .id(store.scopeID)
        .safeAreaInset(edge: .top, spacing: 0) {
            if store.isOffline || store.errorMessage != nil {
                HStack {
                    Label(store.errorMessage ?? "Offline. Waiting for your Mac…",
                          systemImage: store.isOffline ? "wifi.slash" : "exclamationmark.circle")
                        .font(.callout)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if store.isOffline {
                        Button("Retry") { Task { await store.refresh() } }
                            .disabled(store.isRefreshing)
                    } else {
                        Button("Dismiss", systemImage: "xmark", action: store.clearError)
                            .labelStyle(.iconOnly)
                    }
                }
                .padding(.horizontal)
                .frame(minHeight: 44)
                .background(.orange.opacity(0.15))
            }
        }
    }
}

private struct ProjectPicker: View {
    @Environment(MobileStore.self) private var store
    @Environment(AppSession.self) private var session
    @State private var filter = ""

    private var matches: [PhoneProject] {
        store.projects.filter { filter.isEmpty || $0.name.localizedStandardContains(filter) }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        session.settingsOpen = true
                    } label: {
                        HStack(spacing: 14) {
                            Image(systemName: "desktopcomputer")
                                .font(.title2)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(session.connection?.origin ?? "Mac")
                                    .font(.headline)
                                    .foregroundStyle(.primary)
                                Text(store.isOffline ? "Offline" : "Connection settings")
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "gearshape")
                        }
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.plain)
                    NavigationLink {
                        TerminalView()
                    } label: {
                        Label("Terminal", systemImage: "terminal")
                            .font(.headline)
                            .padding(.vertical, 6)
                    }
                }
                Section("Hosted by Conductor") {
                    if store.projects.isEmpty {
                        if store.isRefreshing {
                            ProgressView("Finding projects…").frame(maxWidth: .infinity)
                        } else if store.isOffline {
                            ContentUnavailableView("Mac unavailable", systemImage: "wifi.slash")
                        } else {
                            ContentUnavailableView("No projects", systemImage: "folder",
                                                   description: Text("Open a project in Conductor on your Mac, then pull to refresh."))
                        }
                    } else if matches.isEmpty {
                        ContentUnavailableView.search(text: filter)
                    } else {
                        ForEach(matches) { project in
                            Button {
                                store.selectProject(project.id)
                            } label: {
                                HStack(spacing: 14) {
                                    Image(systemName: "folder.fill").font(.title2).foregroundStyle(.tint)
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(project.name).font(.headline)
                                        Text(project.ready ? "Ready" : "Waiting for Mac")
                                            .font(.subheadline).foregroundStyle(.secondary)
                                        if store.projects.contains(where: { $0.id != project.id && $0.name == project.name }) {
                                            Text(project.id.prefix(8)).font(.caption.monospaced())
                                        }
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
                                }
                                .padding(.vertical, 6)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .navigationTitle("Projects")
            .searchable(text: $filter, prompt: "Find a project")
            .refreshable { await store.refresh() }
        }
    }
}

private enum WorkspaceTab: String, CaseIterable {
    case overview = "Overview", chats = "Chats", tickets = "Tickets", board = "Board", review = "Review"

    var icon: String {
        switch self {
        case .overview: "square.grid.2x2"
        case .chats: "bubble.left.and.bubble.right"
        case .tickets: "checklist"
        case .board: "pin"
        case .review: "checkmark.shield"
        }
    }

    @ViewBuilder var content: some View {
        switch self {
        case .overview: OverviewView()
        case .chats: ChatListView()
        case .tickets: TicketsView()
        case .board: BoardView()
        case .review: ReviewView()
        }
    }
}

private struct WorkspaceTabs: View {
    @Environment(MobileStore.self) private var store
    @State private var selected = WorkspaceTab.overview

    var body: some View {
        TabView(selection: $selected) {
            ForEach(WorkspaceTab.allCases, id: \.self) { tab in
                WorkspaceSection(tab: tab, active: selected == tab)
                    .tabItem { Label(tab.rawValue, systemImage: tab.icon) }
                    .badge(tab == .review ? store.snapshot?.approvals.count ?? 0 : 0)
                    .tag(tab)
            }
        }
    }
}

private struct WorkspaceSection: View {
    @Environment(MobileStore.self) private var store
    let tab: WorkspaceTab
    let active: Bool
    @State private var path = NavigationPath()

    var body: some View {
        NavigationStack(path: $path) {
            tab.content
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Projects", systemImage: "folder") { store.selectProject(nil) }
                    }
                }
                .navigationDestination(for: String.self) { id in
                    Group {
                        if store.threadID == id && active {
                            ChatThreadView(agentID: id)
                        } else if store.snapshot?.threads.contains(where: { $0.id == id }) == false {
                            ContentUnavailableView("Chat unavailable", systemImage: "bubble.left")
                        } else {
                            ProgressView()
                        }
                    }
                    .onAppear { if active { store.selectThread(id) } }
                }
        }
        .onChange(of: active) { _, visible in
            // A hidden transcript must never share the next tab's live composer.
            if !visible {
                path = NavigationPath()
                store.selectThread(nil)
            }
        }
        .onChange(of: path.count) { _, count in
            if active && count == 0 { store.selectThread(nil) }
        }
    }
}

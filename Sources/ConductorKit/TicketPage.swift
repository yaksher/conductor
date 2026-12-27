import ConductorCore
import SwiftUI

/// Build the outline away from SwiftUI's rendering path. Keep ancestors for
/// context without counting them as matches. Avoid recursion for deep trees.
struct TaskOutline: Sendable {
    static let defaultStatuses = Set(TicketStatus.allCases.filter { !$0.terminal })

    struct Row: Identifiable, Sendable {
        var ticket: Ticket
        var depth: Int
        var hasChildren: Bool
        var id: String { ticket.id }
    }
    var rows = [Row]()
    var matching = 0

    init(tickets: [Ticket], query: String, statuses: Set<TicketStatus>, collapsed: Set<String>) {
        guard !statuses.isEmpty else { return }
        let filtered = !query.isEmpty || statuses.count != TicketStatus.allCases.count
        var parents = [String: String]()
        var children: [String: [Ticket]] = [:]
        var included = Set<String>()
        for ticket in tickets {
            if Task.isCancelled { return }
            if let parent = ticket.parentID { parents[ticket.id] = parent }
            children[ticket.parentID ?? "", default: []].append(ticket)
            if filtered {
                guard statuses.contains(ticket.status) else { continue }
                if !query.isEmpty {
                    let fields = [ticket.title, ticket.id, ticket.details, ticket.assignee ?? ""] + ticket.labels
                    guard fields.contains(where: { $0.localizedCaseInsensitiveContains(query) }) else { continue }
                }
                included.insert(ticket.id)
            }
        }
        matching = filtered ? included.count : tickets.count
        if filtered {
            for id in included {
                var current = id
                while let parent = parents[current], included.insert(parent).inserted { current = parent }
            }
        }
        let hideClosed = statuses == Self.defaultStatuses
        var stack = (children[""] ?? []).reversed().map { ($0, 0) }
        while let (ticket, depth) = stack.popLast() {
            if Task.isCancelled { return }
            if filtered && !included.contains(ticket.id) { continue }
            let descendants = children[ticket.id] ?? []
            // In the default view, walk through closed parents in place,
            // even if folded. Other status subsets retain the full ancestry.
            let hidden = hideClosed && ticket.status.terminal
            if !hidden {
                let visibleChildren = !filtered ? !descendants.isEmpty : descendants.contains { included.contains($0.id) }
                rows.append(Row(ticket: ticket, depth: depth, hasChildren: visibleChildren))
                if collapsed.contains(ticket.id) { continue }
            }
            let childDepth = hidden ? depth : depth + 1
            for child in descendants.reversed() { stack.append((child, childDepth)) }
        }
    }
}

struct TicketPage: View {
    @Bindable var project: ProjectWindow
    @State private var query = ""
    @State private var collapsed = Set<String>()
    @State private var outline: TaskOutline?
    @State private var refresh = UUID()

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                SearchEntry(text: $query, prompt: "Filter tickets")
                TicketStatusFilter(statuses: $project.ticketStatuses)
                if !project.remoteMode {
                    Button { project.sheet = .ticket(.init(title: "")) } label: {
                        Label("New ticket", systemImage: "plus")
                    }.buttonStyle(FilledStyle())
                }
            }.padding(.horizontal, 24).padding(.top, 10).padding(.bottom, 17)
            if project.tickets.isEmpty {
                ContentUnavailableView {
                    Label("No tickets yet", systemImage: "checklist")
                } description: {
                    Text(project.remoteMode ? "Tickets appear here when the host shares its queue." :
                         "Ask Conductor to plan a feature, or create the first ticket here.")
                } actions: {
                    if !project.remoteMode { Button("Go to Conductor") { project.show(Agent.mainID) } }
                }.frame(maxHeight: .infinity)
            } else if project.ticketStatuses.isEmpty {
                ContentUnavailableView {
                    Label("No statuses selected", systemImage: "line.3.horizontal.decrease")
                } description: {
                    Text("Choose one or more statuses to show tickets.")
                } actions: {
                    Button("Select All") { project.ticketStatuses = Set(TicketStatus.allCases) }
                }.frame(maxHeight: .infinity)
            } else if let outline {
                HStack {
                    Text(outline.matching == 1 ? "1 ticket" : "\(outline.matching) tickets")
                        .fontWeight(.medium).monospacedDigit()
                    Spacer()
                    Text(project.remoteMode ? "Host tickets" : "Tracked in .conductor/tasks").foregroundStyle(Color.faintInk)
                    if !project.remoteMode {
                        IconButton("folder", "Show ticket files", size: 12) {
                            NSWorkspace.shared.activateFileViewerSelecting([project.location.root.appendingPathComponent(".conductor/tasks")])
                        }
                    }
                }.font(.callout).padding(.horizontal, 26).padding(.bottom, 5)
                Line()
                if outline.rows.isEmpty {
                    emptyResults.frame(maxHeight: .infinity)
                } else {
                    let index = TicketAgents(project.snapshot)
                    OverflowScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(outline.rows) { row in
                                TicketRow(project: project, row: row, links: index[row.ticket], folded: collapsed.contains(row.id)) {
                                    if !collapsed.insert(row.id).inserted { collapsed.remove(row.id) }
                                }
                                Line()
                            }
                        }.padding(.horizontal, 22)
                    }
                }
            } else {
                Spacer()
                ProgressView()
                Spacer()
            }
        }
        .onChange(of: project.tickets) { refresh = UUID() }
        .onChange(of: project.ticketStatuses) { refresh = UUID() }
        .onChange(of: query) { collapsed = []; refresh = UUID() }
        .onChange(of: collapsed) { refresh = UUID() }
        .task(id: refresh) {
            guard !Task.isCancelled else { return }
            let build = Task.detached(priority: .userInitiated) {
                [tickets = project.tickets, query, statuses = project.ticketStatuses, collapsed] in
                TaskOutline(tickets: tickets, query: query.clean, statuses: statuses, collapsed: collapsed)
            }
            let result = await withTaskCancellationHandler { await build.value } onCancel: { build.cancel() }
            if !Task.isCancelled { outline = result }
        }
    }

    @ViewBuilder private var emptyResults: some View {
        if query.clean.isEmpty && project.ticketStatuses == TaskOutline.defaultStatuses {
            ContentUnavailableView {
                Label("No open tickets", systemImage: "checkmark.circle")
            } actions: {
                Button("Show All Tickets") { project.ticketStatuses = Set(TicketStatus.allCases) }
            }
        } else if query.clean.isEmpty {
            ContentUnavailableView("No tickets with these statuses", systemImage: "checklist",
                                   description: Text("Choose other statuses to see more tickets."))
        } else {
            ContentUnavailableView.search(text: query)
        }
    }
}

private struct TicketStatusFilter: View {
    @Binding var statuses: Set<TicketStatus>
    @State private var showing = false

    private var title: String {
        if statuses == TaskOutline.defaultStatuses { return "Open tickets" }
        if statuses.count == TicketStatus.allCases.count { return "All statuses" }
        if statuses.count == 1, let status = statuses.first { return status.title }
        return "\(statuses.count) statuses"
    }

    var body: some View {
        Button { showing.toggle() } label: {
            Label(title, systemImage: "line.3.horizontal.decrease")
                .frame(height: 30).padding(.horizontal, 12)
                .background(Color.panel, in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(HoverStyle()).fixedSize()
        .accessibilityLabel("Filter by status, \(title)")
        .popover(isPresented: $showing) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Button("Select All") { statuses = Set(TicketStatus.allCases) }
                        .disabled(statuses.count == TicketStatus.allCases.count)
                    Spacer()
                    Button("Clear All") { statuses.removeAll() }.disabled(statuses.isEmpty)
                }.buttonStyle(.borderless)
                Divider()
                ForEach(TicketStatus.allCases, id: \.self) { status in
                    Toggle(isOn: Binding(
                        get: { statuses.contains(status) },
                        set: { selected in
                            if selected { statuses.insert(status) } else { statuses.remove(status) }
                        }
                    )) {
                        Label(status.title, systemImage: status.icon)
                    }.toggleStyle(.checkbox)
                }
                Divider()
                Button("Reset to Open Tickets") { statuses = TaskOutline.defaultStatuses }
                    .buttonStyle(.borderless)
                    .disabled(statuses == TaskOutline.defaultStatuses)
            }.frame(width: 175).padding(14)
        }
    }
}

private struct TicketRow: View {
    var project: ProjectWindow
    var row: TaskOutline.Row
    var links: [TicketAgents.Link]
    var folded: Bool
    var toggle: () -> Void
    private var ticket: Ticket { row.ticket }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if ticket.assignee != nil || !links.isEmpty {
                TicketAgentList(project: project, ticket: ticket, links: links)
                    .padding(.leading, 52).padding(.trailing, 24).padding(.bottom, 7)
            }
        }.padding(.leading, CGFloat(min(8, row.depth)) * 18)
    }

    private var header: some View {
        HStack(spacing: 7) {
            if row.hasChildren {
                IconButton(folded ? "chevron.right" : "chevron.down", folded ? "Expand" : "Collapse", size: 10, action: toggle)
            } else { Color.clear.frame(width: 25) }
            if project.remoteMode {
                Symbol(ticket.status.icon, size: 15).foregroundStyle(ticket.status.color)
                    .help(ticket.status.title).accessibilityLabel(ticket.status.title)
            } else {
                Menu {
                    ForEach(TicketStatus.allCases, id: \.self) { value in
                        Button {
                            var change = ticket
                            change.status = value
                            project.run { try await project.client.saveTickets([change]) }
                        } label: { Label(value.title, systemImage: value.icon) }
                    }
                } label: {
                    Symbol(ticket.status.icon, size: 15).foregroundStyle(ticket.status.color)
                }.discreetMenu().help(ticket.status.title).accessibilityLabel(ticket.status.title)
            }
            Button { project.sheet = .ticket(ticket) } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(ticket.title).font(.system(size: 13, weight: row.hasChildren ? .semibold : .medium))
                        .foregroundStyle(ticket.status.terminal ? Color.mutedInk : Color.ink).lineLimit(1)
                    HStack(spacing: 6) {
                        Text(ticket.id).font(.system(size: 10, design: .monospaced)).lineLimit(1)
                        if !ticket.dependencies.isEmpty { Label("\(ticket.dependencies.count)", systemImage: "link") }
                        if !ticket.labels.isEmpty { Text(ticket.labels.map { "#" + $0 }.joined(separator: " ")).lineLimit(1) }
                    }.font(.caption).foregroundStyle(Color.faintInk)
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 9)
                .contentShape(Rectangle())
            }.buttonStyle(.plain)
            if !project.remoteMode && !ticket.status.terminal && !links.contains(where: { $0.id == ticket.assignee }) {
                Button("Assign") { project.addWorker(ticket: ticket.id) }.buttonStyle(.borderless)
            }
            Menu {
                if !project.remoteMode {
                    Button("Edit…") { project.sheet = .ticket(ticket) }
                    Button("New Child Ticket…") { project.sheet = .ticket(.init(title: "", parentID: ticket.id)) }
                    Button("Assign Worker…") { project.addWorker(ticket: ticket.id) }.disabled(ticket.status.terminal)
                }
                Button("Copy ID") { project.copy(ticket.id) }
            } label: { Symbol("ellipsis").frame(width: 19, height: 23) }
                .discreetMenu().accessibilityLabel("Ticket actions")
        }
    }
}

struct SearchEntry: View {
    @Binding var text: String
    var prompt: String
    var body: some View {
        HStack(spacing: 6) {
            Symbol("magnifyingglass", size: 13).foregroundStyle(Color.faintInk)
            TextField(prompt, text: $text).textFieldStyle(.plain)
            if !text.isEmpty { IconButton("xmark.circle.fill", "Clear", size: 12) { text = "" }.foregroundStyle(Color.mutedInk) }
        }
        .padding(.horizontal, 11).frame(height: 32)
        .background(Color.panel, in: RoundedRectangle(cornerRadius: 9))
    }
}

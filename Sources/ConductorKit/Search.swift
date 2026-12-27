import ConductorCore
import SwiftUI

/// Search immutable snapshots off the main actor. A superseded query can
/// stop between records, including while scanning large ticket details.
struct ProjectMatches: Sendable {
    var agents = [Agent]()
    var tickets = [Ticket]()

    static func find(_ query: String, in snapshot: ProjectSnapshot) async throws -> Self {
        var matches = Self()
        for agent in snapshot.state.agents.values {
            try Task.checkCancellation()
            guard snapshot.state.isCurrentMember(agent),
                  snapshot.multiplayer.mode != .joining || snapshot.multiplayer.isRemote else { continue }
            if query.isEmpty || agent.name.localizedCaseInsensitiveContains(query) ||
                agent.path.localizedCaseInsensitiveContains(query) {
                if matches.agents.count == 8, let last = matches.agents.last, last.createdAt <= agent.createdAt { continue }
                let index = matches.agents.firstIndex { $0.createdAt > agent.createdAt } ?? matches.agents.count
                matches.agents.insert(agent, at: index)
                if matches.agents.count > 8 { matches.agents.removeLast() }
            }
        }
        guard !query.isEmpty else { return matches }
        for ticket in snapshot.tickets {
            try Task.checkCancellation()
            if ticket.id.localizedCaseInsensitiveContains(query) || ticket.title.localizedCaseInsensitiveContains(query) ||
                ticket.details.localizedCaseInsensitiveContains(query) {
                matches.tickets.append(ticket)
                if matches.tickets.count == 10 { break }
            }
        }
        return matches
    }
}

struct SearchSheet: View {
    let project: ProjectWindow
    @State private var text = ""
    @State private var results: [TranscriptItem] = []
    @State private var matches: [Ticket] = []
    @State private var agents: [Agent] = []
    @State private var displayedQuery: String?
    @State private var submittedQuery: String?
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss

    private var isSearching: Bool { displayedQuery != text.clean }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Symbol("magnifyingglass", size: 16)
                TextField("Search threads, tickets, and messages", text: $text).textFieldStyle(.plain)
                    .font(.system(size: 16)).focused($focused)
                    .onSubmit {
                        if isSearching { submittedQuery = text.clean }
                        else { openFirst() }
                    }
                if isSearching { ProgressView().controlSize(.small) }
                Button("Esc") { dismiss() }.keyboardShortcut(.cancelAction).buttonStyle(.borderless)
            }.padding(17)
            Line()
            OverflowScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if !agents.isEmpty {
                        header("Threads")
                        ForEach(agents) { agent in
                            result(agent.role.symbol, agent.name, agent.path) { dismiss(); project.show(agent.id) }
                        }
                    }
                    if !matches.isEmpty {
                        header("Tickets")
                        ForEach(matches) { ticket in
                            result(ticket.status.icon, ticket.title, ticket.id) { openTicket(ticket) }
                        }
                    }
                    if !results.isEmpty {
                        header("Messages")
                        ForEach(results, id: \.sequence) { item in
                            result("text.bubble", item.text, source(item)) {
                                openMessage(item)
                            }
                        }
                    }
                    if !text.clean.isEmpty && agents.isEmpty && matches.isEmpty && results.isEmpty && !isSearching {
                        Text("No matching threads, tickets, or messages.").foregroundStyle(Color.mutedInk).padding(12)
                    }
                }.padding(10)
            }.frame(height: 345)
        }.background(Color.canvas).frame(width: 568)
            .onAppear { focused = true }
            .task(id: text.clean) {
                let query = text.clean
                if submittedQuery != query { submittedQuery = nil }
                let snapshot = project.snapshot
                async let local = ProjectMatches.find(query, in: snapshot)
                let rows: [TranscriptItem] = query.isEmpty ? [] : (try? await project.searchMessages(query)) ?? []
                guard let found = try? await local, !Task.isCancelled, query == text.clean else { return }
                agents = found.agents
                matches = found.tickets
                results = rows.filter { row in
                    snapshot.state.agents[row.agentID].map(snapshot.state.isCurrentMember) == true &&
                        (snapshot.multiplayer.mode != .joining || snapshot.multiplayer.isRemote)
                }
                displayedQuery = query
                if submittedQuery == query { submittedQuery = nil; openFirst() }
            }
    }

    private func openFirst() {
        if let agent = agents.first { dismiss(); project.show(agent.id) }
        else if let ticket = matches.first { openTicket(ticket) }
        else if let row = results.first { openMessage(row) }
    }

    private func openMessage(_ row: TranscriptItem) {
        dismiss()
        project.select(.conversation(row.agentID), target: row)
    }

    private func source(_ item: TranscriptItem) -> String {
        let name = project.state.agents[item.agentID]?.name ?? ""
        return item.agentID == Agent.mainID && !item.isForUser ? "\(name) · Internal" : name
    }

    private func openTicket(_ ticket: Ticket) {
        dismiss()
        project.select(.tickets)
        DispatchQueue.main.async { project.sheet = .ticket(ticket) }
    }

    private func header(_ text: String) -> some View {
        GroupHeading(text).padding(.horizontal, 8).padding(.top, 9)
    }

    private func result(_ icon: String, _ label: String, _ subtitle: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Symbol(icon, size: 13).foregroundStyle(Color.mutedInk)
                Text(verbatim: String(label.prefix(400))).lineLimit(1)
                Spacer()
                Text(subtitle).font(.caption).foregroundStyle(Color.faintInk).truncationMode(.middle).lineLimit(1).frame(maxWidth: 160, alignment: .trailing)
            }.padding(.horizontal, 8).frame(height: 32)
        }.buttonStyle(HoverStyle())
    }
}

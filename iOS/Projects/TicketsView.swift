import SwiftUI

struct TicketsView: View {
    @Environment(MobileStore.self) private var store
    @State private var search = ""
    @State private var showCompleted = false
    @State private var creating = false

    var body: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let tickets = store.snapshot?.tickets ?? []
        let matches = tickets.filter { TicketDraft.matches($0, query: query, showCompleted: showCompleted) }
        List {
            Toggle("Show completed", isOn: $showCompleted)
            if TicketDraft.validID(query), !matches.contains(where: { $0.id == query }) {
                NavigationLink {
                    TicketDetail(id: query, scope: store.scopeID)
                } label: {
                    Label("Look up ID “\(query)”", systemImage: "magnifyingglass")
                }
            }
            Section {
                if matches.isEmpty {
                    Text(tickets.isEmpty ? "No tickets" : query.isEmpty ? "All tickets are complete" : "No matching tickets shown")
                        .foregroundStyle(.secondary)
                }
                ForEach(matches, id: \.id) { ticket in
                    NavigationLink {
                        TicketDetail(id: ticket.id, scope: store.scopeID)
                    } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(ticket.title).font(.headline)
                            Text([ticket.id, TicketDraft.description(ticket.status), ticket.assignee]
                                .compactMap { $0 }.joined(separator: " · "))
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                }
            } footer: {
                if store.snapshot?.truncated == true {
                    Text("Only recent tickets may be shown. Search by exact ticket ID to open another.")
                }
            }
        }
        .navigationTitle("Tickets")
        .searchable(text: $search, prompt: "Title, ID, status or assignee")
        .refreshable { await store.refresh() }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("New ticket", systemImage: "plus") { creating = true }
                    .disabled(!store.canWrite || store.isWriting || store.snapshot?.actions.contains(.createTicket) != true)
            }
        }
        .sheet(isPresented: $creating) {
            NavigationStack { TicketEditor(draft: TicketDraft(), scope: store.scopeID) }
        }
    }
}

struct TicketDraft {
    static let statuses = ["todo", "inProgress", "blocked", "review", "done", "cancelled"]
    let source: MobileTicket?
    let revision: String?
    var id, title, details, status, parent, dependencies, labels: String

    init(ticket: MobileTicket? = nil, revision: String? = nil) {
        source = ticket
        self.revision = revision
        id = ticket?.id ?? ""
        title = ticket?.title ?? ""
        details = ticket?.details ?? ""
        status = ticket?.status ?? "todo"
        parent = ticket?.parentID ?? ""
        dependencies = ticket?.dependencies.joined(separator: ", ") ?? ""
        labels = ticket?.labels.joined(separator: "\n") ?? ""
    }

    static func validID(_ value: String) -> Bool {
        value.utf8.count <= 80 && value.range(of: #"^[A-Za-z0-9][A-Za-z0-9_-]*\z"#, options: .regularExpression) != nil
    }

    static func description(_ value: String) -> String {
        switch value {
        case "todo": "To do"
        case "inProgress": "In progress"
        default: value.capitalized
        }
    }

    static func matches(_ ticket: MobileTicket, query: String, showCompleted: Bool) -> Bool {
        guard showCompleted || ticket.status != "done" else { return false }
        return query.isEmpty || ([ticket.id, ticket.title, ticket.status, description(ticket.status),
                                 ticket.assignee ?? ""] + ticket.labels).contains { $0.localizedStandardContains(query) }
    }

    var dependencyIDs: [String] { dependencies.split { $0.isWhitespace || $0 == "," }.map(String.init) }
    var labelList: [String] {
        labels.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    var problem: String? {
        if !Self.validID(id) { return "Use 1–80 letters or digits, with hyphens or underscores after the first character." }
        if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || title.utf8.count > 1024 {
            return "Enter a title up to 1,024 bytes."
        }
        if details.utf8.count > 8192 { return "Shorten the description to 8,192 bytes." }
        if !parent.isEmpty && !Self.validID(parent) { return "Enter a valid parent ticket ID." }
        if dependencyIDs.count > 32 || !dependencyIDs.allSatisfy(Self.validID) { return "Use up to 32 valid dependency IDs." }
        if labelList.count > 16 || labelList.contains(where: { $0.utf8.count > 80 }) { return "Use up to 16 labels of 80 bytes each." }
        return nil
    }

    func request(for snapshot: MobileSnapshot) -> MobileRequest? {
        let action: MobileRequest.Action = source == nil ? .createTicket : .editTicket
        guard snapshot.actions.contains(action), source?.truncated != true, problem == nil,
              let token = source == nil ? snapshot.revision : revision else { return nil }
        var request = MobileRequest(id: UUID().uuidString, action: action, revision: token, ticketID: id)
        if source?.title != title { request.title = title }
        if source?.status != status { request.status = status }
        if (source?.details ?? "") != details { request.details = details }
        if (source?.parentID ?? "") != parent { request.parentID = parent }
        if (source?.dependencies ?? []) != dependencyIDs { request.dependencies = dependencyIDs }
        if (source?.labels ?? []) != labelList { request.labels = labelList }
        guard request.title != nil || request.status != nil || request.details != nil ||
              request.parentID != nil || request.dependencies != nil || request.labels != nil else { return nil }
        return request
    }
}

private struct TicketDetail: View {
    @Environment(MobileStore.self) private var store
    let id: String
    let scope: UUID
    @State private var response: MobileResponse?
    @State private var loading = true
    @State private var editing = false

    var body: some View {
        List {
            if let ticket = response?.ticket {
                Section {
                    Text(ticket.title).font(.title2.bold()).textSelection(.enabled)
                    LabeledContent("Status", value: TicketDraft.description(ticket.status))
                    if let owner = ticket.assignee {
                        if let thread = store.snapshot?.threads.first(where: { $0.id == owner }) {
                            NavigationLink(value: owner) { LabeledContent("Assigned to", value: thread.name) }
                        } else {
                            LabeledContent("Assigned to", value: owner)
                        }
                    }
                    if let text = ticket.details, !text.isEmpty { Text(text).textSelection(.enabled) }
                    if !ticket.labels.isEmpty { Text(ticket.labels.joined(separator: " · ")).foregroundStyle(.secondary) }
                    if ticket.truncated { Text("Shortened for mobile. Open on your Mac to edit.").font(.footnote) }
                }
                if let parent = ticket.parentID {
                    Section("Parent") { NavigationLink(parent) { TicketDetail(id: parent, scope: scope) } }
                }
                if !ticket.dependencies.isEmpty {
                    Section("Dependencies") {
                        ForEach(ticket.dependencies, id: \.self) { dependency in
                            NavigationLink(dependency) { TicketDetail(id: dependency, scope: scope) }
                        }
                    }
                }
            } else if loading {
                ProgressView("Loading ticket")
            } else {
                Text(store.errorMessage ?? "Couldn’t load this ticket.")
                Button("Retry") { Task { await load() } }
            }
        }
        .navigationTitle(id)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let ticket = response?.ticket, !ticket.truncated, response?.revision != nil,
               store.snapshot?.actions.contains(.editTicket) == true {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Edit") { editing = true }.disabled(loading || !store.canWrite || store.isWriting)
                }
            }
        }
        .task(id: id) { await load() }
        .refreshable { await load() }
        .sheet(isPresented: $editing, onDismiss: { Task { await load() } }) {
            NavigationStack {
                TicketEditor(draft: TicketDraft(ticket: response?.ticket, revision: response?.revision), scope: scope)
            }
        }
    }

    private func load() async {
        loading = true
        let result = await store.ticket(id, scopeID: scope)
        guard !Task.isCancelled, store.scopeID == scope else { return }
        response = result?.ticket?.id == id ? result : nil
        loading = false
    }
}

private struct TicketEditor: View {
    @Environment(MobileStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State var draft: TicketDraft
    let scope: UUID
    @State private var saving = false
    @State private var failure: String?

    var body: some View {
        Form {
            Section {
                if draft.source == nil {
                    TextField("Ticket ID", text: $draft.id).autocorrectionDisabled().textInputAutocapitalization(.never)
                } else {
                    LabeledContent("Ticket ID", value: draft.id)
                }
                TextField("Title", text: $draft.title)
                Picker("Status", selection: $draft.status) {
                    ForEach(TicketDraft.statuses, id: \.self) { Text(TicketDraft.description($0)).tag($0) }
                }
                TextField("Description", text: $draft.details, axis: .vertical).lineLimit(4...16)
            } footer: {
                Text("Saving commits changes to the project’s Git history. Choose Cancelled to close a ticket without deleting it.")
            }
            Section("Relationships") {
                TextField("Parent ticket ID", text: $draft.parent)
                TextField("Dependency IDs, comma separated", text: $draft.dependencies, axis: .vertical)
            }.textInputAutocapitalization(.never).autocorrectionDisabled()
            Section("Labels") {
                TextField("One label per line", text: $draft.labels, axis: .vertical).lineLimit(2...16)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
            }
            if let problem = draft.problem { Text(problem).font(.footnote) }
            if let failure { Text(failure).foregroundStyle(.red) }
        }
        .disabled(saving)
        .navigationTitle(draft.source == nil ? "New ticket" : "Edit ticket")
        .navigationBarTitleDisplayMode(.inline)
        .interactiveDismissDisabled()
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(saving) }
            ToolbarItem(placement: .confirmationAction) {
                let request = store.snapshot.flatMap { draft.request(for: $0) }
                Button("Save") {
                    guard let request else { return }
                    saving = true
                    Task {
                        defer { saving = false }
                        if await store.perform(request, scopeID: scope) {
                            dismiss()
                        } else {
                            failure = store.errorMessage ?? "Couldn’t confirm the save. Reload the ticket to check for changes."
                        }
                    }
                }.disabled(request == nil || saving || !store.canWrite || store.isWriting || store.scopeID != scope)
            }
        }
    }
}

import SwiftUI

struct ChatForm: Identifiable {
    let id = UUID()
    let scope: UUID
    let revision: String
    let thread: MobileThread?
    var queue = false

    func queueRequest(row: MobileQueued, revision: String, replacement: String?) -> MobileRequest? {
        guard queue, let thread, row.editable, replacement.map(Self.validText) ?? true else { return nil }
        return MobileRequest(id: UUID().uuidString, action: replacement == nil ? .removeQueued : .editQueued,
                             agentID: thread.id, revision: revision, text: replacement, queueID: row.id)
    }

    static func validText(_ value: String) -> Bool {
        value.utf8.count <= 8192 && !value.utf8.contains(0)
            && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func request(name: String, role: String, prompt: String, ticket: String,
                 model: MobileModel?, effort: String, fast: Bool) -> MobileRequest? {
        var request = MobileRequest(id: UUID().uuidString, action: thread == nil ? .dispatch : .selectModel,
                                    agentID: thread?.id, revision: revision)
        if thread == nil {
            let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, clean.count <= 100, clean.utf8.count <= 400,
                  !clean.utf8.contains(0), !clean.contains(where: \.isNewline),
                  Self.validText(prompt), ["worker", "coordinator", "subagent"].contains(role) else { return nil }
            request.name = clean
            request.role = role
            request.text = prompt
            if role != "subagent", !ticket.isEmpty { request.ticketID = ticket }
        } else if model == nil { return nil }
        if let model {
            request.model = model.id
            request.effort = model.efforts.contains(effort) ? effort : model.defaultEffort
            if model.supportsFast { request.fastMode = fast }
        }
        return request
    }
}

struct ChatManagement: View {
    @Environment(MobileStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let form: ChatForm
    @State private var name = ""
    @State private var role = "worker"
    @State private var prompt = ""
    @State private var ticket = ""
    @State private var modelID = ""
    @State private var effort = ""
    @State private var fast = false
    @State private var response: MobileResponse?
    @State private var editing: MobileQueued?
    @State private var replacement = ""
    @State private var removing: MobileQueued?
    @State private var loading = false
    @State private var failure: String?

    init(form: ChatForm) {
        self.form = form
        _modelID = State(initialValue: form.thread?.model ?? "")
        _effort = State(initialValue: form.thread?.effort ?? "")
        _fast = State(initialValue: form.thread?.fastMode ?? false)
    }

    private var model: MobileModel? { store.snapshot?.models.first { $0.id == modelID } }
    private var request: MobileRequest? {
        guard modelID.isEmpty || model != nil else { return nil }
        return form.request(name: name, role: role, prompt: prompt, ticket: ticket,
                            model: model, effort: effort, fast: fast)
    }

    var body: some View {
        NavigationStack {
            Form {
                if let failure {
                    Text(verbatim: failure).foregroundStyle(.red)
                }
                if form.queue {
                    queue
                } else {
                    if form.thread == nil { creation }
                    configuration
                }
            }
            .disabled(loading || store.isWriting)
            .navigationTitle(form.queue ? "Message queue" : form.thread == nil ? "New agent" : "Agent settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                if !form.queue {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(form.thread == nil ? "Create" : "Save") {
                            if let request { submit(request) }
                        }.disabled(!store.canWrite || request == nil || loading)
                    }
                }
            }
            .task { if form.queue { await loadQueue() } }
            .confirmationDialog("Remove this queued message?", isPresented: Binding(
                get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing
            ) { row in
                Button("Remove", role: .destructive) { edit(row, text: nil) }
            }
        }
    }

    private var creation: some View {
        Section("Assignment") {
            TextField("Agent name", text: $name)
            Picker("Role", selection: $role) {
                Text("Worker").tag("worker")
                Text("Coordinator").tag("coordinator")
                Text("Subagent").tag("subagent")
            }
            if role != "subagent" {
                Picker("Ticket", selection: $ticket) {
                    Text("None").tag("")
                    ForEach((store.snapshot?.tickets ?? []).filter {
                        $0.status == "todo" && $0.assignee == nil
                    }, id: \.id) {
                        Text(verbatim: $0.title).tag($0.id)
                    }
                }
            }
            TextField("What should this agent do?", text: $prompt, axis: .vertical).lineLimit(4...12)
            if name.count > 100 || prompt.utf8.count > 8192 {
                Text("Use up to 100 characters for the name and 8,192 bytes for the assignment.")
                    .font(.footnote).foregroundStyle(.red)
            }
        }
    }

    private var configuration: some View {
        Section("Configuration") {
            Picker("Model", selection: $modelID) {
                if form.thread == nil { Text("Project default").tag("") }
                else if model == nil { Text("Choose a model").tag(modelID) }
                ForEach(store.snapshot?.models ?? [], id: \.id) { Text(verbatim: $0.name).tag($0.id) }
            }
            .onChange(of: modelID) {
                effort = model?.defaultEffort ?? ""
                fast = false
            }
            if let model {
                if !model.efforts.isEmpty {
                    Picker("Effort", selection: $effort) {
                        if !model.efforts.contains(effort) { Text("Default").tag(effort) }
                        ForEach(model.efforts, id: \.self) { Text(verbatim: $0.capitalized).tag($0) }
                    }
                }
                if model.supportsFast { Toggle("Fast mode", isOn: $fast) }
            }
        }
    }

    @ViewBuilder private var queue: some View {
        if loading { ProgressView() }
        if let response {
            if response.queue?.isEmpty == true { Text("No queued user messages.") }
            ForEach(response.queue ?? [], id: \.id) { row in
                Section {
                    if editing?.id == row.id {
                        TextField("Message", text: $replacement, axis: .vertical).lineLimit(2...12)
                        Button("Save changes") { edit(row, text: replacement) }
                            .disabled(!store.canWrite || !ChatForm.validText(replacement))
                        Button("Cancel edit") { editing = nil }
                    } else {
                        Text(verbatim: row.text).textSelection(.enabled)
                        if row.editable, store.thread?.actions.contains(.editQueued) == true,
                           store.thread?.actions.contains(.removeQueued) == true {
                            HStack {
                                Button("Edit") { editing = row; replacement = row.text }
                                Spacer()
                                Button("Remove", role: .destructive) { removing = row }
                            }
                            .buttonStyle(.borderless)
                            .disabled(!store.canWrite || response.revision == nil || editing != nil)
                        } else {
                            Text("Read-only on mobile").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if response.truncated == true { Text("More messages are available on the Mac.") }
        }
        Button("Refresh queue") { Task { await loadQueue() } }.disabled(editing != nil)
    }

    private func loadQueue() async {
        guard let thread = form.thread, !loading else { return }
        loading = true
        response = await store.queue(for: thread.id, scopeID: form.scope)
        failure = response == nil ? store.errorMessage ?? "Couldn’t load the queue." : nil
        loading = false
    }

    private func edit(_ row: MobileQueued, text: String?) {
        guard let revision = response?.revision,
              let request = form.queueRequest(row: row, revision: revision, replacement: text) else { return }
        submit(request)
    }

    private func submit(_ request: MobileRequest) {
        guard !loading, store.scopeID == form.scope, store.canWrite else { return }
        loading = true
        Task {
            let saved = await store.perform(request, scopeID: form.scope)
            loading = false
            if saved {
                if form.queue {
                    editing = nil
                    response = nil
                    await loadQueue()
                } else { dismiss() }
            } else {
                failure = store.errorMessage ?? "Couldn’t save. Reopen to get the latest settings."
            }
        }
    }
}

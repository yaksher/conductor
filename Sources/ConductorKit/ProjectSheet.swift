import AppKit
import ConductorCore
import SwiftUI

struct ProjectSheet: View {
    let sheet: Sheet
    let project: ProjectWindow
    var body: some View {
        switch sheet {
        case .dispatch(let role, let parent, let tree, let ticket):
            DispatchSheet(project: project, role: role, parentID: parent, treeID: tree, ticketID: ticket)
        case .ticket(let ticket):
            if project.remoteMode { RemoteTicketSheet(ticket: ticket) }
            else { TicketSheet(project: project, ticket: ticket) }
        case .settings(let page): SettingsSheet(project: project, page: page)
        case .mobile: MobileControlSheet(project: project)
        case .search: SearchSheet(project: project)
        case .schedule(let schedule): ScheduleSheet(project: project, existing: schedule)
        case .preview(let file, let root): HTMLPreview(file: file, root: root)
        case .widget(let widget, let file, let review):
            WidgetRunSheet(project: project, widget: widget, file: file, review: review)
        case .localCommand(let command): LocalCommandSheet(project: project, command: command)
        case .diff(let workspace): ChangesSheet(project: project, workspace: workspace)
        case .message(let to): PostSheet(project: project, targetID: to)
        case .multiplayer: MultiplayerSheet(project: project)
        case .deleteMessage(let row, let queued):
            SheetForm(title: queued ? "Delete queued message?" : "Delete message?",
                      submit: "Delete", allowed: true, danger: true, action: {
                try await project.client.deleteMessage(row, queued: queued)
                project.didDelete(row)
            }) {
                Text(verbatim: row.text).lineLimit(4).foregroundStyle(Color.mutedInk)
                Text(queued ? "This cancels delivery and removes the message from local chat history." :
                     "This removes the message from local history and search. It can’t undo actions or remove context already sent to Codex.")
                if !row.files.isEmpty { Text("Attached files will stay on disk.") }
            }
        case .editMessage(let row, let queued):
            MessageEditSheet(project: project, row: row, queued: queued, text: row.text)
        case .freshSession(let agent):
            SheetForm(title: "Start a new Codex session?", submit: "Start New Session",
                      allowed: agent.canStartFreshSession, action: {
                if let thread = agent.threadID {
                    try await project.client.startFreshSession(agent.id, replacing: thread)
                }
            }) {
                Text("The next message to \(agent.name) will use a new Codex context with the latest project tools, prompts and shared memory.")
                Text("Previous messages stay in this chat. The model can look them up, but they won’t be replayed. Your worktree and tickets stay in place.")
                    .foregroundStyle(Color.mutedInk)
            }
        case .remove(let tree): RemoveSheet(project: project, tree: tree)
        }
    }
}

private struct MessageEditSheet: View {
    let project: ProjectWindow
    let row: TranscriptItem
    let queued: Bool
    @State var text: String

    var body: some View {
        let revised = text.trimmingCharacters(in: .whitespacesAndNewlines)
        SheetForm(title: queued ? "Edit queued message" : "Edit message",
                  submit: queued ? "Save Changes" : "Send Revision",
                  allowed: revised != row.text && (!revised.isEmpty || !row.files.isEmpty)) {
            if queued {
                try await project.client.editQueued(row.id, in: row.agentID, original: row.text, text: revised)
            } else {
                try await project.client.submit(revised, to: row.agentID, files: row.files, replyingTo: row.reply?.itemID)
            }
        } content: {
            Text(queued ? "Your message will keep its place in the queue." :
                 "This sends a new message. Earlier messages and completed actions stay unchanged.")
                .foregroundStyle(Color.mutedInk)
            MultilineEditor(text: $text, height: 180)
            if !row.files.isEmpty {
                Text("Attachments: " + row.files.map { $0.lastPathComponent }.joined(separator: ", "))
                    .font(.callout).lineLimit(3)
            }
        }
    }
}

struct SheetForm<Content: View>: View {
    var title: String
    var submit: String
    var allowed: Bool
    var danger: Bool = false
    var action: @MainActor () async throws -> Void
    @ViewBuilder var content: () -> Content
    @State private var busy = false
    @State private var problem: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            Text(title).font(.system(size: 19, weight: .semibold))
            content().disabled(busy)
            if let problem {
                Text(problem).font(.callout).foregroundStyle(Color.trouble).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 9) {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    .buttonStyle(FilledStyle(prominent: false)).disabled(busy)
                Button(submit) {
                    busy = true
                    problem = nil
                    Task { @MainActor in
                        defer { busy = false }
                        do { try await action(); dismiss() }
                        catch { problem = error.localizedDescription }
                    }
                }.keyboardShortcut(.defaultAction)
                    .buttonStyle(FilledStyle(danger: danger)).disabled(!allowed || busy)
            }
        }
        .padding(24).frame(width: 515)
        .background(Color.canvas)
        .interactiveDismissDisabled(busy)
    }
}

struct Labeled<Content: View>: View {
    let title: String
    @ViewBuilder var content: () -> Content
    init(_ title: String, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(Color.mutedInk)
            content()
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct MultilineEditor: View {
    @Binding var text: String
    var height: CGFloat
    var body: some View {
        PlainTextEditor(text: $text)
            .padding(6).frame(height: height)
            .background(Color.raised)
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.strongStroke, lineWidth: 1))
    }
}

struct ModelFields: View {
    var models: [ModelOption]
    @Binding var selection: ModelSelection
    var fallback = "Codex default"
    var selected: ModelOption? { models.first { $0.id == selection.model } }
    private var effort: Binding<String?> {
        Binding(get: {
            selection.effort.flatMap { selected?.efforts.contains($0) == true ? $0 : nil }
        }, set: { selection.effort = $0 })
    }
    var body: some View {
        HStack(spacing: 12) {
            Labeled("Model") {
                Picker("Model", selection: Binding(get: { selected?.id }, set: { id in
                    selection = ModelSelection(model: id)
                })) {
                    Text(fallback).tag(String?.none)
                    ForEach(models) { item in Text(item.name).tag(Optional(item.id)) }
                }.labelsHidden().frame(maxWidth: .infinity).disabled(models.isEmpty)
            }
            Labeled("Effort") {
                Picker("Effort", selection: effort) {
                    Text("Default").tag(String?.none)
                    ForEach(selected?.efforts ?? [], id: \.self) { effort in
                        Text(effort.readableEffort).tag(Optional(effort))
                    }
                }.labelsHidden().disabled(selected?.efforts.isEmpty != false)
            }.frame(maxWidth: 160)
        }
    }
}

private struct DispatchSheet: View {
    let project: ProjectWindow
    let role: AgentRole
    let parentID: String
    @State var treeID: String?
    @State var ticketID: String?
    @State private var name = ""
    @State private var prompt = ""
    @State private var target: String?
    @State private var machineID: String?
    @State private var model = ModelSelection()
    private var remoteMachines: [MultiplayerPeer] {
        let session = project.snapshot.multiplayer
        guard session.mode == .hosting, role == .worker, treeID == nil, target == nil else { return [] }
        return session.peers.filter { $0.id != session.machineID && $0.connected }
    }
    private var work: Ticket? { project.tickets.first { $0.id == ticketID } }
    private var parent: String { project.state.agents[parentID]?.name ?? "Conductor" }
    private var title: String {
        if work != nil { return "Assign ticket" }
        return "New \(role.rawValue)"
    }
    private var allowed: Bool {
        (target != nil || !name.clean.isEmpty || work != nil) && (role != .subagent || !prompt.clean.isEmpty) &&
            (machineID == nil || (work != nil || !prompt.clean.isEmpty) && remoteMachines.contains { $0.id == machineID })
    }

    var body: some View {
        SheetForm(title: title, submit: target != nil || machineID != nil ? "Assign" : "Create \(role.rawValue)", allowed: allowed, action: {
            if let target, let ticketID {
                try await project.client.assign(ticketID: ticketID, to: target, prompt: prompt, from: parentID)
                project.show(target)
            } else {
                let title = name.clean.isEmpty ? String((work?.title ?? "").prefix(100)) : name
                if let machineID {
                    let worker = try await project.client.delegate(
                        Assignment(name: title, prompt: prompt, parentID: parentID, ticketID: ticketID), machineID: machineID)
                    project.toast("Dispatched " + worker.name)
                    return
                }
                let assignment = Assignment(name: title, prompt: prompt, role: role, parentID: parentID,
                                            workspaceID: treeID, ticketID: ticketID, model: model)
                let worker = try await project.client.delegate(assignment)
                if role == .subagent && parentID == Agent.mainID {
                    project.show(parentID)
                    project.toast("Dispatched " + worker.name)
                } else { project.show(worker.id) }
            }
        }) {
            if let work {
                Labeled("Ticket") { Text(work.title).fontWeight(.medium).lineLimit(2) }
                Labeled("Assign to") {
                    Picker("Assign to", selection: $target) {
                        Text("New worker").tag(String?.none)
                        ForEach(project.state.orderedAgents.filter { $0.role == .worker && !$0.retired }) {
                            Text($0.name).tag(Optional($0.id))
                        }
                    }.labelsHidden()
                }
            }
            if target == nil {
                Labeled("Name") {
                    TextField(work?.title ?? "\(role.title) name", text: $name).textFieldStyle(.roundedBorder)
                }
                if !remoteMachines.isEmpty || machineID != nil {
                    Labeled("Machine") {
                        Picker("Machine", selection: $machineID) {
                            Text("This Mac").tag(String?.none)
                            ForEach(remoteMachines) { machine in Text(machine.name).tag(Optional(machine.id)) }
                            if let machineID, !remoteMachines.contains(where: { $0.id == machineID }) {
                                Text("Selected machine disconnected").tag(Optional(machineID))
                            }
                        }.labelsHidden()
                    }
                }
                if role == .worker && machineID == nil {
                    Labeled("Worktree") {
                        Picker("Worktree", selection: $treeID) {
                            Text("New isolated branch from HEAD").tag(String?.none)
                            ForEach(project.state.workspaces) { tree in
                                Text("Share · \(tree.name)").tag(Optional(tree.id))
                            }
                        }.labelsHidden()
                    }
                } else if machineID != nil {
                    Text("The selected Mac creates a worktree from the shared base and uses its own model, account, and permissions.")
                        .font(.callout).foregroundStyle(Color.mutedInk)
                } else if role == .subagent && parentID == Agent.mainID {
                    Labeled("Inspect") {
                        Picker("Inspect", selection: $treeID) {
                            Text("Main checkout").tag(String?.none)
                            ForEach(project.state.workspaces) { tree in
                                Text(tree.name).tag(Optional(tree.id))
                            }
                        }.labelsHidden()
                    }
                    Label("Read-only task. The answer appears in the main chat with its model name.", systemImage: role.symbol)
                        .font(.callout).foregroundStyle(Color.mutedInk).fixedSize(horizontal: false, vertical: true)
                } else {
                    Label(role == .subagent ? "One task in \(parent)’s worktree. The result returns to \(parent)." :
                              "Read-only Codex shell with access to all project threads.", systemImage: role.symbol)
                        .font(.callout).foregroundStyle(Color.mutedInk)
                }
                if machineID == nil {
                    let enabled = project.snapshot.models
                    let preferred = project.state.settings.selection(for: role, models: project.snapshot.allModels)
                    let name = (enabled.first { $0.id == preferred.model } ?? ModelOption.automatic(in: enabled))?.name
                    ModelFields(models: enabled, selection: $model,
                                fallback: name.map { "Default · " + $0 } ?? "Project default")
                }
            }
            Labeled(work == nil ? (role == .subagent || machineID != nil ? "Task" : "Initial task (optional)") :
                    "Additional instructions (optional)") {
                MultilineEditor(text: $prompt, height: 106)
            }
            if role == .worker && machineID == nil {
                Text("Workers start from committed files. Assignments create or update a Git ticket in the main checkout.")
                    .font(.callout).foregroundStyle(Color.mutedInk).fixedSize(horizontal: false, vertical: true)
            }
        }.onChange(of: target) { _, newValue in
            if newValue != nil { machineID = nil }
        }
    }
}

private struct RemoteTicketSheet: View {
    let ticket: Ticket
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text(ticket.title).font(.title2.weight(.semibold))
            Text("\(ticket.id) · \(ticket.status.title)").font(.callout).foregroundStyle(Color.mutedInk)
                .textSelection(.enabled)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: ticket.details).textSelection(.enabled)
                    if let parent = ticket.parentID { Text("Parent: \(parent)") }
                    if !ticket.dependencies.isEmpty { Text("Depends on: \(ticket.dependencies.joined(separator: ", "))") }
                    if !ticket.labels.isEmpty { Text(ticket.labels.map { "#" + $0 }.joined(separator: " ")) }
                    if let assignee = ticket.assignee { Text("Assigned to: \(assignee)") }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 320)
            HStack {
                Text("The host manages this ticket.").foregroundStyle(Color.mutedInk)
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.padding(22).frame(width: 490).background(Color.canvas)
    }
}

private struct TicketSheet: View {
    let project: ProjectWindow
    @State var ticket: Ticket
    @State private var dependencies = ""
    @State private var tags = ""
    @State private var ready = false
    private var isNew: Bool { !project.tickets.contains { $0.id == ticket.id } }

    var body: some View {
        SheetForm(title: isNew ? "New ticket" : "Edit ticket", submit: "Save & commit", allowed: !ticket.title.clean.isEmpty, action: {
            ticket.dependencies = split(dependencies)
            ticket.labels = split(tags)
            try await project.client.saveTickets([ticket])
            project.toast("Ticket committed")
        }) {
            Labeled("Title") { TextField("What needs to change?", text: $ticket.title).textFieldStyle(.roundedBorder) }
            HStack {
                Labeled("ID") {
                    TextField("Ticket ID", text: $ticket.id).font(.callout.monospaced())
                        .textFieldStyle(.roundedBorder).disabled(!isNew)
                }
                Labeled("Status") {
                    Picker("Status", selection: $ticket.status) {
                        ForEach(TicketStatus.allCases, id: \.self) { state in Text(state.title).tag(state) }
                    }.labelsHidden()
                }.frame(maxWidth: 184)
            }
            Labeled("Details and acceptance criteria") { MultilineEditor(text: $ticket.details, height: 107) }
            Labeled("Parent") {
                Picker("Parent", selection: $ticket.parentID) {
                    Text("Top-level ticket").tag(String?.none)
                    ForEach(project.tickets.filter { $0.id != ticket.id }) { task in
                        Text("\(task.title) · \(task.id)").tag(Optional(task.id))
                    }
                }.labelsHidden()
            }
            HStack {
                Labeled("Depends on") {
                    TextField("Ticket IDs, comma separated", text: $dependencies).textFieldStyle(.roundedBorder)
                }
                Labeled("Labels") { TextField("ui, tests", text: $tags).textFieldStyle(.roundedBorder) }
            }
            Text("Saves .conductor/tasks/\(ticket.id).json on \(project.branch.isEmpty ? "the current branch" : project.branch).")
                .font(.callout).foregroundStyle(Color.mutedInk).lineLimit(2).truncationMode(.middle)
        }.onAppear {
            guard !ready else { return }
            dependencies = ticket.dependencies.joined(separator: ", ")
            tags = ticket.labels.joined(separator: ", ")
            ready = true
        }
    }

    private func split(_ value: String) -> [String] {
        value.split(separator: ",").map { String($0).clean }.filter { !$0.isEmpty }
    }
}

private struct PostSheet: View {
    var project: ProjectWindow
    @State var targetID: String?
    @State private var text = ""
    @State private var tags = ""
    var body: some View {
        SheetForm(title: "Post to the board", submit: targetID == nil ? "Post" : "Post and steer", allowed: !text.clean.isEmpty,
                  action: { try await project.client.post(text, tags: tags.split { $0 == "," || $0.isWhitespace }.map(String.init),
                                                         recipient: targetID) }) {
            Labeled("Recipient") {
                Picker("Recipient", selection: $targetID) {
                    Text("Everyone · post only").tag(String?.none)
                    let directory = project.snapshot.multiplayer.agents
                    let connected = Set(project.snapshot.multiplayer.peers.filter(\.connected).map(\.id))
                    let local = project.visibleAgents.filter { !$0.retired }
                    ForEach(local) {
                        Text("\($0.name) · \($0.role.title)").tag(Optional($0.id))
                    }
                    ForEach(directory.filter { agent in
                        connected.contains(agent.machineID) && !local.contains { $0.id == agent.id }
                    }) { agent in
                        let machine = project.snapshot.multiplayer.peers.first { $0.id == agent.machineID }?.name ?? agent.machineID
                        Text("\(agent.name) · \(agent.role.title) · \(machine)").tag(Optional(agent.path))
                    }
                }.labelsHidden()
            }
            Labeled("Message") { MultilineEditor(text: $text, height: 124) }
            Labeled("Tags") { TextField("build, release", text: $tags).textFieldStyle(.roundedBorder) }
            Text("Posts are visible to all project agents. Choosing a recipient also steers their current turn or queues a message.")
                .font(.callout).foregroundStyle(Color.mutedInk).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct RemoveSheet: View {
    let project: ProjectWindow
    let tree: Workspace
    var body: some View {
        SheetForm(title: "Remove \(tree.name)?", submit: "Remove worktree", allowed: true, danger: true, action: {
            try await project.client.removeWorkspace(tree.id)
            project.show(Agent.mainID)
        }) {
            Text("This removes the clean checkout and ends its threads. The Git branch and local message history will remain available. Any local changes or untracked files will prevent removal.")
                .fixedSize(horizontal: false, vertical: true)
            Text(tree.git.path.path).font(.callout.monospaced()).textSelection(.enabled)
        }
    }
}

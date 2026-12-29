import AppKit
import ConductorCore

private extension String {
    var clean: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var words: [String] { split { $0.isWhitespace || $0 == "," }.map(String.init) }
    var previewLine: String { prefix(90).split(whereSeparator: \.isWhitespace).joined(separator: " ") }
}

@MainActor private final class Menu: NSObject {
    private let menu = NSMenu()
    private var choices = [() -> Void]()
    private var selection: Int?

    func add(_ title: String, _ action: @escaping () -> Void) {
        let item = menu.addItem(withTitle: title, action: #selector(pick), keyEquivalent: "")
        item.target = self
        item.tag = choices.count
        choices.append(action)
    }

    @objc private func pick(_ item: NSMenuItem) { selection = item.tag }

    func show() {
        // Let tracking finish before presenting another menu or a modal form.
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        if let selection { choices[selection]() }
    }
}

extension Desktop {
    func performAction(_ action: Action) {
        let agent = view.current
        switch action {
        case .send: view.send?(true)
        case .message(let row): message(row)
        case .search: search()
        case .more: more()
        case .pause:
            guard let engine else { return }
            let paused = !view.snapshot.state.paused
            run { await engine.setProjectPaused(paused) }
        case .stop, .control:
            guard let engine, view.editable else { return }
            let command: AgentControl
            if case .stop = action { command = .stop }
            else { command = agent.paused ? .resume : .pause }
            run { try await engine.control(agent.id, command) }
        case .model:
            guard let engine, view.editable, let model = chooseModel(agent.model) else { return }
            run { try await engine.selectModel(model, for: agent.id) }
        case .attach:
            guard view.editable else { return }
            let panel = NSOpenPanel()
            panel.allowsMultipleSelection = true
            panel.prompt = "Attach"
            guard panel.runModal() == .OK, view.selected == agent.id else { return }
            for url in panel.urls where !view.files.contains(url) { view.files.append(url) }
            window.makeFirstResponder(view.input)
            view.refresh()
        case .removeFile:
            let menu = Menu()
            for file in view.files {
                menu.add("Remove " + file.path) { [self] in
                    view.files.removeAll { $0 == file }
                    view.refresh()
                }
            }
            if view.files.count > 1 {
                menu.add("Remove All") { [self] in view.files.removeAll(); view.refresh() }
            }
            menu.show()
        case .addAgent: addAgent()
        case .review:
            guard let engine, let pending = view.snapshot.approvals.first else { return }
            review(pending, engine: engine)
        case .queue: queue(agent)
        case .usage: usage()
        case .tickets: tickets()
        case .board: board()
        default: break
        }
    }

    private func more() {
        let menu = Menu()
        let agent = view.current
        menu.add("Projects…") { [self] in view.action?(.projects) }
        menu.add(view.sidebar ? "Hide Sidebar" : "Show Sidebar") { [self] in view.action?(.sidebar) }
        menu.add("Switch Thread…") { [self] in
            let list = Menu()
            for thread in view.threads { list.add(thread.path) { [self] in showThread(thread.id) } }
            list.show()
        }
        if let path = view.snapshot.state.workspace(for: agent)?.git.path ?? location?.root {
            menu.add("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([path]) }
        }
        if let engine {
            if view.snapshot.connection != .ready {
                menu.add("Account and Connection…") { [self] in view.action?(.retry) }
            }
            menu.add("Usage…") { [self] in usage() }
            menu.add("Tickets…") { [self] in tickets() }
            menu.add("Message Board…") { [self] in board() }
            menu.add("New Agent…") { [self] in addAgent() }
            for pending in view.snapshot.approvals {
                let path = view.snapshot.state.agents[pending.agentID]?.path ?? pending.agentID
                menu.add("Review · \(path) · \(pending.request.title.previewLine)…") { [self] in
                    review(pending, engine: engine)
                }
            }
            if view.editable {
                menu.add(agent.paused ? "Resume Thread" : "Pause Thread") { [self] in performAction(.control) }
                menu.add("Edit Last Message…") { [self] in editLastMessage() }
                if agent.canStartFreshSession, let thread = agent.threadID {
                    menu.add("Start Fresh Session…") { [self] in
                        guard Dialog("Start a fresh session for \(agent.name)?",
                                     "Earlier messages remain in this chat. The next message starts a new Codex context.")
                            .confirm("Start Fresh Session") else { return }
                        run { try await engine.startFreshSession(agent.id, replacing: thread) }
                    }
                }
            }
        } else if view.preview {
            menu.add("Refresh History") { [self] in view.action?(.retry) }
        }
        menu.show()
    }

    func editLastMessage() {
        guard let engine, view.editable, view.input.string.isEmpty, view.files.isEmpty else { return }
        let id = view.selected
        run { [self] in
            let item = try await engine.lastUserMessage(in: id)
            guard self.engine === engine, view.selected == id, view.editable, view.input.string.isEmpty,
                  view.files.isEmpty, NSApp.modalWindow == nil else { return }
            guard let item, item.canReply else { notify("No message to edit"); return }
            edit(item, queued: view.current.queue.contains { $0.id == item.id }, engine: engine)
        }
    }

    private func edit(_ row: TranscriptItem, queued: Bool, engine: ProjectEngine) {
        let dialog = Dialog(queued ? "Edit queued message" : "Edit message",
                            queued ? "This keeps its place in the queue." : "A revision sends a new message and keeps the original.")
        let input = dialog.text(row.text, edit: true)
        dialog.label(row.files.map(\.path).joined(separator: "\n"))
        guard dialog.show([queued ? "Save Changes" : "Send Revision"]) == 0 else { return }
        let text = input.string.clean
        guard text != row.text else { notify("No changes"); return }
        run {
            if queued { try await engine.editQueued(row.id, in: row.agentID, original: row.text, text: text) }
            else { try await engine.submit(text, to: row.agentID, files: row.files, replyingTo: row.reply?.itemID) }
        }
    }

    private func queue(_ agent: Agent) {
        guard let engine else { return }
        let menu = Menu()
        let messages = agent.queue.filter { agent.id != Agent.mainID || !view.filtered || $0.isForUser }
        guard !messages.isEmpty else { notify("No queued messages"); return }
        for entry in messages {
            menu.add("\(entry.origin.rawValue.capitalized) · \(entry.text.previewLine)…") { [self] in
                let dialog = Dialog("Queued for " + agent.name)
                dialog.text(entry.text)
                dialog.label(entry.files.map(\.path).joined(separator: "\n"))
                let actions = entry.origin == .user ? ["Remove…", "Edit…"] : ["Remove…"]
                switch dialog.show(actions, close: "Close", cautious: true) {
                case 0:
                    guard Dialog("Remove this queued message?", "This cancels delivery if it’s still queued.")
                        .confirm("Remove") else { return }
                    run { try await engine.removeQueued(entry.id, from: agent.id) }
                case 1:
                    var row = TranscriptItem(id: entry.id, agentID: agent.id, kind: .user, text: entry.text)
                    row.files = entry.files
                    edit(row, queued: true, engine: engine)
                default: break
                }
            }
        }
        menu.show()
    }

    private func message(_ row: TranscriptItem) {
        let menu = Menu()
        let text = [row.text, row.detail ?? ""].filter { !$0.isEmpty }.joined(separator: "\n\n")
        menu.add("Copy Message") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(row.text.isEmpty ? text : row.text, forType: .string)
        }
        menu.add("View Details…") { [self] in details(row) }
        if let linked = row.linkedAgent, view.threads.contains(where: { $0.id == linked }) {
            menu.add("Go to Sender") { [self] in showThread(linked) }
        }
        if let engine, view.editable, row.agentID == view.selected {
            let queued = view.current.queue.contains { $0.id == row.id && $0.origin == .user }
            if row.canReply {
                menu.add("Reply…") { [self] in
                    let dialog = Dialog("Reply to message")
                    dialog.text(row.text, height: 90)
                    let answer = dialog.text("", edit: true)
                    guard dialog.show(["Send Reply"]) == 0 else { return }
                    let body = answer.string
                    run { try await engine.submit(body, to: row.agentID, replyingTo: row.id) }
                }
                if row.kind == .user {
                    menu.add(queued ? "Edit Queued Message…" : "Edit and Resend…") { [self] in
                        edit(row, queued: queued, engine: engine)
                    }
                }
            }
            if !row.streaming, [.user, .assistant, .update].contains(row.kind) {
                menu.add("Delete Message…") { [self] in
                    let detail = queued ? "This also cancels its queued delivery." : "This removes the message from history. Actions already taken remain in effect."
                    let dialog = Dialog("Delete this message?", detail)
                    dialog.text(text, height: 95)
                    guard dialog.confirm("Delete") else { return }
                    run { try await engine.deleteMessage(row.id, in: row.agentID, sequence: row.sequence, queued: queued) }
                }
            }
        }
        if let location {
            for file in ProjectArtifact.extract(from: row, state: view.snapshot.state, location: location) {
                menu.add("Show in Finder · " + file.name) { [self] in
                    guard let url = file.availableURL else { notify("File unavailable"); return }
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
                if file.isDocument {
                    menu.add("Open · " + file.name) { [self] in
                        guard let url = file.documentURL, NSWorkspace.shared.open(url) else { notify("Can’t open this file"); return }
                    }
                }
            }
        }
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            var seen = Set<URL>()
            for match in detector.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let url = match.url, let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
                      url.user == nil, url.password == nil, seen.insert(url).inserted else { continue }
                menu.add("Open · " + url.absoluteString.previewLine + "…") { [self] in
                    let dialog = Dialog("Open in browser?")
                    dialog.text(url.absoluteString, height: 85)
                    if dialog.confirm("Open"), !NSWorkspace.shared.open(url) { notify("Can’t open this link") }
                }
            }
        }
        menu.show()
    }

    private func details(_ row: TranscriptItem) {
        let dialog = Dialog(row.author?.name ?? row.kind.rawValue.capitalized, row.timestamp.formatted())
        var lines = [row.text, row.detail ?? "", row.producingModel ?? ""] + row.files.map(\.path)
        if let quote = row.reply, quote.canDisplay(in: row.agentID) {
            lines.insert("↪ \(quote.authorName)\n\(quote.excerpt)", at: 0)
        }
        dialog.text(lines.filter { !$0.isEmpty }.joined(separator: "\n\n"), height: 350)
        if dialog.show(["Message Actions…"], close: "Close") == 0 {
            // Unwind the details dialog before tracking another contextual menu.
            run { [self] in message(row) }
        }
    }

    private func search() {
        let agent = view.current
        let dialog = Dialog("Search " + agent.name)
        let input = dialog.field("Words to find")
        guard dialog.show(["Search"]) == 0, !input.stringValue.clean.isEmpty else { return }
        let query = input.stringValue.clean
        let filtered = agent.id == Agent.mainID && view.filtered
        let engine = self.engine, reader = self.reader
        run { [self] in
            let rows: [TranscriptItem]
            if let engine { rows = try await engine.search(query, agentID: agent.id, forUserOnly: filtered) }
            else if let reader { rows = try await reader.search(query, agent: agent.id, filtered: filtered) }
            else { rows = Array(view.items.items.lazy.filter { $0.text.localizedCaseInsensitiveContains(query) }.prefix(35)) }
            guard self.engine === engine, self.reader === reader, view.selected == agent.id,
                  filtered == (agent.id == Agent.mainID && view.filtered) else { return }
            guard !rows.isEmpty else { notify("No messages found"); return }
            let menu = Menu()
            for row in rows {
                menu.add("\(row.timestamp.formatted()) · \(row.text.previewLine)") { [self] in details(row) }
            }
            menu.show()
        }
    }
}

private extension Desktop {
    func chooseModel(_ current: ModelSelection) -> ModelSelection? {
        let models = view.snapshot.models
        guard !models.isEmpty else { notify("Connect to load available models"); return nil }
        let choose = Dialog("Model for the next turn")
        let selected = models.firstIndex { $0.id == current.model }
        let list = choose.picker(["Automatic"] + models.map(\.id), selected: (selected ?? -1) + 1)
        guard choose.show(["Continue"]) == 0 else { return nil }
        let i = list.indexOfSelectedItem - 1
        let explicit = models.indices.contains(i) ? models[i] : nil
        guard let option = explicit ?? ModelOption.automatic(in: models) else { return nil }
        let dialog = Dialog(option.name, option.id)
        dialog.label("Reasoning effort")
        let efforts = option.efforts
        let effort = dialog.picker(["Default"] + efforts, selected: (efforts.firstIndex { $0 == current.effort } ?? -1) + 1)
        var speed: NSPopUpButton?
        if option.supportsFast == true {
            dialog.label("Speed")
            speed = dialog.picker(["Default", "Standard", "Fast"], selected: current.fastMode.map { $0 ? 2 : 1 } ?? 0)
        }
        guard dialog.show(["Apply"]) == 0 else { return nil }
        let index = effort.indexOfSelectedItem - 1
        let fast = speed?.indexOfSelectedItem ?? 0
        return ModelSelection(model: explicit?.id, effort: efforts.indices.contains(index) ? efforts[index] : nil,
                              fastMode: fast == 0 ? nil : fast == 2)
    }

    var activeAgents: [Agent] {
        let state = view.snapshot.state
        return state.orderedAgents.filter { !$0.retired && state.isCurrentMember($0) }
    }

    func addAgent(ticket: Ticket? = nil) {
        guard let engine else { return }
        let menu = Menu()
        let parent = view.current
        func offer(_ role: AgentRole, under agent: Agent) {
            menu.add("\(role.title) under \(agent.path)…") { [self] in
                createAgent(role, parent: agent, ticket: ticket, engine: engine)
            }
        }
        let lead = !parent.retired && parent.role.isCoordinator ? parent : view.snapshot.state.conductor
        offer(.worker, under: lead)
        offer(.coordinator, under: lead)
        if ticket == nil {
            let source = !parent.retired && parent.role.canSpawnSubagents ? parent : view.snapshot.state.conductor
            offer(.subagent, under: source)
        }
        menu.show()
    }

    func createAgent(_ role: AgentRole, parent: Agent, ticket: Ticket?, engine: ProjectEngine) {
        let dialog = Dialog("New " + role.title, "Reports to " + parent.path)
        let name = dialog.field("Name", ticket?.title ?? "")
        let workspaces = view.snapshot.state.workspaces
        var tree: NSPopUpButton?
        if role == .worker || (role == .subagent && parent.role == .conductor) {
            dialog.label("Workspace")
            let fallback = role == .worker ? "Create a new worktree" : "Project checkout"
            tree = dialog.picker([fallback] + workspaces.map { $0.name + " · " + $0.id })
        }
        if let ticket { dialog.label("Assign ticket " + ticket.id) }
        dialog.label(role == .subagent ? "One-shot task" : "Assignment (optional)")
        let prompt = dialog.text("", edit: true, height: 115)
        let custom = dialog.check("Choose a model before creating")
        guard dialog.show(["Create"]) == 0 else { return }
        var model = ModelSelection()
        if custom.state == .on {
            guard let choice = chooseModel(.init()) else { return }
            model = choice
        }
        let index = (tree?.indexOfSelectedItem ?? 0) - 1
        let assignment = Assignment(name: name.stringValue, prompt: prompt.string, role: role, parentID: parent.id,
                                    workspaceID: workspaces.indices.contains(index) ? workspaces[index].id : nil,
                                    ticketID: ticket?.id, model: model)
        let selected = view.selected
        guard self.engine === engine, !view.loading else { return }
        run(creatingAgent: true) { [self] in
            let agent = try await engine.delegate(assignment)
            guard self.engine === engine, view.selected == selected else { return }
            showThread(agent.id)
        }
    }

    func tickets() {
        guard let engine else { return }
        run { [self] in
            try await engine.refreshTickets()
            let tickets = await engine.snapshot().tickets
            guard self.engine === engine else { return }
            let ready = Set(TicketStore.ready(in: tickets).map(\.id))
            let menu = Menu()
            menu.add("New Ticket…") { [self] in editTicket(nil, engine: engine) }
            for ticket in tickets {
                let status = ready.contains(ticket.id) ? "ready" : ticket.status.rawValue
                menu.add("[\(status)] \(ticket.id) · \(ticket.title.previewLine)…") { [self] in
                    editTicket(ticket, engine: engine)
                }
            }
            menu.show()
        }
    }

    func editTicket(_ original: Ticket?, engine: ProjectEngine) {
        var ticket = original ?? Ticket(title: "")
        let dialog = Dialog(original?.id ?? "New ticket", "Saving records a Git commit in the project.")
        let id = original == nil ? dialog.field("ID", ticket.id) : nil
        let title = dialog.field("Title", ticket.title)
        let details = dialog.text(ticket.details, edit: true, height: 125)
        let statuses = TicketStatus.allCases
        let status = dialog.picker(statuses.map(\.rawValue), selected: statuses.firstIndex(of: ticket.status) ?? 0)
        let parent = dialog.field("Parent ticket", ticket.parentID ?? "")
        let dependencies = dialog.field("Dependencies", ticket.dependencies.joined(separator: ", "))
        let labels = dialog.field("Labels", ticket.labels.joined(separator: ", "))
        if let assignee = ticket.assignee {
            dialog.label("Assigned to " + (view.snapshot.state.agents[assignee]?.path ?? assignee))
        }
        let canAssign = ![.done, .cancelled].contains(ticket.status)
        guard let choice = dialog.show(canAssign ? ["Save", "Save and Assign…"] : ["Save"]) else { return }
        ticket.id = id?.stringValue.clean ?? ticket.id
        ticket.title = title.stringValue.clean
        ticket.details = details.string
        ticket.status = statuses[status.indexOfSelectedItem]
        ticket.parentID = parent.stringValue.clean.isEmpty ? nil : parent.stringValue.clean
        ticket.dependencies = dependencies.stringValue.words
        ticket.labels = labels.stringValue.words
        run { [self] in
            let saved = try await engine.saveTickets([ticket])
            guard self.engine === engine, let result = saved.first else { return }
            notify("Saved " + result.id)
            guard choice == 1, ![.done, .cancelled].contains(result.status) else { return }
            let menu = Menu()
            menu.add("Assign to New Agent…") { [self] in addAgent(ticket: result) }
            for agent in activeAgents where agent.role == .worker || agent.role == .coordinator {
                menu.add("Assign to " + agent.path) { [self] in
                    guard Dialog("Assign \(result.id) to \(agent.name)?", result.title).confirm("Assign") else { return }
                    run { try await engine.assign(ticketID: result.id, to: agent.id) }
                }
            }
            menu.show()
        }
    }

    func board(query: String = "", before: Int64 = .max) {
        guard let engine else { return }
        run { [self] in
            let posts = try await engine.posts(before: before, query: query)
            guard self.engine === engine else { return }
            let dialog = Dialog("Message board", "All posts, including direct messages, are public to the project.")
            let text = posts.map { post in
                let sender = post.author?.name ?? post.sender
                let recipient = post.recipient.map { " → " + $0 } ?? ""
                let tags = post.tags.map { "#" + $0 }.joined(separator: " ")
                return "\(sender)\(recipient) · \(post.timestamp.formatted())  \(tags)\n\(post.text)"
            }
            dialog.text(text.isEmpty ? "No posts found." : text.joined(separator: "\n\n"), height: 300)
            let search = dialog.field("Filter messages", query)
            var actions = ["New Post…", "Search"]
            if posts.count == 100 { actions.append("Older") }
            switch dialog.show(actions, close: "Close") {
            case 0: composePost(engine)
            case 1: board(query: search.stringValue.clean)
            case 2:
                if let oldest = posts.map(\.sequence).min() { board(query: query, before: oldest) }
            default: break
            }
        }
    }

    func composePost(_ engine: ProjectEngine) {
        let dialog = Dialog("New board post", "Direct messages are public and can start an agent’s turn.")
        let agents = activeAgents
        let recipient = dialog.picker(["Message board"] + agents.map { "Direct to " + $0.path })
        let message = dialog.text("", edit: true)
        let tags = dialog.field("Tags")
        guard dialog.show(["Post"]) == 0 else { return }
        let i = recipient.indexOfSelectedItem - 1
        let target = agents.indices.contains(i) ? agents[i].id : nil
        let body = message.string, labels = tags.stringValue.words
        run { [self] in
            try await engine.post(body, tags: labels, recipient: target)
            if self.engine === engine { board() }
        }
    }

    func usage(force: Bool = false) {
        guard let engine else { return }
        run { [self] in
            await engine.refreshUsage(force: force)
            await engine.refreshDailyUsage()
            let account = await engine.snapshot().account
            guard self.engine === engine else { return }
            guard let account else { notify("Connect to Codex to view account usage"); return }
            let identity = [account.email, account.plan, account.workspace].compactMap { $0 }.joined(separator: " · ")
            let dialog = Dialog("Account usage", identity)
            if account.windows.isEmpty { dialog.label("No limits available.") }
            for limit in account.windows {
                let reset = limit.resets.map { " · Resets " + $0.formatted() } ?? ""
                dialog.label("\(limit.name ?? limit.id.bucket) · \(limit.id.slot) · \(limit.remaining)% remaining" + reset)
            }
            if case .loaded(let days) = account.tokens {
                dialog.label("Daily tokens (UTC)")
                let format = Date.ISO8601FormatStyle().year().month().day()
                dialog.text(days.reversed().map { $0.id.formatted(format) + "    " + $0.count.formatted() }
                    .joined(separator: "\n"), height: 150)
            }
            if dialog.show(["Refresh"], close: "Close") == 0 { usage(force: true) }
        }
    }
}

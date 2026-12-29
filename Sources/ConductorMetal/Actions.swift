import AppKit
import ConductorCore

private extension String {
    var clean: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var words: [String] { split { $0.isWhitespace || $0 == "," }.map(String.init) }
    var previewLine: String { prefix(90).split(whereSeparator: \.isWhitespace).joined(separator: " ") }
}

@MainActor final class Menu: NSObject {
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
        case .tickets: showPage(.tickets)
        case .board: showPage(.board)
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
            menu.add("Tickets…") { [self] in showPage(.tickets) }
            menu.add("Message Board…") { [self] in showPage(.board) }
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

    func edit(_ row: TranscriptItem, queued: Bool, engine: ProjectEngine) {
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

extension Desktop {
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

    func createAgent(_ role: AgentRole, parent: Agent, ticket: Ticket?, engine: ProjectEngine, workspaceID: String? = nil) {
        let dialog = Dialog("New " + role.title, "Reports to " + parent.path)
        let name = dialog.field("Name", ticket?.title ?? "")
        let workspaces = view.snapshot.state.workspaces
        var tree: NSPopUpButton?
        if role == .worker || (role == .subagent && parent.role == .conductor) {
            dialog.label("Workspace")
            let fallback = role == .worker ? "Create a new worktree" : "Project checkout"
            tree = dialog.picker([fallback] + workspaces.map { $0.name + " · " + $0.id }, selected: (workspaces.firstIndex { $0.id == workspaceID } ?? -1) + 1)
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

    func editTicket(_ original: Ticket?, parentID: String? = nil, engine: ProjectEngine) {
        guard self.engine === engine, view.canManagePages else { return }
        var ticket = original ?? Ticket(title: "", parentID: parentID)
        let dialog = Dialog(original?.id ?? "New ticket", "Saving records a Git commit in the project.")
        let id = original == nil ? dialog.field("ID", ticket.id) : nil
        let title = dialog.field("Title", ticket.title)
        let details = dialog.text(ticket.details, edit: true, height: 125)
        let statuses = TicketStatus.allCases
        let status = dialog.picker(statuses.map(\.title), selected: statuses.firstIndex(of: ticket.status) ?? 0)
        let parent = dialog.field("Parent ticket", ticket.parentID ?? "")
        let dependencies = dialog.field("Dependencies", ticket.dependencies.joined(separator: ", "))
        let labels = dialog.field("Labels", ticket.labels.joined(separator: ", "))
        if let assignee = ticket.assignee {
            dialog.label("Assigned to " + (view.snapshot.state.agents[assignee]?.path ?? assignee))
        }
        let canAssign = ![.done, .cancelled].contains(ticket.status)
        guard let choice = dialog.show(canAssign ? ["Save", "Save and Assign…"] : ["Save"]) else { return }
        guard self.engine === engine, view.canManagePages else { return }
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

    func composePost(_ engine: ProjectEngine, to id: String? = nil) {
        let dialog = Dialog("New board post", "Direct messages are public and can start an agent’s turn.")
        let directory = view.snapshot.multiplayer
        let agents = activeAgents.map { (id: $0.id, path: $0.path) } + directory.agents.filter { entry in
            entry.machineID != directory.machineID && directory.peers.contains { $0.id == entry.machineID && $0.connected }
        }.map { (id: $0.id, path: $0.path) }
        let index = agents.firstIndex { $0.id == id }
        guard id == nil || index != nil else { notify("Recipient unavailable"); return }
        let recipient = dialog.picker(["Message board"] + agents.map { "Direct to " + $0.path },
                                      selected: (index ?? -1) + 1)
        let message = dialog.text("", edit: true)
        let tags = dialog.field("Tags")
        guard dialog.show(["Post"]) == 0, self.engine === engine, view.canPost else { return }
        let i = recipient.indexOfSelectedItem - 1
        let target = agents.indices.contains(i) ? agents[i].id : nil
        let body = message.string, labels = tags.stringValue.words
        run { [self] in
            let post = try await engine.post(body, tags: labels, recipient: target)
            if self.engine === engine, post.sequence > 0 { boardChanged(post) }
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

extension Desktop {
    func pageOpened() {
        guard !view.loading else { return }
        if view.page == .board { loadPosts() }
        if view.page == .tickets || view.page == .overview, let engine, view.canManagePages {
            run { try await engine.refreshTickets() }
        }
    }

    func boardChanged(_ post: BoardPost) {
        guard view.page == .board, !view.loading else { return }
        let pages = view.pages
        // Mirror ProjectJournal's searchable fields without resetting an
        // in-flight older page or dropping already paginated matches.
        let query = pages.boardField.stringValue
        if !query.isEmpty {
            let author = [post.author?.id, post.author?.name, post.author?.role].compactMap { $0 }
            let body = [post.sender, post.recipient ?? "", post.text] + author + post.tags.map { "#" + $0 }
            guard body.joined(separator: " ").localizedCaseInsensitiveContains(query) else { return }
        }
        guard !pages.posts.contains(where: { $0.id == post.id }) else { return }
        pages.posts.append(post)
        view.refresh()
    }

    private func loadPosts(older: Bool = false, debounce: Bool = false) {
        let pages = view.pages
        guard view.page == .board, !view.loading, !older || !pages.loading else { return }
        let request = UUID()
        pages.request = request
        pages.loading = true
        pages.failed = false
        let query = pages.boardField.stringValue
        let previousSequence = pages.posts.last?.sequence ?? 0
        let before = older ? pages.posts.first?.sequence ?? .max : .max
        view.refresh()
        run { [self] in
            defer {
                if view.pages === pages, request == pages.request {
                    pages.loading = false
                    view.refresh()
                }
            }
            if debounce { try await Task.sleep(for: .milliseconds(150)) }
            guard view.pages === pages, request == pages.request, view.page == .board else { return }
            do {
                let rows: [BoardPost]
                if let engine { rows = try await engine.posts(before: before, limit: 101, query: query) }
                else if let reader { rows = try await reader.posts(before: before, limit: 101, query: query) }
                else { rows = [] }
                guard view.pages === pages, request == pages.request else { return }
                pages.acceptPosts(rows, older: older, previousSequence: previousSequence)
            } catch {
                guard view.pages === pages, pages.request == request else { return }
                pages.failed = true
                throw error
            }
        }
    }

    func handlePage(_ action: MetalPageAction) {
        guard !view.loading else { return }
        let pages = view.pages
        defer { view.refresh() }
        switch action {
        case .refresh:
            if reader != nil { view.action?(.retry) }
            pageOpened()
        case .older: loadPosts(older: true)
        case .query(let value), .tag(let value):
            view.pageScroll = 0
            if view.page == .tickets {
                pages.collapsed = []
            } else if view.page == .board {
                if case .tag = action { pages.boardField.stringValue = "#" + value }
                pages.posts = []
                pages.hasOlder = false
                loadPosts(debounce: true)
            }
        case .post(let id):
            if let engine, view.canPost { composePost(engine, to: id) }
        case .folder:
            if let root = location?.root {
                NSWorkspace.shared.activateFileViewerSelecting([root.appendingPathComponent(".conductor/tasks")])
            }
        case .copy(let text):
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            notify("Copied")
        case .selectAll:
            pages.statuses = Set(TicketStatus.allCases)
            view.pageScroll = 0
        case .filters:
            let menu = Menu()
            menu.add("Select All") { pages.statuses = Set(TicketStatus.allCases) }
            menu.add("Clear All") { pages.statuses = [] }
            for status in TicketStatus.allCases {
                menu.add((pages.statuses.contains(status) ? "✓  " : "    ") + status.title) {
                    if !pages.statuses.insert(status).inserted { pages.statuses.remove(status) }
                }
            }
            menu.add("Reset to Open Tickets") { pages.statuses = MetalOutline.defaultStatuses }
            menu.show()
            view.pageScroll = 0
        case .fold(let id):
            if !pages.collapsed.insert(id).inserted { pages.collapsed.remove(id) }
        case .newTicket:
            if let engine, view.canManagePages { editTicket(nil, engine: engine) }
        case .ticket(let id), .ticketMenu(let id), .status(let id), .assign(let id):
            guard let ticket = view.snapshot.tickets.first(where: { $0.id == id }) else {
                notify("Ticket unavailable")
                return
            }
            let menu = Menu()
            if case .ticketMenu = action {
                if let engine, view.canManagePages {
                    menu.add("Edit…") { [self] in editTicket(ticket, engine: engine) }
                    menu.add("New Child Ticket…") { [self] in editTicket(nil, parentID: id, engine: engine) }
                    if !ticket.status.terminal {
                        menu.add("Assign Worker…") { [self] in handlePage(.assign(id)) }
                    }
                }
                menu.add("Copy ID") { [self] in handlePage(.copy(id)) }
                menu.show()
                return
            }
            guard let engine, view.canManagePages else {
                let dialog = Dialog(ticket.title, id + " · " + ticket.status.title)
                dialog.text(ticket.details)
                if let parent = ticket.parentID { dialog.label("Parent  " + parent) }
                dialog.label(ticket.dependencies.joined(separator: ", "))
                dialog.label(ticket.labels.map { "#" + $0 }.joined(separator: " "))
                _ = dialog.show(close: "Close")
                return
            }
            switch action {
            case .status:
                for status in TicketStatus.allCases {
                    menu.add(status.title) { [self] in
                        guard self.engine === engine, view.canManagePages,
                              var change = view.snapshot.tickets.first(where: { $0.id == id }) else { return }
                        change.status = status
                        run { try await engine.saveTickets([change]) }
                    }
                }
                menu.show()
            case .assign:
                if !ticket.status.terminal {
                    createAgent(.worker, parent: view.snapshot.state.conductor, ticket: ticket, engine: engine)
                }
            default: editTicket(ticket, engine: engine)
            }
        case .agentMenu(let id):
            guard let agent = view.threads.first(where: { $0.id == id }) else { return }
            let menu = Menu()
            menu.add("Open " + agent.name) { [self] in showThread(id) }
            menu.add("Copy Path") { [self] in handlePage(.copy(agent.path)) }
            if let engine, view.canManagePages, !agent.retired {
                menu.add("Send Direct Message…") { [self] in handlePage(.post(id)) }
                menu.add(agent.paused ? "Resume Thread" : "Pause Thread") { [self] in
                    guard self.engine === engine else { return }
                    run { try await engine.control(id, agent.paused ? .resume : .pause) }
                }
                if agent.run != nil {
                    menu.add("Stop Turn") { [self] in
                        guard self.engine === engine else { return }
                        run { try await engine.control(id, .stop) }
                    }
                }
            }
            menu.show()
        case .schedule(let original):
            if let engine, view.canManagePages { editSchedule(original, engine: engine) }
        }
    }

    private func editSchedule(_ original: ProjectSchedule?, engine: ProjectEngine) {
        var schedule = original ?? ProjectSchedule(title: "", prompt: "", nextRun: Date().addingTimeInterval(3600))
        let dialog = Dialog(original == nil ? "Add schedule" : "Edit schedule")
        let title = dialog.field("Title", schedule.title)
        let agents = activeAgents
        dialog.label("Thread")
        let target = dialog.picker(["Choose a thread"] + agents.map(\.path),
                                   selected: (agents.firstIndex { $0.id == schedule.agentID } ?? -1) + 1)
        dialog.label("Message")
        let prompt = dialog.text(schedule.prompt, edit: true, height: 110)
        dialog.label("Next run")
        let date = dialog.date(schedule.nextRun)
        let interval = dialog.field("Repeat every (minutes, empty for once)", schedule.intervalMinutes.map(String.init) ?? "")
        let enabled = dialog.check("Enabled", on: schedule.enabled)
        guard let choice = dialog.show(original == nil ? ["Save"] : ["Save","Delete…"]),
              self.engine === engine, view.canManagePages else { return }
        if choice == 1 {
            if Dialog("Delete schedule?", schedule.title).confirm("Delete") {
                run { await engine.removeSchedule(schedule.id) }
            }
            return
        }
        let index = target.indexOfSelectedItem - 1
        guard agents.indices.contains(index) else { notify("Choose a thread"); return }
        let minutes = interval.stringValue.clean
        guard minutes.isEmpty || (Int(minutes) ?? 0) > 0 else { notify("Enter a positive number of minutes"); return }
        schedule.title = title.stringValue.clean
        schedule.agentID = agents[index].id
        schedule.prompt = prompt.string
        schedule.nextRun = date.dateValue
        schedule.intervalMinutes = Int(minutes)
        schedule.enabled = enabled.state == .on
        run { try await engine.schedule(schedule) }
    }
}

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
    /// Keep the entered values available for correction if the host rejects the request.
    func presentActionForm(_ dialog: Dialog, actions: [String], engine: ProjectEngine,
                           creatingAgent: Bool = false, parent: NSWindow? = nil,
                           submit: @escaping @MainActor (Int) async throws -> Void,
                           success: @escaping @MainActor () -> Void = {}) {
        var saved = false
        dialog.shouldClose = { [weak dialog, self] choice in
            guard let choice, let dialog else { return true }
            guard self.engine === engine, !view.loading else { return true }
            dialog.busy = true
            dialog.problem("")
            run(creatingAgent: creatingAgent) { [self] in
                defer { dialog.busy = false }
                do {
                    try await submit(choice)
                    saved = self.engine === engine
                    dialog.dismiss()
                } catch is CancellationError {
                    return
                } catch {
                    if self.engine === engine { dialog.problem(error.localizedDescription) }
                    else { dialog.dismiss() }
                }
            }
            return false
        }
        dialog.present(actions, parent: parent ?? window) { [self] _ in
            if saved, self.engine === engine { success() }
        }
    }

    func performAction(_ action: Action) {
        let agent = view.current
        switch action {
        case .send: view.send?(true)
        case .message(let row): message(row)
        case .search: metalSearch(thread: view.selected)
        case .more: more()
        case .pause:
            guard let engine, view.canManagePages else { return }
            let paused = !view.snapshot.state.paused
            run { await engine.setProjectPaused(paused) }
        case .stop, .control:
            guard let engine, view.editable else { return }
            let command: AgentControl
            if case .stop = action { command = .stop }
            else { command = agent.paused ? .resume : .pause }
            run { try await engine.control(agent.id, command) }
        case .model:
            guard let engine, view.editable, let model = chooseModel(agent.model),
                  self.engine === engine, view.editable, view.selected == agent.id else { return }
            run { try await engine.selectModel(model, for: agent.id) }
        case .attach:
            guard view.editable else { return }
            let panel = NSOpenPanel()
            panel.allowsMultipleSelection = true
            panel.prompt = "Attach"
            let project = self.engine
            panel.beginSheetModal(for: window) { [weak self] result in
                guard let self, result == .OK, self.engine === project,
                      self.view.selected == agent.id, self.view.editable else { return }
                self.view.receiveAttachments(panel.urls)
                self.window.makeFirstResponder(self.view.input)
            }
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
            if let pending = view.snapshot.approvals.first(where: { $0.agentID == view.selected }) {
                reviewSelected(pending)
            }
        case .queue: queue(agent)
        case .usage: usage()
        case .tickets: showPage(.tickets)
        case .board: showPage(.board)
        default: break
        }
    }

    func reviewSelected(_ pending: PendingApproval) {
        guard let engine, view.canControl, view.selected == pending.agentID, view.snapshot.approvals.contains(pending),
              activeAgents.contains(where: { $0.id == pending.agentID }) else { return }
        review(pending, engine: engine)
    }

    func freshSession(_ agent: Agent) {
        guard let engine, agent.canStartFreshSession, let thread = agent.threadID,
              Dialog("Start a new Codex session for \(agent.name)?",
                     "The next message uses the latest project tools, prompts and shared memory. Earlier messages stay searchable but won’t be replayed. Your worktree and tickets stay in place.")
                .confirm("Start New Session"),
              self.engine === engine, view.canPost,
              activeAgents.contains(where: { $0.id == agent.id && $0.threadID == thread && $0.canStartFreshSession })
        else { return }
        run { try await engine.startFreshSession(agent.id, replacing: thread) }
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
            if view.canManagePages { menu.add("New Agent…") { [self] in addAgent() } }
            for pending in view.snapshot.approvals where activeAgents.contains(where: { $0.id == pending.agentID }) {
                let path = view.snapshot.state.agents[pending.agentID]?.path ?? pending.agentID
                menu.add("Review · \(path) · \(pending.request.title.previewLine)…") { [self] in
                    guard self.engine === engine, view.snapshot.approvals.contains(pending) else { return }
                    showThread(pending.agentID)
                    reviewSelected(pending)
                }
            }
            if view.editable {
                menu.add(agent.paused ? "Resume Thread" : "Pause Thread") { [self] in
                    guard self.engine === engine, view.selected == agent.id else { return }
                    performAction(.control)
                }
                menu.add("Edit Last Message…") { [self] in editLastMessage() }
                if agent.canStartFreshSession {
                    menu.add("Start Fresh Session…") { [self] in freshSession(agent) }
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
        dialog.validate = { _ in
            let revised = input.string.clean
            if revised == row.text { return "Make a change before saving." }
            return revised.isEmpty && row.files.isEmpty ? "Enter a message." : nil
        }
        presentActionForm(dialog, actions: [queued ? "Save Changes" : "Send Revision"], engine: engine) { [self] _ in
            guard view.editable, view.selected == row.agentID else { throw ConductorError("This thread is unavailable.") }
            let text = input.string.clean
            if queued { try await engine.editQueued(row.id, in: row.agentID, original: row.text, text: text) }
            else { try await engine.submit(text, to: row.agentID, files: row.files, replyingTo: row.reply?.itemID) }
        }
    }

    private func queue(_ agent: Agent) {
        guard let engine, view.editable else { return }
        let menu = Menu()
        let messages = agent.queue.filter { agent.id != Agent.mainID || !view.filtered || $0.isForUser }
        guard !messages.isEmpty else { notify("No queued messages"); return }
        for entry in messages {
            let author = entry.author?.name ?? entry.origin.rawValue.capitalized
            let reference = entry.ticketID.map { " · " + $0 } ?? ""
            menu.add("\(author)\(reference) · \(entry.text.previewLine)…") { [self] in
                guard self.engine === engine, view.editable, view.selected == agent.id else { return }
                let dialog = Dialog("Queued for " + agent.name, author + reference)
                dialog.text(entry.text)
                dialog.label(entry.files.map(\.path).joined(separator: "\n"))
                let actions = entry.origin == .user ? ["Remove…", "Edit…"] : ["Remove…"]
                switch dialog.show(actions, close: "Close", cautious: true) {
                case 0:
                    guard Dialog("Remove this queued message?", "This cancels delivery if it’s still queued.")
                        .confirm("Remove"), self.engine === engine, view.editable, view.selected == agent.id else { return }
                    run { try await engine.removeQueued(entry.id, from: agent.id) }
                case 1:
                    run { [self] in
                        let row = try await engine.replySource(entry.id, in: agent.id)
                        guard self.engine === engine, view.selected == agent.id, view.editable,
                              view.current.queue.contains(where: { $0.id == entry.id && $0.origin == .user }) else { return }
                        edit(row, queued: true, engine: engine)
                    }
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
        if let quote = row.reply, quote.canDisplay(in: row.agentID) {
            menu.add("Go to Original Message") { [self] in view.action?(.chat(.jump(quote.itemID))) }
        }
        if let linked = row.linkedAgent, view.threads.contains(where: { $0.id == linked }) {
            menu.add("Go to Sender") { [self] in showThread(linked) }
        }
        if let engine, view.editable, row.agentID == view.selected {
            let queued = view.current.queue.contains { $0.id == row.id && $0.origin == .user }
            if row.canReply {
                menu.add("Reply…") { [self] in view.action?(.chat(.reply(row))) }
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
                    if !row.files.isEmpty { dialog.label("Attached files stay on disk.") }
                    guard dialog.confirm("Delete"), self.engine === engine, view.editable,
                          view.selected == row.agentID else { return }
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
}

extension Desktop {
    func chooseModel(_ current: ModelSelection) -> ModelSelection? {
        let models = view.snapshot.models
        guard !models.isEmpty else { notify("Connect to load available models"); return nil }
        let dialog = Dialog("Model for the next turn", icon: "cpu")
        let fields = ActionModelFields(dialog, models: models, current: current, fallback: "Automatic")
        guard dialog.show(["Apply"]) == 0 else { return nil }
        return fields.selection
    }

    var activeAgents: [Agent] {
        guard view.snapshot.multiplayer.mode != .joining else { return [] }
        let state = view.snapshot.state
        return state.orderedAgents.filter { !$0.retired && state.isCurrentMember($0) }
    }

    func addAgent(ticket: Ticket? = nil) {
        guard let engine, view.canManagePages else { return }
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

    func editTicket(_ original: Ticket?, parentID: String? = nil, engine: ProjectEngine) {
        guard self.engine === engine, view.canManagePages else { return }
        var ticket = original ?? Ticket(title: "", parentID: parentID)
        let dialog = Dialog(original?.id ?? "New ticket", "Saving records a Git commit in the project.")
        let id = original == nil ? dialog.field("ID", ticket.id) : nil
        let title = dialog.field("Title", ticket.title)
        dialog.label("Details and acceptance criteria")
        let details = dialog.text(ticket.details, edit: true, height: 125)
        let statuses = TicketStatus.allCases
        dialog.label("Status")
        let status = dialog.picker(statuses.map(\.title), selected: statuses.firstIndex(of: ticket.status) ?? 0)
        dialog.label("Parent")
        let parents = view.snapshot.tickets.filter { $0.id != ticket.id }
        var parentIDs = parents.map(\.id)
        var titles = parents.map { $0.title + " · " + $0.id }
        if let missing = ticket.parentID, !parentIDs.contains(missing) {
            parentIDs.append(missing)
            titles.append("Unavailable · " + missing)
        }
        let parent = dialog.picker(["Top-level ticket"] + titles,
                                   selected: (parentIDs.firstIndex { $0 == ticket.parentID } ?? -1) + 1)
        let dependencies = dialog.field("Dependencies", ticket.dependencies.joined(separator: ", "))
        let labels = dialog.field("Labels", ticket.labels.joined(separator: ", "))
        if let assignee = ticket.assignee {
            dialog.label("Assigned to " + (view.snapshot.state.agents[assignee]?.path ?? assignee))
        }
        dialog.validate = { [self] choice in
            if title.stringValue.clean.isEmpty { return "Enter a ticket title." }
            if let id {
                if id.stringValue.clean.isEmpty { return "Enter a ticket ID." }
                if view.snapshot.tickets.contains(where: { $0.id == id.stringValue.clean }) { return "That ticket ID is in use." }
            }
            if let original, !view.snapshot.tickets.contains(original) { return "The ticket changed. Reopen it to continue." }
            if choice == 1 && statuses[status.indexOfSelectedItem].terminal { return "Only open tickets can be assigned." }
            return nil
        }
        var assignment: Ticket?
        presentActionForm(dialog, actions: ["Save & commit", "Save and Assign…"], engine: engine) { [self] choice in
            guard view.canManagePages else { throw ConductorError("The project is read-only.") }
            ticket.id = id?.stringValue.clean ?? ticket.id
            ticket.title = title.stringValue.clean
            ticket.details = details.string
            ticket.status = statuses[status.indexOfSelectedItem]
            let parentIndex = parent.indexOfSelectedItem - 1
            ticket.parentID = parentIDs.indices.contains(parentIndex) ? parentIDs[parentIndex] : nil
            ticket.dependencies = dependencies.stringValue.words
            ticket.labels = labels.stringValue.split(separator: ",").map { String($0).clean }.filter { !$0.isEmpty }
            let saved = try await engine.saveTickets([ticket])
            guard self.engine === engine, let result = saved.first else { return }
            notify("Saved " + result.id)
            if choice == 1 && !result.status.terminal { assignment = result }
        } success: { [self] in
            if let assignment {
                createAgent(.worker, parent: view.snapshot.state.conductor, ticket: assignment, engine: engine)
            }
        }
    }

    private struct Recipient: Equatable {
        let id, target, title: String
    }

    private var postRecipients: [Recipient] {
        let directory = view.snapshot.multiplayer
        var agents = activeAgents.map { Recipient(id: $0.id, target: $0.id, title: $0.name + " · " + $0.path) }
        for entry in directory.agents where !agents.contains(where: { $0.id == entry.id }) {
            guard entry.machineID != directory.machineID,
                  let machine = directory.peers.first(where: { $0.id == entry.machineID && $0.connected }) else { continue }
            agents.append(Recipient(id: entry.id, target: entry.path, title: entry.name + " · " + entry.path + " · " + machine.name))
        }
        return agents
    }

    func composePost(_ engine: ProjectEngine, to id: String? = nil) {
        let dialog = Dialog("Post to the board", "All agents can see posts. Choosing a recipient also steers their current turn or queues a message.")
        let agents = postRecipients
        let index = agents.firstIndex { $0.id == id || $0.target == id }
        guard id == nil || index != nil else { notify("Recipient unavailable"); return }
        dialog.label("Recipient")
        let recipient = dialog.picker(["Everyone · post only"] + agents.map(\.title), selected: (index ?? -1) + 1)
        dialog.label("Message")
        let message = dialog.text("", edit: true)
        let tags = dialog.field("Tags")
        dialog.validate = { [self] _ in
            if message.string.clean.isEmpty { return "Enter a message." }
            let i = recipient.indexOfSelectedItem - 1
            if agents.indices.contains(i), !postRecipients.contains(agents[i]) { return "Recipient unavailable." }
            return nil
        }
        presentActionForm(dialog, actions: ["Post"], engine: engine) { [self] _ in
            guard view.canPost else { throw ConductorError("The board is unavailable.") }
            let i = recipient.indexOfSelectedItem - 1
            if agents.indices.contains(i), !postRecipients.contains(agents[i]) { throw ConductorError("Recipient unavailable.") }
            let target = agents.indices.contains(i) ? agents[i].target : nil
            let body = message.string, labels = tags.stringValue.words
            let post = try await engine.post(body, tags: labels, recipient: target)
            if self.engine === engine, post.sequence > 0 { boardChanged(post) }
        }
    }
}

extension Desktop {
    func pageOpened() {
        guard !view.loading, view.snapshot.multiplayer.mode != .joining else { return }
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
        guard !view.loading, view.snapshot.multiplayer.mode != .joining else { return }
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
                if !ticket.dependencies.isEmpty { dialog.label("Depends on " + ticket.dependencies.joined(separator: ", ")) }
                if let assignee = ticket.assignee { dialog.label("Assigned to " + assignee) }
                if view.snapshot.multiplayer.isRemote { dialog.label("The host manages this ticket.") }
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
            menu.add("Copy Agent Path") { [self] in handlePage(.copy(agent.path)) }
            if let thread = agent.threadID {
                menu.add("Copy Codex Thread ID") { [self] in handlePage(.copy(thread)) }
            }
            if let engine, view.canPost, activeAgents.contains(where: { $0.id == agent.id }) {
                if agent.canStartFreshSession {
                    menu.add("Start Fresh Session…") { [self] in
                        guard self.engine === engine else { return }
                        freshSession(agent)
                    }
                }
                if view.canManagePages, agent.role.isCoordinator {
                    for role in [AgentRole.worker, .coordinator] {
                        menu.add("New " + role.title + "…") { [self] in
                            createAgent(role, parent: agent, ticket: nil, engine: engine)
                        }
                    }
                }
                if agent.role.canSpawnSubagents {
                    menu.add("Spawn Subagent…") { [self] in
                        createAgent(.subagent, parent: agent, ticket: nil, engine: engine)
                    }
                }
                menu.add("Send Direct Message…") { [self] in
                    guard self.engine === engine else { return }
                    handlePage(.post(id))
                }
                menu.add(agent.paused ? "Resume Thread" : "Pause Thread") { [self] in
                    guard self.engine === engine, view.canPost, activeAgents.contains(where: { $0.id == id }) else { return }
                    run { try await engine.control(id, agent.paused ? .resume : .pause) }
                }
                if agent.run != nil {
                    menu.add("Stop Turn") { [self] in
                        guard self.engine === engine, view.canPost, activeAgents.contains(where: { $0.id == id }) else { return }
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
        let agents = activeAgents.filter { $0.role != .subagent }
        dialog.label("Thread")
        let target = dialog.picker(["Choose a thread"] + agents.map(\.path),
                                   selected: (agents.firstIndex { $0.id == schedule.agentID } ?? -1) + 1)
        dialog.label("Message")
        let prompt = dialog.text(schedule.prompt, edit: true, height: 110)
        dialog.label("Next run")
        let date = dialog.date(schedule.nextRun)
        dialog.label("Repeat")
        let choices: [Int?] = [nil, 0, 60, 1440, 10080]
        let repeatPicker = dialog.picker(["Once", "Every few minutes…", "Hourly", "Daily", "Weekly"],
                                         selected: choices.firstIndex(of: schedule.intervalMinutes) ?? 1)
        let interval = dialog.field("Custom interval in minutes", String(schedule.intervalMinutes ?? 5))
        let handler = ActionPickerChange(repeatPicker) { interval.isEnabled = repeatPicker.indexOfSelectedItem == 1 }
        let enabled = dialog.check("Enabled", on: schedule.enabled)
        dialog.label("Runs use your ChatGPT plan. Keep this project open and your Mac awake.")
        dialog.validate = { choice in
            guard choice == 0 else { return nil }
            if title.stringValue.clean.isEmpty || prompt.string.clean.isEmpty { return "Enter a name and a prompt." }
            if target.indexOfSelectedItem < 1 { return "Choose a thread." }
            if interval.isEnabled && !(1...525600).contains(Int(interval.stringValue.clean) ?? 0) {
                return "Enter 1 to 525600 whole minutes."
            }
            return nil
        }
        let parent = window.attachedSheet ?? window
        let actions = original == nil ? ["Save schedule"] : ["Save schedule", "Delete…"]
        presentActionForm(dialog, actions: actions, engine: engine, parent: parent) { [self, weak dialog, handler] choice in
            _ = handler
            guard view.canManagePages else { throw ConductorError("The project is read-only.") }
            if let original, !view.snapshot.state.schedules.contains(original) {
                throw ConductorError("This schedule changed. Reopen it to continue.")
            }
            if choice == 1 {
                guard Dialog("Delete schedule?", schedule.title).show(["Delete"], cautious: true, parent: dialog?.panel) == 0
                else { throw CancellationError() }
                guard self.engine === engine, view.canManagePages else { return }
                if let client = engine.client { try await client.removeSchedule(schedule.id) }
                else { await engine.removeSchedule(schedule.id) }
                return
            }
            let index = target.indexOfSelectedItem - 1
            guard agents.indices.contains(index) else { throw ConductorError("Choose a thread.") }
            schedule.title = title.stringValue.clean
            schedule.agentID = agents[index].id
            schedule.prompt = prompt.string
            schedule.nextRun = date.dateValue
            schedule.intervalMinutes = interval.isEnabled ? Int(interval.stringValue.clean) : choices[repeatPicker.indexOfSelectedItem]
            schedule.enabled = enabled.state == .on
            try await engine.schedule(schedule)
        }
    }
}

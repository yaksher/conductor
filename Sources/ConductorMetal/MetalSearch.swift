import AppKit
import ConductorCore

extension ProjectSnapshot {
    func permitsSearch(in id: String) -> Bool {
        guard multiplayer.mode != .joining || multiplayer.isRemote,
              id != Agent.mainID || !multiplayer.isRemote,
              let agent = state.agents[id] else { return false }
        return state.isCurrentMember(agent)
    }

    func permitsSearch(_ item: TranscriptItem, filtered: Bool) -> Bool {
        permitsSearch(in: item.agentID) && (!filtered || item.agentID != Agent.mainID || item.isForUser)
    }
}

struct MetalSearchMatches: Sendable {
    var agents = [Agent]()
    var tickets = [Ticket]()

    static func find(_ query: String, in snapshot: ProjectSnapshot) async throws -> Self {
        var result = Self()
        guard snapshot.multiplayer.mode != .joining || snapshot.multiplayer.isRemote else { return result }
        for agent in snapshot.state.orderedAgents {
            try Task.checkCancellation()
            guard snapshot.permitsSearch(in: agent.id) else { continue }
            if query.isEmpty || agent.name.localizedCaseInsensitiveContains(query) ||
                agent.path.localizedCaseInsensitiveContains(query) {
                result.agents.append(agent)
                if result.agents.count == 8 { break }
            }
        }
        guard !query.isEmpty else { return result }
        for ticket in snapshot.tickets {
            try Task.checkCancellation()
            if [ticket.id, ticket.title, ticket.details].contains(where: { $0.localizedCaseInsensitiveContains(query) }) {
                result.tickets.append(ticket)
                if result.tickets.count == 10 { break }
            }
        }
        return result
    }
}

extension Desktop {
    func metalSearch(thread: String? = nil) {
        let search = MetalSearchPanel(self, thread: thread)
        search.present()
    }

    func jump(to row: TranscriptItem) {
        guard view.snapshot.permitsSearch(row, filtered: view.filtered) else {
            return notify("Source unavailable in this stream.")
        }
        jumpToMessage(row.id, in: row.agentID, sequence: row.sequence)
    }

    func jumpToMessage(_ id: String, in agent: String, sequence: Int64? = nil) {
        guard view.snapshot.permitsSearch(in: agent) else { return }
        if view.inspectorOverlay { view.inspectorVisible = false }
        showThread(agent)
        let owner = view.inspectorState
        owner.jump?.cancel()
        if view.items.jump(to: id) { view.refresh(); return }
        guard let session else { return notify("Message unavailable.") }
        let filtered = view.filtered
        owner.jump = Task { [weak self, weak owner] in
            guard let self, let owner else { return }
            @MainActor func current() -> Bool {
                !Task.isCancelled && self.session === session && view.inspectorState === owner &&
                    view.selected == agent && view.page == .thread && view.filtered == filtered &&
                    view.snapshot.permitsSearch(in: agent)
            }
            do {
                var target = sequence
                if target == nil, let engine = session.engine {
                    let row = try await engine.replySource(id, in: agent)
                    guard current(), row.id == id, row.agentID == agent,
                          view.snapshot.permitsSearch(row, filtered: filtered) else { return }
                    target = row.sequence
                }
                // Keep a contiguous journal range. Loading a lone row here would
                // silently skip intervening messages on the next scroll.
                await session.page?.value
                let found = await view.items.seekMessage(id, sequence: target, current: current) {
                    session.loadPage(earlier: true)
                    await session.page?.value
                }
                if found { view.refresh() }
                else if current() { notify("This message is no longer available.") }
            } catch { if current() { notify(error.localizedDescription) } }
        }
    }
}

extension Transcript {
    func seekMessage(_ id: String, sequence: Int64?, current: () -> Bool,
                     earlier: () async -> Void) async -> Bool {
        while current() {
            if jump(to: id) { return true }
            let before = firstSequence
            guard hasEarlier, sequence.map({ before > $0 }) ?? true else { return false }
            await earlier()
            guard firstSequence < before else { return false }
        }
        return false
    }
}

@MainActor private final class MetalSearchPanel: NSObject, NSTextFieldDelegate, NSTableViewDelegate, NSTableViewDataSource {
    enum Target {
        case agent(String), ticket(String), message(TranscriptItem)
    }
    struct Row {
        let title: String
        let subtitle: String
        let target: Target?
    }
    let desktop: Desktop
    let session: Session?
    let thread: String?
    let filtered: Bool
    let dialog: Dialog
    let field: NSTextField
    let table = NSTableView()
    var rows = [Row]()
    var task: Task<Void, Never>?
    var submitted = false
    var chosen: Target?

    init(_ desktop: Desktop, thread: String?) {
        self.desktop = desktop
        session = desktop.session
        self.thread = thread
        filtered = desktop.view.filtered
        dialog = Dialog(thread == nil ? "Search Project" : "Search " + desktop.view.current.name,
                        icon: "magnifyingglass", width: 590)
        field = dialog.field(thread == nil ? "Search threads, tickets, and messages" : "Find messages")
        super.init()
    }

    func present() {
        field.delegate = self
        field.target = self
        field.action = #selector(openFirst)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 530, height: 345))
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none
        table.headerView = nil
        table.rowHeight = 32
        table.style = .inset
        table.addTableColumn(NSTableColumn(identifier: .init("result")))
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(selectRow)
        scroll.documentView = table
        dialog.custom(scroll, height: 345)
        dialog.focus = field
        dialog.present(parent: desktop.window) { [self] _ in
            task?.cancel()
            guard desktop.session === session, desktop.view.filtered == filtered, let chosen else { return }
            let snapshot = desktop.view.snapshot
            switch chosen {
            case .agent(let id):
                if snapshot.permitsSearch(in: id) { desktop.showThread(id) }
            case .ticket(let id):
                guard snapshot.multiplayer.mode != .joining || snapshot.multiplayer.isRemote else { return }
                desktop.handle(.tickets)
                desktop.handlePage(.ticket(id))
            case .message(let row): desktop.jump(to: row)
            }
        }
        update()
    }

    func controlTextDidChange(_ obj: Notification) { update() }

    func update() {
        task?.cancel()
        submitted = false
        rows = [Row(title: "Searching…", subtitle: "", target: nil)]
        table.reloadData()
        MetalChrome.refresh(in: table)
        let query = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let snapshot = desktop.view.snapshot
        task = Task { [weak self] in
            guard let self else { return }
            do {
                if !query.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
                let local = thread == nil ? try await MetalSearchMatches.find(query, in: snapshot) : MetalSearchMatches()
                var messages = [TranscriptItem]()
                var failure: String?
                if !query.isEmpty, snapshot.multiplayer.mode != .joining || snapshot.multiplayer.isRemote {
                    do {
                        if let engine = session?.engine {
                            messages = try await engine.search(query, agentID: thread, forUserOnly: filtered)
                        } else if let reader = session?.reader {
                            messages = try await reader.search(query, agent: thread, filtered: filtered)
                        } else {
                            messages = desktop.view.items.items.filter { $0.text.localizedCaseInsensitiveContains(query) }
                        }
                    } catch { failure = error.localizedDescription }
                }
                try Task.checkCancellation()
                let current = desktop.view.snapshot
                guard desktop.session === session, desktop.view.filtered == filtered,
                      current.multiplayer.mode == snapshot.multiplayer.mode,
                      current.multiplayer.isRemote == snapshot.multiplayer.isRemote else { dialog.dismiss(); return }
                var results = [Row]()
                func group(_ title: String, _ items: [Row]) {
                    guard !items.isEmpty else { return }
                    results.append(Row(title: title, subtitle: "", target: nil))
                    results += items
                }
                group("Threads", local.agents.filter { current.permitsSearch(in: $0.id) }.map {
                    Row(title: $0.name, subtitle: $0.path, target: .agent($0.id))
                })
                group("Tickets", local.tickets.map { Row(title: $0.title, subtitle: $0.id, target: .ticket($0.id)) })
                group("Messages", messages.filter {
                    (self.thread == nil || $0.agentID == self.thread) && current.permitsSearch($0, filtered: self.filtered)
                }.map {
                    let name = current.state.agents[$0.agentID]?.name ?? ""
                    let source = $0.agentID == Agent.mainID && !$0.isForUser ? name + " · Internal" : name
                    let text = $0.text.prefix(400).split(whereSeparator: \.isWhitespace).joined(separator: " ")
                    return Row(title: text, subtitle: source, target: .message($0))
                })
                if let failure { results.append(Row(title: failure, subtitle: "", target: nil)) }
                if results.isEmpty {
                    results.append(Row(title: query.isEmpty ? "Type to search" : "No matching results.", subtitle: "", target: nil))
                }
                rows = results
                task = nil
                table.reloadData()
                table.scrollRowToVisible(0)
                MetalChrome.refresh(in: table)
                if submitted { openFirst() }
            } catch { }
        }
    }

    @objc func openFirst() {
        if task != nil { submitted = true; return }
        if let target = rows.lazy.compactMap(\.target).first { chosen = target; dialog.dismiss() }
    }
    @objc func selectRow() {
        guard rows.indices.contains(table.clickedRow), let target = rows[table.clickedRow].target else { return }
        chosen = target
        dialog.dismiss()
    }

    private final class ResultRow: NSTableRowView, MetalChromeDrawing {
        func paintChrome(_ canvas: Canvas, in rect: CGRect) {
            if isSelected { canvas.box(rect, .brandSurface, 6) }
        }
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { ResultRow() }
    func tableViewSelectionDidChange(_ notification: Notification) { MetalChrome.refresh(in: table) }
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { rows[row].target != nil }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let result = rows[row]
        let label = MetalField(labelWithString: result.title)
        label.textColor = ink.native
        label.lineBreakMode = .byTruncatingTail
        label.toolTip = result.title
        guard result.target != nil else {
            label.font = .boldSystemFont(ofSize: 12)
            label.textColor = muted.native
            return label
        }
        let subtitle = MetalField(labelWithString: result.subtitle)
        subtitle.font = .systemFont(ofSize: 11)
        subtitle.textColor = muted.native
        subtitle.lineBreakMode = .byTruncatingMiddle
        subtitle.widthAnchor.constraint(lessThanOrEqualToConstant: 160).isActive = true
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let stack = NSStackView()
        stack.setViews([label], in: .leading)
        stack.distribution = .gravityAreas
        stack.setViews([subtitle], in: .trailing)
        return stack
    }
}

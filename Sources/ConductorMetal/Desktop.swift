import AppKit
import MetalKit
import ConductorCore

@main @MainActor final class Desktop: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var window: NSWindow!
    var view: Surface!
    static func main() {
        let app = NSApplication.shared
        let delegate = Desktop()
        do {
            guard let gpu = MTLCreateSystemDefaultDevice() else { throw ConductorError("This experiment requires a Metal GPU.") }
            delegate.view = try Surface(canvas: Canvas(gpu))
            if let i = CommandLine.arguments.firstIndex(of:"--benchmark") {
                try delegate.view.benchmark(CommandLine.arguments.dropFirst(i+1).first)
                return
            }
            app.setActivationPolicy(.regular)
            app.delegate = delegate
            withExtendedLifetime(delegate) { app.run() }
        } catch {
            if !CommandLine.arguments.contains("--benchmark") { NSAlert(error:error).runModal() }
            print(error.localizedDescription)
            exit(1)
        }
    }

    // The sheet and its running task each retain the panel. Keep tracking it
    // after dismissal until the task has stopped the child and revoked access.
    weak var widgetPanel: WidgetPanel?
    private var session: Session?
    var engine: ProjectEngine? { session?.engine }
    var reader: HistoryReader? { session?.reader }
    var location: ProjectLocation? { session?.location }

    private struct Draft {
        var text: String
        var files: [URL]
        var empty: Bool { text.isEmpty && files.isEmpty }
    }
    private struct ThreadKey: Hashable {
        let project: String
        let agent: String
    }
    private var drafts = [ThreadKey: Draft]()
    private var draftKey: ThreadKey? {
        guard let engine else { return nil }
        return ThreadKey(project: engine.location.id, agent: view.selected)
    }
    private var submitting = false
    private var focusAfterDraw = false
    private var notice: Task<Void, Never>?
    private var historyPaths = Set<String>()
    private let preferences = UserDefaults.standard

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false
        installMenus()
        window = NSWindow(contentRect: view.frame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "Conductor Metal"
        window.appearance = view.appearance
        window.contentMinSize = NSSize(width: 650, height: 560)
        window.isReleasedWhenClosed = false
        window.acceptsMouseMovedEvents = true
        window.contentView = view
        window.delegate = self
        window.center()
        window.setFrameAutosaveName("ConductorMetalWindow")

        view.recent = preferences.stringArray(forKey: "metal.recent") ?? []
        historyPaths = Set(preferences.stringArray(forKey: "metal.history") ?? [])
        view.filtered = !preferences.bool(forKey: "metal.fullStream")
        view.sidebar = !preferences.bool(forKey: "metal.hideSidebar")
        if let width = preferences.object(forKey: "metal.sidebarWidth") as? Double {
            view.sidebarWidth = min(355, max(209, width))
        }
        view.action = { [weak self] in self?.handle($0) }
        view.widgetMenu = { [weak self] widget in self?.widgetMenu(widget) }
        view.input.edit = { [weak self] in
            guard let self, self.view.editable else { return }
            self.editLastMessage()
        }
        view.send = { [weak self] in self?.submit(steer: $0) }
        view.earlier = { [weak self] in self?.session?.loadPage(earlier: true) }
        view.didDraw = { [weak self] in self?.didDraw() }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        let args = CommandLine.arguments
        if let i = args.firstIndex(where: { ["--demo", "--project", "--browse"].contains($0) }) {
            if args[i] == "--demo" { handle(.sample) }
            else if i + 1 < args.count, !args[i+1].hasPrefix("--") {
                openFolder(URL(fileURLWithPath: args[i+1]), history: args[i] == "--browse")
            } else { notify("Choose a project folder with \(args[i]) PATH.") }
        }
    }

    private func didDraw() {
        if focusAfterDraw && view.showEditor {
            focusAfterDraw = false
            window.makeFirstResponder(view.input)
        }
        session?.markReadIfVisible()
    }

    func windowDidBecomeKey(_ notification: Notification) { view.refresh() }

    private func handle(_ action: Action) {
        guard !view.loading else { return }
        switch action {
        case .open, .browse:
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = false
            let history: Bool
            if case .browse = action { history = true } else { history = false }
            panel.prompt = history ? "Browse History" : "Open Project"
            panel.message = history ? "Choose a project to view saved conversations." : "Choose the root of an existing Git repository."
            if panel.runModal() == .OK, let url = panel.url { openFolder(url, history: history) }
        case .recent(let path): openFolder(URL(fileURLWithPath: path), history: historyPaths.contains(path))
        case .sample: switchProject(nil)
        case .projects: projectMenu()
        case .thread(let id): showThread(id)
        case .overview: showPage(.overview)
        case .tickets: showPage(.tickets)
        case .board: showPage(.board)
        case .inspector:
            guard view.page == .thread else { return }
            if view.sideChatVisible { handleSideChat(.hide); view.inspectorVisible = true }
            else { view.inspectorVisible.toggle() }
            view.refresh()
        case .page(let command):
            if !view.projectName.isEmpty { handlePage(command) }
        case .inspect(let command): handleInspector(command)
        case .chat(let command): handleChat(command)
        case .sideChat(let command):
            if engine != nil { handleSideChat(command) }
        case .history: view.historyExpanded.toggle(); view.refresh()
        case .tree(let id):
            if !view.collapsedTrees.insert(id).inserted { view.collapsedTrees.remove(id) }
            view.refresh()
        case .coordinator:
            guard let engine else { return }
            createAgent(.coordinator, parent: view.snapshot.state.conductor, ticket: nil, engine: engine)
        case .worker(let workspace):
            guard let engine else { return }
            createAgent(.worker, parent: view.snapshot.state.conductor, ticket: nil, engine: engine, workspaceID: workspace)
        case .network:
            let status = view.snapshot.multiplayer
            let dialog = Dialog("Multiplayer", status.mode.rawValue.capitalized)
            dialog.label(status.syncStatus)
            for peer in status.peers {
                dialog.label(peer.name + (peer.connected ? " · Connected" : " · Offline"))
            }
            if let error = status.error { dialog.label(error) }
            _ = dialog.show(close: "Done")
        case .settings: projectMenu()
        case .projectSearch:
            if view.sample { performAction(.search) } else { searchProject() }
        case .attach:
            guard view.editable else { return }
            if view.inspectorOverlay { view.inspectorVisible = false; focusAfterDraw = true; view.refresh() }
            performAction(.attach)
        case .ignore: break
        case .stream:
            guard view.page == .thread else { return }
            guard session != nil, view.selected == Agent.mainID else { return }
            view.filtered.toggle()
            preferences.set(!view.filtered, forKey: "metal.fullStream")
            session?.reload()
        case .latest: if view.page == .thread { view.items.latest(); view.refresh() }
        case .sidebar:
            if view.sideChatVisible && view.sideWidth == 0 {
                handleSideChat(.hide)
                view.sidebar = true
            } else { view.sidebar.toggle() }
            preferences.set(!view.sidebar, forKey: "metal.hideSidebar")
            view.refresh()
        case .retry: retry()
        case .widget(let widget, let file): runWidget(widget, file: file)
        default:
            if !view.projectName.isEmpty { performAction(action) }
        }
    }

    private var pendingCreations = 0

    func run(creatingAgent: Bool = false, _ operation: @escaping @MainActor () async throws -> Void) {
        // Worktree creation starts before the new agent appears in a snapshot.
        // Reserve the transition guard synchronously, even before Task runs.
        if creatingAgent { pendingCreations += 1 }
        Task { [weak self, session] in
            guard let self else { return }
            defer { if creatingAgent { self.pendingCreations -= 1 } }
            guard self.session === session, !self.view.loading else { return }
            do { try await operation() }
            catch is CancellationError {}
            catch { if self.session === session { self.notify(error.localizedDescription) } }
        }
    }

    func notify(_ text: String) {
        notice?.cancel()
        view.status = text
        view.refresh()
        notice = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            self?.view.status = ""
            self?.view.refresh()
        }
    }

    private func openFolder(_ root: URL, history: Bool) {
        let next = ProjectLocation(root: root)
        if next == location && history == view.preview {
            if history { retry() }
            return
        }
        switchProject(next, history: history)
    }

    private func remember(_ folder: ProjectLocation, history: Bool) {
        view.recent = [folder.id] + view.recent.filter { $0 != folder.id }.prefix(11)
        if history { historyPaths.insert(folder.id) } else { historyPaths.remove(folder.id) }
        historyPaths.formIntersection(view.recent)
        preferences.set(view.recent, forKey: "metal.recent")
        preferences.set(Array(historyPaths), forKey: "metal.history")
    }

    private func switchProject(_ next: ProjectLocation?, history: Bool = false) {
        guard beginTransition() else { return }
        Task {
            defer { endTransition() }
            do {
                let wasActive = await hasActiveWork()
                if wasActive && !confirmLeaving(quitting: false, active: true) { return }
                var candidate: Session?
                var warning: String?
                if let next {
                    do { candidate = try await Session(self, location: next, history: history) }
                    catch where !history && error.localizedDescription.contains("already running in another Conductor window") {
                        candidate = try await Session(self, location: next, history: true)
                        warning = "Project already open elsewhere. Browsing read-only history."
                    }
                }
                let snapshot = try await candidate?.snapshot() ?? ProjectSnapshot()
                // Work might have started while the new project was opening.
                if !wasActive, await hasActiveWork(), !confirmLeaving(quitting: false, active: true) {
                    await candidate?.shutdown()
                    return
                }
                saveDraft()
                await shutDownProject()
                session = candidate
                view.widgetProjectID = next?.id
                view.hidePageControls()
                view.hideSideChatControls()
                view.sideChat = MetalSideChat()
                view.sideChatVisible = false
                view.sideChatScroll = 0
                view.pages = MetalPages()
                view.pages.root = next?.root
                view.page = .thread
                view.pageOffsets.removeAll()
                view.pageScroll = 0
                view.inspectorState = MetalInspector()
                view.inspectorVisible = true
                view.inspectorScroll = 0
                view.chatState = MetalChat()
                view.historyExpanded = false
                view.collapsedTrees.removeAll()
                view.sideScroll = 0
                view.selected = Agent.mainID
                view.sample = false
                view.preview = reader != nil
                view.live = engine != nil
                view.status = ""
                notice?.cancel()
                if let next, let candidate {
                    view.projectName = next.name
                    remember(next, history: view.preview)
                    candidate.start(snapshot)
                } else { view.loadSample() }
                restoreDraft()
                window.title = view.projectName + (view.preview ? " — History" : "") + " — Conductor Metal"
                if let warning { notify(warning) }
            } catch { notify(error.localizedDescription) }
        }
    }

    private func retry() {
        guard let session else { return }
        if reader != nil {
            run {
                let snapshot = try await session.snapshot()
                guard self.session === session else { return }
                session.apply(snapshot)
                if self.view.page == .thread { session.reload() }
                else { self.view.refresh() }
            }
            return
        }
        guard let engine else { return }
        switch view.snapshot.connection {
        case .offline, .failed: run { await engine.connect() }
        case .connecting: notify("Connecting to Codex…")
        case .signedOut:
            run {
                let url = try await engine.beginLogin()
                guard self.engine === engine else { return }
                if !NSWorkspace.shared.open(url) {
                    try await engine.cancelLogin()
                    throw ConductorError("Unable to open the ChatGPT sign-in page.")
                }
            }
        case .signingIn:
            let alert = NSAlert()
            alert.messageText = "Finish signing in to Codex in your browser."
            alert.addButton(withTitle: "Continue")
            alert.addButton(withTitle: "Cancel Sign In")
            if alert.runModal() == .alertSecondButtonReturn { run { try await engine.cancelLogin() } }
        case .ready:
            if view.current.retired { notify("This thread is finished.") }
            else { session.reload() }
        }
    }

    func showPage(_ page: MetalPage) {
        guard !view.projectName.isEmpty else { return }
        if view.page != page {
            window?.makeFirstResponder(nil)
            view.hidePageControls()
            view.pageOffsets[view.page] = view.pageScroll
            view.page = page
            view.pageScroll = view.pageOffsets[page] ?? 0
            view.pageLimit = 0
            view.hits.removeAll()
            view.scroll.isHidden = true
            focusAfterDraw = view.editable
        }
        if page != .thread { pageOpened() }
        view.refresh()
    }

    func showThread(_ id: String, reveal: Bool = true) {
        if view.sample && id == Agent.mainID { showPage(.thread); return }
        guard let session else { return }
        // delegate() can return before its snapshot gets through the frame batch.
        guard view.snapshot.state.agents[id] != nil else {
            session.pendingSelection = id
            return
        }
        session.pendingSelection = nil
        if reveal && view.page != .thread { showPage(.thread) }
        if id != view.selected {
            saveDraft()
            view.inspectorScroll = 0
            view.selected = id
            if let agent = view.snapshot.state.agents[id] {
                if agent.retired { view.historyExpanded = true }
                if let tree = agent.workspaceID { view.collapsedTrees.remove(tree) }
            }
            restoreDraft()
            session.reload()
        } else { focusAfterDraw = view.editable; view.refresh() }
    }

    private var currentDraft: Draft { Draft(text: view.input.string, files: view.files) }

    private func saveDraft() {
        if let key = draftKey {
            let draft = currentDraft
            drafts[key] = draft.empty ? nil : draft
        }
    }

    private func restoreDraft() {
        let draft = draftKey.flatMap { drafts.removeValue(forKey: $0) }
        setDraft(draft)
        focusAfterDraw = view.page == .thread && engine != nil && !view.current.retired
    }

    private func setDraft(_ draft: Draft?) {
        view.input.breakUndoCoalescing()
        view.input.undoManager?.removeAllActions()
        view.input.string = draft?.text ?? ""
        view.input.setSelectedRange(NSRange(location: view.input.string.utf16.count, length: 0))
        view.files = draft?.files ?? []
        view.refresh()
    }

    private func submit(steer: Bool) {
        guard !submitting, view.editable, let engine, let key = draftKey else { return }
        let draft = currentDraft
        guard !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !draft.files.isEmpty else { return }
        submitting = true
        setDraft(nil)
        view.items.latest()
        Task {
            defer { submitting = false }
            do { try await engine.submit(draft.text, to: key.agent, files: draft.files, steer: steer) }
            catch {
                let next = draftKey == key ? currentDraft : drafts[key]
                var restored = draft
                if let next {
                    restored.text += next.text
                    restored.files += next.files.filter { !draft.files.contains($0) }
                }
                if draftKey == key { setDraft(restored) } else { drafts[key] = restored }
                notify(error.localizedDescription)
            }
        }
    }

    // The in-process engine owns the writer lock and cannot hand off a turn
    // to a background host on project switch or termination.
    func shutDownProject() async {
        await widgetPanel?.cancelAndWait()
        await session?.shutdown()
        session = nil
    }

    private func beginTransition() -> Bool {
        guard !view.loading else { return false }
        guard pendingCreations == 0 else { notify("Wait for agent creation to finish."); return false }
        guard !submitting else { notify("Wait for the message to finish sending."); return false }
        view.loading = true
        view.input.isEditable = false
        view.refresh()
        return true
    }

    private func endTransition() {
        view.loading = false
        view.input.isEditable = true
        view.refresh()
    }

    private func hasActiveWork() async -> Bool {
        guard let engine else { return false }
        let current = await engine.snapshot()
        return current.activeCount > 0 || !current.approvals.isEmpty ||
            current.state.agents.values.contains { !$0.queue.isEmpty }
    }

    private func confirmLeaving(quitting: Bool, active: Bool) -> Bool {
        var reasons = [String]()
        if active { reasons.append("Closing this project interrupts active turns. Queued work waits until you reopen it.") }
        if quitting && (!drafts.isEmpty || !currentDraft.empty) { reasons.append("Your unsent drafts will be discarded.") }
        guard !reasons.isEmpty else { return true }
        let alert = NSAlert()
        alert.messageText = quitting ? "Quit Conductor Metal?" : "Switch projects?"
        alert.informativeText = reasons.joined(separator: "\n\n")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: quitting ? "Quit" : "Switch Projects").hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // Start AppKit's nested termination loop outside the caller's task.
        // The main executor must remain free for the asynchronous shutdown.
        RunLoop.main.perform { NSApp.terminate(nil) }
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard beginTransition() else { return .terminateCancel }
        if engine == nil {
            if confirmLeaving(quitting: true, active: false) { return .terminateNow }
            endTransition()
            return .terminateCancel
        }
        Task {
            let approved = confirmLeaving(quitting: true, active: await hasActiveWork())
            if approved {
                await shutDownProject()
            } else { endTransition() }
            sender.reply(toApplicationShouldTerminate: approved)
        }
        return .terminateLater
    }

    private func installMenus() {
        let bar = NSMenu()
        func submenu(_ title: String) -> NSMenu {
            let menu = NSMenu(title: title)
            bar.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = menu
            return menu
        }
        let app = submenu("Conductor Metal")
        app.addItem(withTitle: "Hide Conductor Metal", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "Quit Conductor Metal", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let file = submenu("File")
        add(file, "Open Project…", .open, "o")
        add(file, "Browse History…", .browse, "o", [.command, .shift])
        add(file, "Switch Project…", .projects)
        add(file, "New Worker…", .worker(nil), "n")
        add(file, "New Ticket…", .page(.newTicket), "t")
        add(file, "Project Settings…", .settings, ",")
        add(file, "Stress Test", .sample)
        file.addItem(.separator())
        file.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let edit = submenu("Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(.separator())
        add(edit, "Search Project…", .projectSearch, "k")
        add(edit, "Search Thread…", .search, "f")
        add(edit, "Attach Files…", .attach, "u")
        let navigation = submenu("View")
        add(navigation, "Toggle Sidebar", .sidebar, "s", [.command, .control])
        add(navigation, "Toggle Inspector", .inspector, "i", [.command, .option])
        add(navigation, "Toggle Side Chats", .sideChat(.toggle), "j")
        add(navigation, "New Side Chat", .sideChat(.new), "j", [.command, .option])
        add(navigation, "Pause or Resume Project", .pause, "p", [.command, .shift])
        add(navigation, "Toggle For You / Full Stream", .stream, "f", [.command, .shift])
        add(navigation, "Go to Latest", .latest, "l", [.command, .shift])
        add(navigation, "Conductor", .thread(Agent.mainID), "1")
        add(navigation, "Overview", .overview, "2")
        add(navigation, "Tickets", .tickets, "3")
        add(navigation, "Message Board", .board, "4")
        navigation.addItem(withTitle: "Previous Thread", action: #selector(moveThread(_:)), keyEquivalent: "[").target = self
        navigation.addItem(withTitle: "Next Thread", action: #selector(moveThread(_:)), keyEquivalent: "]").target = self
        navigation.addItem(withTitle: "Focus Message", action: #selector(focusMessage), keyEquivalent: "l").target = self
        let windows = submenu("Window")
        windows.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windows.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        NSApp.windowsMenu = windows
        NSApp.mainMenu = bar
    }

    private func add(_ menu: NSMenu, _ title: String, _ action: Action, _ key: String = "",
                     _ modifiers: NSEvent.ModifierFlags = .command) {
        let item = menu.addItem(withTitle: title, action: #selector(menuAction(_:)), keyEquivalent: key)
        item.target = self
        item.representedObject = action
        item.keyEquivalentModifierMask = modifiers
    }

    @objc private func menuAction(_ item: NSMenuItem) {
        if let action = item.representedObject as? Action { handle(action) }
    }

    @objc private func focusMessage() {
        guard !view.loading, engine != nil else { return }
        showPage(.thread)
        if view.bounds.width-view.sideWidth < 790 { view.inspectorVisible = false }
        focusAfterDraw = true
        view.refresh()
    }

    @objc private func moveThread(_ item: NSMenuItem) {
        guard let i = view.threads.firstIndex(where: { $0.id == view.selected }) else { return }
        let count = view.threads.count
        handle(.thread(view.threads[(i + (item.keyEquivalent == "[" ? count - 1 : 1)) % count].id))
    }

    @objc private func installWidget() { addInstallAppWidget() }

    @objc private func openLive() {
        if let location { openFolder(location.root, history: false) }
    }

    private func searchProject() {
        guard let session else { return }
        let dialog = Dialog("Search " + view.projectName)
        let field = dialog.field("Find messages across threads")
        guard dialog.show(["Search"]) == 0 else { return }
        let query = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        run { [self] in
            let rows: [TranscriptItem]
            let filtered = view.filtered
            if let engine { rows = try await engine.search(query, forUserOnly: filtered) }
            else if let reader { rows = try await reader.search(query, agent: nil, filtered: filtered) }
            else { return }
            guard self.session === session, view.filtered == filtered else { return }
            let menu = NSMenu()
            for row in rows {
                guard let thread = view.threads.first(where: { $0.id == row.agentID }) else { continue }
                let text = row.text.prefix(90).split(whereSeparator: \.isWhitespace).joined(separator: " ")
                menu.addItem(WidgetMenuItem(thread.name + " · " + text) { [weak self] in
                    guard let self, self.session === session else { return }
                    self.showThread(row.agentID)
                    let result = Dialog(thread.name, row.timestamp.formatted())
                    result.text(row.text)
                    _ = result.show(close: "Done")
                })
            }
            if menu.items.isEmpty { notify("No messages found") }
            else { menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil) }
        }
    }

    private func projectMenu() {
        let menu = NSMenu()
        add(menu, "Open Project…", .open)
        add(menu, "Browse History…", .browse)
        if reader != nil {
            menu.addItem(withTitle: "Open This Project Live", action: #selector(openLive), keyEquivalent: "").target = self
        }
        if engine != nil {
            menu.addItem(withTitle: "Add Install App Widget…", action: #selector(installWidget), keyEquivalent: "").target = self
        }
        if let location {
            menu.addItem(WidgetMenuItem("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([location.root])
            })
            add(menu, "Permissions…", .inspect(.permissions))
            add(menu, "Prompts…", .inspect(.prompts))
            add(menu, "Account and Usage…", .usage)
            add(menu, "Multiplayer…", .network)
            menu.addItem(.separator())
            add(menu, "Overview", .overview)
            add(menu, "Tickets", .tickets)
            add(menu, "Message Board", .board)
        }
        add(menu, view.sidebar ? "Hide Sidebar" : "Show Sidebar", .sidebar)
        if !view.threads.isEmpty {
            let threads = NSMenu()
            for agent in view.threads { add(threads, agent.name + "  " + agent.path, .thread(agent.id)) }
            menu.addItem(withTitle: "Threads", action: nil, keyEquivalent: "").submenu = threads
        }
        if !view.recent.isEmpty {
            menu.addItem(.separator())
            for path in view.recent {
                let suffix = historyPaths.contains(path) ? "  (History)" : ""
                add(menu, (path as NSString).abbreviatingWithTildeInPath + suffix, .recent(path))
            }
        }
        let origin = view.bounds.contains(view.hover) ? view.hover : NSPoint(x: 14, y: 56)
        menu.popUp(positioning: nil, at: origin, in: view)
    }
}

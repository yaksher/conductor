import AppKit
import MetalKit
import ConductorCore

@main @MainActor final class Desktop: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var window: NSWindow!
    var view: Surface!
    static func main() {
        let app = NSApplication.shared
        MetalSettingsDefaults.applyAppearance()
        let delegate = Desktop()
        do {
            guard let gpu = MTLCreateSystemDefaultDevice() else { throw ConductorError("Conductor Metal requires a Metal-capable GPU.") }
            delegate.view = try Surface(canvas: Canvas(gpu))
            if let i = CommandLine.arguments.firstIndex(of:"--benchmark") {
                try delegate.view.benchmark(CommandLine.arguments.dropFirst(i+1).first)
                return
            }
            app.setActivationPolicy(.regular)
            app.delegate = delegate
            withExtendedLifetime(delegate) { app.run() }
        } catch {
            if !CommandLine.arguments.contains("--benchmark") {
                app.setActivationPolicy(.regular)
                let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 240),
                                    styleMask: [.titled], backing: .buffered, defer: false)
                host.title = "Conductor Metal"
                host.center()
                host.makeKeyAndOrderFront(nil)
                app.activate(ignoringOtherApps: true)
                _ = Dialog("Unable to start Conductor", error.localizedDescription).show(close: "Quit", parent: host)
            }
            print(error.localizedDescription)
            exit(1)
        }
    }

    // The sheet and its running task each retain the panel. Keep tracking it
    // after dismissal until the task has stopped the child and revoked access.
    weak var widgetPanel: WidgetPanel?
    let projects = MetalProjects()
    var session: Session?
    var mobileControl: MetalMobileControl?
    var multiplayerPanel: MetalMultiplayerPanel?
    var leasesStarted = false
    private struct ParkedView {
        let side: MetalSideChat
        let human: MetalHumanChat
        let selected: String
        let page: MetalPage
        let inspector: Bool
        let sideVisible: Bool
        let sideChats: [SideChat]
        let offsets: [MetalPage: CGFloat]
        let scope: String

        @MainActor init(_ view: Surface) {
            side = view.sideChat
            human = view.human
            selected = view.selected
            page = view.page
            inspector = view.inspectorVisible
            sideVisible = view.sideChatVisible
            sideChats = view.snapshot.sideChats
            var scroll = view.pageOffsets
            scroll[view.page] = view.pageScroll
            offsets = scroll
            scope = MetalShellPosition.scope(view.snapshot)
        }
    }
    private var parked = [ObjectIdentifier: ParkedView]()
    private var pendingOpen: URL?
    private var positions = [String: MetalShellPosition]()
    private var restoringAnchor: MetalShellPosition?
    private var scope = ""
    private var generation = 0
    var engine: ProjectEngine? { session?.engine }
    var reader: HistoryReader? { session?.reader }
    var location: ProjectLocation? { session?.location }

    private struct Draft {
        var text: String
        var files: [URL]
        var reply: ReplyReference?
        var empty: Bool { text.isEmpty && files.isEmpty && reply == nil }
    }
    private struct ThreadKey: Hashable {
        let project: String
        let agent: String
        let scope: String
    }
    private var drafts = [ThreadKey: Draft]()
    private var draftKey: ThreadKey? {
        guard let engine else { return nil }
        return ThreadKey(project: engine.location.id, agent: view.selected, scope: scope)
    }
    private var submitting = false
    var focusAfterDraw = false
    private var notice: Task<Void, Never>?
    var historyPaths = Set<String>()
    var preferences = UserDefaults.standard

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false
        installMenus()
        window = NSWindow(contentRect: view.frame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "Conductor Metal"
        installUsageRefresh()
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
        view.workspaceContext = { [weak self] in self?.workspaceMenu($0) }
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
        if !args.contains("--demo") && !args.contains("--browse") {
            startHosting()
            if leasesStarted { projects.restore(self, selectRecent: pendingOpen == nil && !args.contains("--project")) }
        }
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(backgroundSettings(_:)),
            name: BackgroundAgent.showSettings, object: String(ProcessInfo.processInfo.processIdentifier))
        if args.contains(BackgroundAgent.settingsArgument) { backgroundSettings(nil) }
        if let url = pendingOpen {
            pendingOpen = nil
            openFolder(url, history: false)
        } else if let i = args.firstIndex(where: { ["--demo", "--project", "--browse"].contains($0) }) {
            if args[i] == "--demo" { handle(.sample) }
            else if i + 1 < args.count, !args[i+1].hasPrefix("--") {
                openFolder(URL(fileURLWithPath: args[i+1]), history: args[i] == "--browse")
            } else { notify("Choose a project folder with \(args[i]) PATH.") }
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first(where: { $0.isFileURL && (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }) else { return }
        guard window != nil else { pendingOpen = url; return }
        window.makeKeyAndOrderFront(nil)
        openFolder(url, history: false)
    }

    private func didDraw() {
        if focusAfterDraw && view.showEditor {
            focusAfterDraw = false
            window.makeFirstResponder(view.input)
        }
        session?.markReadIfVisible()
    }

    func windowDidBecomeKey(_ notification: Notification) { view.refresh() }

    func handle(_ action: Action) {
        guard !view.loading else { return }
        switch action {
        case .worker, .coordinator, .addAgent, .worktrees, .pause, .page(.newTicket):
            guard !view.remoteMode, view.canControl else { return }
        case .control, .stop, .send, .model, .queue:
            guard view.editable else { return }
        default: break
        }
        switch action {
        case .open, .browse:
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = false
            let history: Bool
            if case .browse = action { history = true } else { history = false }
            panel.prompt = history ? "Browse History" : "Open Project"
            panel.message = history ? "Choose a project to view saved conversations." : "Choose an existing folder. Conductor will ask before setting up Git if needed."
            panel.beginSheetModal(for: window) { [weak self] response in
                if response == .OK, let url = panel.url { self?.openFolder(url, history: history) }
            }
        case .recent(let path): openFolder(URL(fileURLWithPath: path), history: historyPaths.contains(path))
        case .sample: switchProject(nil)
        case .projects: projectMenu()
        case .thread(let id): showThread(id)
        case .overview: showPage(.overview)
        case .tickets: showPage(.tickets)
        case .board: showPage(.board)
        case .inspector:
            guard view.page == .thread else { return }
            if view.human.split != nil { view.human.split = nil; view.inspectorVisible = true }
            else if view.sideChatVisible { handleSideChat(.hide); view.inspectorVisible = true }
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
        case .network: if engine != nil { showMultiplayer() }
        case .mobile: showMobile()
        case .human(let action): handleHuman(action)
        case .settings: showProjectSettings()
        case .globalSettings: showGlobalSettings()
        case .setup: newProject()
        case .worktrees: workspaceMenu()
        case .projectSearch: if !view.projectName.isEmpty { metalSearch() }
        case .attach:
            guard view.editable else { return }
            if view.inspectorOverlay { view.inspectorVisible = false; focusAfterDraw = true; view.refresh() }
            performAction(.attach)
        case .ignore: break
        case .stream:
            guard view.page == .thread else { return }
            guard session != nil, view.selected == Agent.mainID else { return }
            saveReadingPosition()
            view.canvas.selection.clear()
            view.filtered.toggle()
            prepareReadingPosition()
            preferences.set(!view.filtered, forKey: "metal.fullStream")
            session?.reload()
        case .latest: if view.page == .thread { restoringAnchor = nil; view.items.latest(); view.refresh() }
        case .sidebar:
            if view.human.split != nil && view.sideWidth == 0 {
                view.human.split = nil
                view.sidebar = true
            } else if view.sideChatVisible && view.sideWidth == 0 {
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
        Task { [weak self, session, generation] in
            guard let self else { return }
            defer { if creatingAgent { self.pendingCreations -= 1 } }
            guard self.session === session, self.generation == generation, !self.view.loading else { return }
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

    func openFolder(_ root: URL, history: Bool) {
        let next = ProjectLocation(root: root)
        if next == location && history == view.preview {
            if history { retry() }
            return
        }
        switchProject(next, history: history)
    }

    private func remember(_ folder: ProjectLocation, history: Bool) {
        if let hidden = preferences.stringArray(forKey: "hiddenProjects"), hidden.contains(folder.id) {
            preferences.set(hidden.filter { $0 != folder.id }, forKey: "hiddenProjects")
        }
        view.recent = [folder.id] + view.recent.filter { $0 != folder.id }.prefix(11)
        if history { historyPaths.insert(folder.id) } else { historyPaths.remove(folder.id) }
        historyPaths.formIntersection(view.recent)
        preferences.set(view.recent, forKey: "metal.recent")
        preferences.set(Array(historyPaths), forKey: "metal.history")
    }

    func switchProject(_ next: ProjectLocation?, history: Bool = false) {
        guard beginTransition() else { return }
        Task {
            defer { endTransition() }
            do {
                guard await prepareMobileDetach() else { return notify("Wait for mobile access to finish updating.") }
                var candidate: Session?
                if let next {
                    if !history {
                        if next.storage == ProjectLocation(root: next.root).storage {
                            guard ConductorInstallation.appURL != nil else {
                                return notify("Use the signed Conductor Metal app to open live projects.")
                            }
                            startHosting()
                        }
                        if !(try await prepareProject(next)) { return }
                    }
                    candidate = try await projects.open(self, location: next, history: history)
                }
                let snapshot = try await candidate?.snapshot() ?? ProjectSnapshot()
                saveReadingPosition()
                saveDraft()
                view.hideSideChatControls()
                if let session, session.engine?.client != nil {
                    view.human.park()
                    parked[ObjectIdentifier(session)] = ParkedView(view)
                } else { view.human.reset() }
                let saved = candidate.flatMap { parked.removeValue(forKey: ObjectIdentifier($0)) }
                await shutDownProject()
                session = candidate
                generation += 1
                view.snapshot = snapshot
                scope = MetalShellPosition.scope(snapshot)
                let sameScope = saved?.scope == scope
                view.reconnecting = false
                view.hits.removeAll()
                view.canvas.selection.clear()
                view.widgetProjectID = next?.id
                view.hidePageControls()
                view.sideChat = saved?.side ?? MetalSideChat()
                view.human = saved?.human ?? MetalHumanChat()
                view.sideChatVisible = false
                view.sideChatScroll = 0
                view.pages = MetalPages()
                view.pages.root = next?.root
                view.page = .thread
                view.pageOffsets = sameScope ? saved?.offsets ?? [:] : [:]
                view.pageScroll = 0
                view.inspectorState = MetalInspector()
                view.inspectorVisible = sameScope ? saved?.inspector ?? true : true
                view.inspectorScroll = 0
                view.chatState = MetalChat()
                view.historyExpanded = false
                view.collapsedTrees.removeAll()
                view.sideScroll = 0
                if let saved, sameScope, candidate?.canOpenConversation(saved.selected) == true,
                   snapshot.state.agents[saved.selected] != nil { view.selected = saved.selected }
                else { view.selected = Agent.mainID }
                view.sample = false
                view.preview = reader != nil
                view.live = engine != nil
                view.status = ""
                notice?.cancel()
                if let next, let candidate {
                    view.projectName = next.name
                    remember(next, history: view.preview)
                    prepareReadingPosition()
                    candidate.start(snapshot)
                    attachMobile()
                    if let saved {
                        view.sideChat.reconcile(saved.sideChats, with: view.snapshot.sideChats, in: view)
                        view.human.update(view, client: engine?.client, resync: true)
                        if sameScope {
                            if saved.page == .human, let id = view.human.primary,
                               view.human.directory?.conversation(id) != nil { handleHuman(.select(id)) }
                            else if saved.page != .thread && saved.page != .human { showPage(saved.page) }
                            if saved.sideVisible, let id = view.sideChat.selected,
                               view.snapshot.visibleSideChats.contains(where: { $0.id == id }) {
                                view.sideChat.show(id, in: view)
                            }
                        }
                    }
                } else { restoringAnchor = nil; view.loadSample() }
                restoreDraft()
                window.title = view.projectName + (view.preview ? " — History" : "") + " — Conductor Metal"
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
            let dialog = Dialog("Signing in to Codex", "Finish signing in to Codex in your browser.")
            if dialog.show(["Cancel Sign In"], close: "Continue", cautious: true) == 0 {
                run { try await engine.cancelLogin() }
            }
        case .ready:
            if view.current.retired { notify("This thread is finished.") }
            else { session.reload() }
        }
    }

    func showPage(_ page: MetalPage) {
        guard !view.projectName.isEmpty else { return }
        if view.page != page {
            view.chatState.mentions.dismiss()
            view.canvas.selection.clear()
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
        if page != .thread && page != .human { pageOpened() }
        view.refresh()
    }

    func showThread(_ id: String, reveal: Bool = true) {
        if view.sample && id == Agent.mainID { showPage(.thread); return }
        guard let session else { return }
        guard session.canOpenConversation(id) else { showPage(.overview); return }
        // delegate() can return before its snapshot gets through the frame batch.
        guard view.snapshot.state.agents[id] != nil else {
            session.pendingSelection = id
            return
        }
        session.pendingSelection = nil
        if reveal && view.page != .thread { showPage(.thread) }
        if id != view.selected {
            view.canvas.selection.clear()
            saveReadingPosition()
            saveDraft()
            view.inspectorScroll = 0
            view.selected = id
            if let agent = view.snapshot.state.agents[id] {
                if agent.retired { view.historyExpanded = true }
                if let tree = agent.workspaceID { view.collapsedTrees.remove(tree) }
            }
            restoreDraft()
            prepareReadingPosition()
            session.reload()
        } else { focusAfterDraw = view.editable; view.refresh() }
    }

    private var currentDraft: Draft { Draft(text: view.input.string, files: view.files, reply: view.chatState.reply) }

    func saveDraft() {
        if let key = draftKey {
            let draft = currentDraft
            drafts[key] = draft.empty ? nil : draft
        }
    }

    func restoreDraft() {
        let draft = draftKey.flatMap { drafts.removeValue(forKey: $0) }
        setDraft(draft)
        focusAfterDraw = view.page == .thread && engine != nil && !view.current.retired
    }

    private func setDraft(_ draft: Draft?) {
        view.input.breakUndoCoalescing()
        view.input.undoManager?.removeAllActions()
        view.input.string = draft?.text ?? ""
        MetalComposerMarkdown.refresh(view.input)
        view.input.setSelectedRange(NSRange(location: view.input.string.utf16.count, length: 0))
        view.files = draft?.files ?? []
        view.chatState.reply = draft?.reply
        view.chatState.mentions.dismiss()
        view.refresh()
    }

    func submit(steer: Bool) {
        guard !submitting, !view.chatState.pendingAttachments, view.editable, let engine, let key = draftKey else { return }
        let draft = currentDraft
        guard !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !draft.files.isEmpty else { return }
        submitting = true
        setDraft(nil)
        view.items.latest()
        Task {
            defer { submitting = false }
            do {
                guard self.engine === engine, scope == key.scope, view.canControl,
                      session?.canOpenConversation(key.agent) == true else {
                    throw ConductorError("The conversation is no longer available.")
                }
                try await engine.submit(draft.text, to: key.agent, files: draft.files, steer: steer,
                                        replyingTo: draft.reply?.itemID)
            }
            catch {
                let next = draftKey == key ? currentDraft : drafts[key]
                var restored = draft
                if let next {
                    restored.reply = next.reply ?? draft.reply
                    restored.text += next.text
                    restored.files += next.files.filter { !draft.files.contains($0) }
                }
                if draftKey == key { setDraft(restored) } else { drafts[key] = restored }
                notify(error.localizedDescription)
            }
        }
    }

    func addImportedFile(_ url: URL, project: String, agent: String) {
        let key = ThreadKey(project: project, agent: agent, scope: scope)
        if key == draftKey {
            if !view.files.contains(url) { view.files.append(url); view.refresh() }
        } else {
            var draft = drafts[key] ?? Draft(text: "", files: [])
            if !draft.files.contains(url) { draft.files.append(url); drafts[key] = draft }
        }
    }

    func shutDownProject() async {
        await widgetPanel?.cancelAndWait()
        if view != nil { view.dismissUsage(); detachMobile() }
        multiplayerPanel = nil
        await projects.park(session)
        session = nil
    }

    private func beginTransition() -> Bool {
        guard !view.loading, window?.attachedSheet == nil else { return false }
        guard !view.chatState.imports.values.contains(where: { $0 > 0 }) else { notify("Wait for attachments to finish importing."); return false }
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

    var unsavedCount: Int {
        drafts.count + (currentDraft.empty ? 0 : 1) + view.sideChat.unsentDraftCount + view.human.unsentDraftCount +
            parked.values.reduce(0) { $0 + $1.side.unsentDraftCount + $1.human.unsentDraftCount }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // Start AppKit's nested termination loop outside the caller's task.
        // The main executor must remain free for the asynchronous shutdown.
        RunLoop.main.perform { NSApp.terminate(nil) }
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard beginTransition() else { return .terminateCancel }
        if !leasesStarted && session == nil && unsavedCount == 0 { return .terminateNow }
        Task {
            let approved = await approveTermination()
            if approved {
                saveReadingPosition()
                await shutDownProject()
                await projects.shutdown()
            } else { endTransition() }
            sender.reply(toApplicationShouldTerminate: approved)
        }
        return .terminateLater
    }

    @objc func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard let action = item.representedObject as? Action else { return !view.loading }
        guard !view.loading else { return false }
        switch action {
        case .open, .browse, .setup, .sample, .projects, .recent, .globalSettings: return true
        case .settings, .network, .sideChat, .mobile: return engine != nil
        case .worker, .worktrees, .page(.newTicket), .pause:
            return engine != nil && !view.remoteMode && view.canControl
        case .inspect: return location != nil && !view.remoteMode
        case .thread(let id): return view.sample || session?.canOpenConversation(id) == true
        case .stream: return session != nil && view.page == .thread && view.selected == Agent.mainID && !view.remoteMode
        case .inspector: return !view.projectName.isEmpty && view.page == .thread && !view.remoteMode
        case .attach: return view.editable
        case .search, .latest: return view.page == .thread && !view.projectName.isEmpty
        default: return !view.projectName.isEmpty
        }
    }

    private func installMenus() {
        let bar = NSMenu()
        func submenu(_ title: String) -> NSMenu {
            let menu = NSMenu(title: title)
            bar.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = menu
            return menu
        }
        let app = submenu("Conductor Metal")
        add(app, "Project Settings…", .settings, ",")
        add(app, "Global Settings…", .globalSettings, ",", [.command, .option])
        app.addItem(.separator())
        app.addItem(withTitle: "Hide Conductor Metal", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "Quit Conductor Metal", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let file = submenu("File")
        add(file, "New Project…", .setup, "n", [.command, .shift])
        add(file, "Open Project…", .open, "o")
        add(file, "Browse History…", .browse, "o", [.command, .shift])
        add(file, "Switch Project…", .projects)
        add(file, "New Worker…", .worker(nil), "n")
        add(file, "New Ticket…", .page(.newTicket), "t")
        add(file, "Manage Worktrees…", .worktrees)
        add(file, "Mobile Control…", .mobile)
        add(file, "Multiplayer…", .network)
        add(file, "Preview HTML…", .inspect(.html))
        add(file, "Show in Finder", .inspect(.finder))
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
        guard !view.loading, engine != nil, view.validThread else { return }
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

    private func projectMenu() {
        let menu = NSMenu()
        add(menu, "New Project…", .setup)
        add(menu, "Open Project…", .open)
        add(menu, "Browse History…", .browse)
        if reader != nil {
            menu.addItem(withTitle: "Open This Project Live", action: #selector(openLive), keyEquivalent: "").target = self
        }
        if engine != nil {
            add(menu, "Mobile Control…", .mobile)
            if view.human.directory?.status != nil { add(menu, "Team Chat…", .human(.list)) }
            add(menu, "Project Settings…", .settings)
            if !view.remoteMode {
                add(menu, "Manage Worktrees…", .worktrees)
                add(menu, "Ask Conductor to Create a Widget…", .inspect(.askForWidget))
                menu.addItem(withTitle: "Add Install App Widget…", action: #selector(installWidget), keyEquivalent: "").target = self
            }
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
        add(menu, "Global Settings…", .globalSettings)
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

extension Desktop {
    private var readingKey: String? {
        guard let location else { return nil }
        return MetalShellPosition.key(project: location.id, scope: scope, agent: view.selected,
                                      filtered: view.filtered && view.selected == Agent.mainID)
    }

    func saveReadingPosition() {
        guard let key = readingKey, session?.page == nil, restoringAnchor == nil else { return }
        positions[key] = view.items.readingAnchor.map { MetalShellPosition(id: $0.id, sequence: $0.sequence) }
        if let position = positions[key] {
            preferences.set(try? JSONEncoder().encode(position), forKey: key)
        } else { preferences.removeObject(forKey: key) }
    }

    func prepareReadingPosition() {
        restoringAnchor = nil
        guard let key = readingKey else { return }
        restoringAnchor = positions[key] ?? preferences.data(forKey: key).flatMap {
            try? JSONDecoder().decode(MetalShellPosition.self, from: $0)
        }
    }

    func restoreReadingPosition() {
        guard let saved = restoringAnchor else { return }
        if !view.items.jump(to: saved.id), view.items.hasEarlier, view.items.firstSequence > saved.sequence {
            session?.loadPage(earlier: true)
        } else { restoringAnchor = nil }
    }

    func scopeChanged(from previous: ProjectSnapshot) {
        generation += 1
        saveDraft()
        saveReadingPosition()
        scope = MetalShellPosition.scope(view.snapshot)
        view.dismissUsage()
        view.hidePageControls()
        view.hideSideChatControls()
        view.sideChatVisible = false
        view.chatState.mentions.dismiss()
        view.chatState = MetalChat()
        view.canvas.selection.clear()
        view.items.reset([])
        view.hits.removeAll()
        view.pages = MetalPages()
        view.pages.root = location?.root
        view.pageOffsets.removeAll()
        view.pageScroll = 0
        if session?.canOpenConversation(view.selected) != true {
            view.selected = Agent.mainID
            showPage(.overview)
        }
        restoreDraft()
        prepareReadingPosition()
        refreshMobile()
    }
}

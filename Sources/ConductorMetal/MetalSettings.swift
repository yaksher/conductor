import AppKit
import ConductorCore

extension Desktop {
    func showProjectSettings(_ page: MetalSettingsPage = .project) {
        guard let engine else {
            if reader != nil { notify("History is read-only. Open a live project to edit settings.") }
            else { showGlobalSettings() }
            return
        }
        MetalSettings(self, engine, page).present()
    }

    func showGlobalSettings() { MetalSettingsGlobal(preferences: sharedPreferences).present(window) }
}

@MainActor final class MetalSettings: NSObject {
    let desktop: Desktop
    let engine: ProjectEngine
    let draft: MetalSettingsDraft
    let dialog: Dialog
    let form = MetalSettingsForm(frame: NSRect(x: 0, y: 0, width: 720, height: 435))
    var snapshot: ProjectSnapshot { desktop.view.snapshot }
    var role: AgentRole
    var promptID: String?
    private let pages: [MetalSettingsPage]
    private let tabs: NSSegmentedControl
    private let body = NSView(frame: NSRect(x: 0, y: 0, width: 744, height: 435))
    private let scroll = NSScrollView()
    private let defaults: NSButton
    private var page: MetalSettingsPage { pages[tabs.selectedSegment] }
    private var watch: Task<Void, Never>?

    init(_ desktop: Desktop, _ engine: ProjectEngine, _ page: MetalSettingsPage) {
        self.desktop = desktop
        self.engine = engine
        let state = desktop.view.snapshot
        let remote = state.multiplayer.isRemote || state.multiplayer.mode == .joining
        role = remote ? .worker : desktop.view.current.role
        draft = MetalSettingsDraft(state.state.settings)
        pages = MetalSettingsPage.allCases.filter { !remote || $0 != .schedules }
        dialog = Dialog("Project settings", engine.location.name, icon: "gearshape", width: 744)
        tabs = dialog.tabs(pages.map(\.rawValue), selected: pages.firstIndex(of: page) ?? 0)
        dialog.custom(body, height: 435)
        defaults = dialog.check("Save these prompts as defaults for new projects")
        super.init()
        tabs.target = self
        tabs.action = #selector(changePage)
        defaults.target = self
        defaults.action = #selector(changeDefaults)
        defaults.toolTip = "Copies the prompt library and role order. Instructions, memory and files stay in this project."
        scroll.frame = body.bounds
        scroll.autoresizingMask = [.width, .height]
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = form
    }

    func present() {
        render()
        dialog.shouldClose = { [weak self] in self?.shouldClose($0) ?? true }
        dialog.present(["Save changes"], parent: desktop.window) { [self] _ in
            watch?.cancel()
            form.clear()
        }
        update()
        watch = Task { [weak self] in
            guard var previous = self?.snapshot else { return }
            var minute = Int(Date().timeIntervalSince1970 / 60)
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, !dialog.busy, dialog.panel.attachedSheet == nil else { continue }
                let next = snapshot
                let now = Int(Date().timeIntervalSince1970 / 60)
                switch page {
                case .account where previous.account != next.account || previous.connection != next.connection || minute != now,
                     .schedules where previous.state.schedules != next.state.schedules,
                     .project where previous.allModels != next.allModels:
                    render()
                default: break
                }
                previous = next
                minute = now
            }
        }
    }

    @objc private func changeDefaults() { draft.useForNewProjects = defaults.state == .on; update() }
    @objc private func changePage() { render(reset: true) }
    func selectPrompts() {
        tabs.selectedSegment = pages.firstIndex(of: .prompts)!
        changePage()
    }

    func render(reset: Bool = false) {
        dialog.panel.makeFirstResponder(nil)
        let origin = reset ? NSPoint.zero : scroll.contentView.bounds.origin
        form.clear()
        body.subviews.forEach { $0.removeFromSuperview() }
        defaults.isHidden = page != .prompts && !draft.useForNewProjects
        if page == .prompts {
            let editor = MetalPromptEditor(library: draft.settings.prompts, standing: draft.settings.instructions,
                                           role: role, selectedID: promptID,
                                           savedDefaults: MetalPromptDefaults.load(from: desktop.sharedPreferences)) { [weak self] library in
                self?.draft.settings.prompts = library
                self?.update()
            }
            editor.onSelection = { [weak self] role, id in self?.role = role; self?.promptID = id }
            editor.frame = body.bounds
            editor.autoresizingMask = [.width, .height]
            body.addSubview(editor)
        } else {
            body.addSubview(scroll)
            switch page {
            case .project: project()
            case .context: context()
            case .permissions: permissions()
            case .account: account()
            case .schedules: schedules()
            case .prompts: break
            }
            scroll.contentView.scroll(to: origin)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        dialog.panel.recalculateKeyViewLoop()
        update()
    }

    func update() {
        guard let save = dialog.buttons.first else { return }
        save.title = draft.isProtected ? "Save changes" : "Done"
        save.toolTip = save.title
        save.isEnabled = draft.hasValidLimits && !dialog.busy
        dialog.problem(draft.hasValidLimits ? "" : MetalSettingsDefaults.invalidMessage)
        MetalChrome.refresh(in: body)
    }

    private func shouldClose(_ index: Int?) -> Bool {
        dialog.panel.makeFirstResponder(nil)
        guard !dialog.busy else { return false }
        guard draft.isProtected else { return true }
        if index == nil {
            Dialog("Discard unsaved project settings?").present(["Discard changes"], close: "Keep editing",
                cautious: true, parent: dialog.panel) { [weak self] in if $0 == 0 { self?.dialog.dismiss() } }
        } else if !draft.hasValidLimits { update() }
        else if draft.settings.permissions.sandbox == .full && draft.initial.permissions.sandbox != .full {
            Dialog("Allow full access for workers?",
                   "Workers and subagents can run commands outside the workspace and use the network without a Codex sandbox. This affects future turns in this project.")
                .present(["Enable full access"], cautious: true, parent: dialog.panel) { [weak self] in
                    if $0 == 0 { self?.save() }
                }
        } else { save() }
        return false
    }

    private func save() {
        perform {
            guard self.desktop.engine === self.engine else { throw ConductorError("This project is no longer open.") }
            let done = try await self.draft.save(defaults: self.desktop.sharedPreferences) { proposed, initial in
                try proposed.prompts.validate(standingInstructions: proposed.instructions)
                try await self.engine.configure(proposed, replacing: initial)
            }
            if done { self.dialog.dismiss() }
        }
    }

    func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard !dialog.busy else { return }
        dialog.panel.makeFirstResponder(nil)
        dialog.busy = true
        tabs.isEnabled = false
        defaults.isEnabled = false
        // Detach the editors while awaiting the dispatcher, including nested
        // prompt controls that aren't managed by the dialog's footer.
        body.subviews.forEach { $0.removeFromSuperview() }
        let status = MetalField(labelWithString: "Working…")
        status.alignment = .center
        status.frame = NSRect(x: 0, y: body.bounds.midY - 12, width: body.bounds.width, height: 24)
        status.textColor = muted.native
        body.addSubview(status)
        MetalChrome.refresh(in: body)
        Task {
            defer {
                tabs.isEnabled = true
                defaults.isEnabled = true
            }
            do {
                try await action()
                dialog.busy = false
                if dialog.panel.isVisible { render() }
            } catch {
                dialog.busy = false
                render()
                dialog.problem(error.localizedDescription)
            }
        }
    }
}

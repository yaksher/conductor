import AppKit
import AVKit
import ConductorCore
import UniformTypeIdentifiers

extension Desktop {
    func handleInspector(_ action: MetalInspectorAction) {
        let state = view.inspectorState
        switch action {
        case .expand:
            state.expanded.toggle()
            view.inspectorScroll = 0
            view.refresh()
        case .older: state.load(view)
        case .copy(let value): inspectorCopy(value)
        default:
            guard let location, !view.loading, !view.sample else { return }
            let agent = view.current
            let tree = view.snapshot.state.workspace(for: agent)
            let directory = tree?.git.path ?? location.root
            switch action {
            case .finder:
                guard agent.workspaceID == nil || tree != nil else { return notify("Checkout unavailable.") }
                NSWorkspace.shared.activateFileViewerSelecting([directory])
            case .changes: inspectChanges(includeNew: true)
            case .html:
                let panel = NSOpenPanel()
                panel.title = "Preview HTML"
                panel.prompt = "Preview"
                panel.directoryURL = directory
                panel.allowedContentTypes = [.html]
                guard panel.runModal() == .OK, let file = panel.url, state === view.inspectorState else { return }
                showHTML(file, root: directory)
            case .menu(let file): artifactMenu(file)
            case .open(let file): openArtifact(file, checkout: directory)
            default:
                guard let engine, !view.preview, !view.snapshot.multiplayer.isRemote,
                      view.snapshot.multiplayer.mode != .joining else { return }
                switch action {
                case .spawn:
                    guard view.editable && agent.role.canSpawnSubagents else { return }
                    createAgent(.subagent, parent: agent, ticket: nil, engine: engine)
                case .permissions: editPermissions(engine)
                case .prompts: editPrompts(agent.role, engine)
                case .choosePin:
                    let panel = NSOpenPanel()
                    panel.title = "Pin a file, folder or app"
                    panel.prompt = "Pin"
                    panel.directoryURL = directory
                    panel.canChooseDirectories = true
                    panel.treatsFilePackagesAsDirectories = false
                    guard panel.runModal() == .OK, let url = panel.url, state === view.inspectorState else { return }
                    guard let file = ProjectArtifact(selectedFile: url) else { return notify("Choose a local file.") }
                    handleInspector(.pin(file, true))
                case .pin(let file, let pinned):
                    guard !pinned || view.dragURL(file) != nil else {
                        return notify("Choose a local file, folder or app without symbolic or hard links.")
                    }
                    do { try state.files?.setPinned(file, pinned); view.refresh() }
                    catch { notify(error.localizedDescription) }
                default: break
                }
            }
        }
    }

    private func inspectorCopy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        notify("Copied to clipboard")
    }

    private func editPermissions(_ engine: ProjectEngine) {
        let initial = view.snapshot.state.settings
        var proposed = initial
        var p = initial.permissions
        let dialog = Dialog("Project permissions", "These settings apply across the project. Coordinators and Conductor helpers stay read only.")
        dialog.label("Worker sandbox")
        let sandbox = dialog.picker(Sandbox.allCases.map(\.title), selected: Sandbox.allCases.firstIndex(of: p.sandbox) ?? 0)
        dialog.label("Approval mode")
        let mode = dialog.picker(ApprovalMode.allCases.map(\.title), selected: ApprovalMode.allCases.firstIndex(of: p.mode) ?? 0)
        dialog.label("Custom approval categories")
        let options: [(String, WritableKeyPath<PermissionSettings, Bool>)] = [
            ("Sandbox escalation", \.sandboxApproval), ("Rules", \.rules), ("Skills", \.skills),
            ("Permission requests", \.requestPermissions), ("MCP requests", \.mcpElicitations),
            ("Auto-review custom requests", \.autoReviewCustom)
        ]
        let checks = options.map { dialog.check($0.0, on: p[keyPath: $0.1]) }
        guard dialog.confirm("Save"), self.engine === engine else { return }
        p.sandbox = Sandbox.allCases[sandbox.indexOfSelectedItem]
        p.mode = ApprovalMode.allCases[mode.indexOfSelectedItem]
        for (option, check) in zip(options, checks) { p[keyPath: option.1] = check.state == .on }
        if p.sandbox == .full || p.mode == .never {
            guard Dialog("Apply these permissions?", "Sandbox • \(p.sandbox.title)\nApproval • \(p.mode.title)").confirm("Apply") else { return }
        }
        proposed.permissions = p
        run { try await engine.configure(proposed, replacing: initial) }
    }

    private func editPrompts(_ role: AgentRole, _ engine: ProjectEngine) {
        let initial = view.snapshot.state.settings
        var proposed = initial
        let library = initial.prompts
        let assigned = library.assigned(to: role)
        let options = assigned + library.prompts.filter { !assigned.contains($0) }
        let chooser = Dialog(role.title + " prompts", "Shared edits affect every assigned role.")
        let picker = chooser.picker(options.map { (assigned.contains($0) ? "✓ " : "") + $0.name } + ["New prompt…"])
        guard chooser.show(["Edit"]) == 0, self.engine === engine else { return }
        let index = picker.indexOfSelectedItem
        let new = !options.indices.contains(index)
        var prompt = new ? InstructionPrompt(name: "", text: "") : options[index]
        let dialog = Dialog("Edit prompt")
        let name = dialog.field("Name", prompt.name)
        let body = dialog.text(prompt.text, edit: true, height: 240)
        let roles = AgentRole.allCases.map { dialog.check($0.title, on: new ? $0 == role : library.roles(for: prompt.id).contains($0)) }
        guard dialog.confirm("Save"), self.engine === engine else { return }
        prompt.name = name.stringValue
        prompt.text = body.string
        if new { proposed.prompts.add(prompt) } else { proposed.prompts.update(prompt) }
        for (role, check) in zip(AgentRole.allCases, roles) {
            proposed.prompts.assign(prompt.id, to: role, enabled: check.state == .on)
        }
        run { try await engine.configure(proposed, replacing: initial) }
    }

    private func inspectChanges(includeNew: Bool) {
        guard let location else { return }
        let agent = view.current, owner = view.inspectorState
        let tree = view.snapshot.state.workspace(for: agent)
        guard agent.workspaceID == nil || tree != nil else { return notify("Checkout unavailable.") }
        let directory = tree?.git.path ?? location.root
        run { [self] in
            let result: GitInspection
            if let engine {
                result = try await engine.inspect(workspaceID: agent.workspaceID, includeUntrackedContents: includeNew)
            } else {
                result = try await Task.detached {
                    try GitWorktrees(root: location.root, storage: location.worktrees)
                        .inspect(path: directory, includeUntrackedContents: includeNew)
                }.value
            }
            guard view.inspectorState === owner, view.selected == agent.id else { return }
            let dialog = Dialog("Review changes", directory.path + "\n" + (tree.map { "Changes since " + $0.git.base.prefix(10) } ?? "Uncommitted changes against HEAD"))
            let editor = dialog.text(result.isClean && result.diff.isEmpty ? "This checkout is clean." : result.summary + "\n\n" + result.diff, height: 360)
            editor.layoutManager?.allowsNonContiguousLayout = true
            if let storage = editor.textStorage {
                let source = editor.string as NSString
                var start = 0
                storage.beginEditing()
                while start < source.length {
                    let range = source.lineRange(for: NSRange(location: start, length: 0))
                    let color: NSColor? = switch source.character(at: start) {
                    case 43: .systemGreen
                    case 45: .systemRed
                    case 64: .systemTeal
                    default: nil
                    }
                    if let color { storage.addAttribute(.foregroundColor, value: color, range: range) }
                    start = NSMaxRange(range)
                }
                storage.endEditing()
            }
            let menu = Menu()
            menu.add(includeNew ? "Hide New Files" : "Show New Files") { self.inspectChanges(includeNew: !includeNew) }
            menu.add("Copy Checkout Path") { self.inspectorCopy(directory.path) }
            menu.add("Show Checkout") { NSWorkspace.shared.activateFileViewerSelecting([directory]) }
            var actions = ["Refresh", "Options…"]
            if !result.diff.isEmpty { actions.append("Copy Diff") }
            switch dialog.show(actions, close: "Close") {
            case 0: inspectChanges(includeNew: includeNew)
            case 1: menu.show()
            case 2: inspectorCopy(result.diff)
            default: break
            }
        }
    }

    private func artifactMenu(_ file: ProjectArtifact) {
        let menu = Menu()
        if [.image, .video, .audio].contains(file.kind) || ["html", "htm"].contains(file.url.pathExtension.lowercased()) {
            menu.add("Preview") { self.handleInspector(.open(file)) }
        }
        if file.kind == .app || file.isDocument {
            menu.add(file.kind == .app ? "Open App…" : "Open in Default App") {
                guard let root = self.location?.root else { return }
                self.openArtifact(file, checkout: self.view.snapshot.state.workspace(for: self.view.current)?.git.path ?? root, preview: false)
            }
        }
        menu.add("Show in Finder") {
            guard let url = self.view.dragURL(file) else { return self.notify("File unavailable.") }
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
        if let agent = file.agentID, let message = file.messageID, view.threads.contains(where: { $0.id == agent }) {
            menu.add("Show in Chat") { self.showSource(file, agent: agent, message: message) }
        }
        menu.add("Copy Path") { self.inspectorCopy(file.url.path) }
        menu.show()
    }

    private func showSource(_ file: ProjectArtifact, agent: String, message: String) {
        guard view.threads.contains(where: { $0.id == agent }),
              !view.filtered || agent != Agent.mainID || file.sourceIsForUser == true else { return notify("Source unavailable in this stream.") }
        if view.inspectorOverlay { view.inspectorVisible = false }
        showThread(agent)
        let owner = view.inspectorState, filtered = view.filtered
        owner.jump?.cancel()
        owner.jump = Task { [weak self, weak owner] in
            var previous: Int64?
            for _ in 0..<400 {
                guard let self, let owner, !Task.isCancelled, view.inspectorState === owner, view.selected == agent,
                      view.filtered == filtered, view.page == .thread else { return }
                if view.items.jump(to: message) { view.refresh(); return }
                if !view.items.items.isEmpty {
                    guard view.items.hasEarlier, view.items.firstSequence > file.sequence else { break }
                    if previous != view.items.firstSequence { previous = view.items.firstSequence; view.earlier?() }
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            self?.notify("This message is no longer available.")
        }
    }

    private func openArtifact(_ file: ProjectArtifact, checkout: URL, preview: Bool = true) {
        guard let url = view.dragURL(file), let location else { return notify("File unavailable.") }
        if preview && ["html", "htm"].contains(url.pathExtension.lowercased()) {
            let roots = [location.root] + view.snapshot.state.workspaces.map(\.git.path)
            if let root = roots.filter({ file.isInside($0) }).max(by: { $0.pathComponents.count < $1.pathComponents.count }) {
                return showHTML(url, root: root)
            }
        }
        if file.kind == .app || !file.isInside(checkout) {
            guard Dialog(file.kind == .app ? "Open this application?" : "Follow a link outside this checkout?", url.path)
                .confirm("Continue"), view.dragURL(file) == url else { return }
        }
        if preview && [.image, .audio, .video].contains(file.kind) {
            let owner = view.inspectorState
            run { [self] in
                let alert = NSAlert()
                alert.messageText = file.name
                let frame = NSRect(x: 0, y: 0, width: 600, height: file.kind == .audio ? 80 : 380)
                let player = AVPlayerView(frame: frame)
                if file.kind == .image {
                    let result = await InspectorMedia.shared.preview(file, pixels: 2048)
                    guard let image = result.image else { throw ConductorError(result.failure?.rawValue ?? "Image unavailable.") }
                    let imageView = NSImageView(frame: frame)
                    imageView.image = NSImage(cgImage: image, size: .zero)
                    imageView.imageScaling = .scaleProportionallyUpOrDown
                    alert.accessoryView = imageView
                } else {
                    let asset = try await InspectorMedia.shared.playableAsset(file)
                    player.player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
                    alert.accessoryView = player
                }
                guard view.inspectorState === owner else { return }
                alert.runModal()
                player.player?.pause()
            }
        } else if file.kind == .app {
            let config = NSWorkspace.OpenConfiguration()
            config.createsNewApplicationInstance = Bundle(url: url)?.bundleIdentifier == Bundle.main.bundleIdentifier && url != Bundle.main.bundleURL
            NSWorkspace.shared.openApplication(at: url, configuration: config) { _, error in
                if let error { Task { @MainActor in self.notify(error.localizedDescription) } }
            }
        } else if file.documentURL == url {
            if !NSWorkspace.shared.open(url) { notify("Couldn’t open " + url.path) }
        } else { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    }

    private func showHTML(_ file: URL, root: URL) {
        do { _ = try PreviewFiles(file: file, root: root) }
        catch { return notify(error.localizedDescription) }
        let alert = NSAlert()
        alert.messageText = file.lastPathComponent
        alert.informativeText = "Offline preview"
        let session = PreviewSession(file: file, root: root) { [weak alert] error in
            alert?.informativeText = error ?? "Offline preview"
        }
        let web = session.makeWebView()
        let bounds = window.screen?.visibleFrame ?? window.frame
        web.frame.size = CGSize(width: min(960, bounds.width-200), height: min(620, bounds.height-260))
        alert.accessoryView = web
        alert.addButton(withTitle: "Close")
        alert.runModal()
        session.close(web)
    }
}

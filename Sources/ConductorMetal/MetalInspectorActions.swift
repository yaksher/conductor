import AppKit
import AVKit
import ConductorCore
import UniformTypeIdentifiers

extension Desktop {
    func handleInspector(_ action: MetalInspectorAction) {
        let state = view.inspectorState
        switch action {
        case .command(let source, let agentID): reviewCommand(source, agentID: agentID)
        case .askForWidget: askForWidget()
        case .expand:
            state.expanded.toggle()
            view.inspectorScroll = 0
            view.refresh()
        case .older: state.load(view)
        case .copy(let value): inspectorCopy(value)
        default:
            guard let location, !view.loading, !view.sample, !view.snapshot.multiplayer.isRemote, view.snapshot.multiplayer.mode != .joining else { return }
            let agent = view.current
            let tree = view.snapshot.state.workspace(for: agent)
            let directory = tree?.git.path ?? location.root
            switch action {
            case .finder:
                guard agent.workspaceID == nil || tree != nil else { return notify("Checkout unavailable.") }
                NSWorkspace.shared.activateFileViewerSelecting([directory])
            case .changes: inspectChanges(workspaceID: agent.workspaceID)
            case .html:
                guard agent.workspaceID == nil || tree != nil else { return notify("Checkout unavailable.") }
                let panel = NSOpenPanel()
                panel.title = "Preview HTML"
                panel.prompt = "Preview"
                panel.directoryURL = directory
                panel.allowedContentTypes = [.html]
                panel.beginSheetModal(for: window) { [weak self] response in
                    guard let self, response == .OK, let url = panel.url, state === self.view.inspectorState,
                          self.view.selected == agent.id, self.location == location,
                          !self.view.snapshot.multiplayer.isRemote, self.view.snapshot.multiplayer.mode != .joining else { return }
                    self.showHTML(url, root: directory)
                }
            case .menu(let file): artifactMenu(file)
            case .open(let file): openArtifact(file, checkout: directory)
            default:
                guard let engine, !view.preview, !view.snapshot.multiplayer.isRemote,
                      view.snapshot.multiplayer.mode != .joining else { return }
                switch action {
                case .spawn:
                    guard view.editable && agent.role.canSpawnSubagents else { return }
                    createAgent(.subagent, parent: agent, ticket: nil, engine: engine)
                case .permissions: showProjectSettings(.permissions)
                case .prompts: showProjectSettings(.prompts)
                case .choosePin:
                    let panel = NSOpenPanel()
                    panel.title = "Pin a file, folder or app"
                    panel.prompt = "Pin"
                    panel.directoryURL = directory
                    panel.canChooseDirectories = true
                    panel.treatsFilePackagesAsDirectories = false
                    panel.beginSheetModal(for: window) { [weak self] response in
                        guard let self, response == .OK, let url = panel.url, state === self.view.inspectorState,
                              self.view.selected == agent.id, self.location == location else { return }
                        guard let file = ProjectArtifact(selectedFile: url) else { return self.notify("Choose a local file.") }
                        self.handleInspector(.pin(file, true))
                    }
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

    func inspectChanges(workspaceID: String?, includeNew: Bool = true) {
        guard let location, !view.loading, !view.sample, !view.snapshot.multiplayer.isRemote,
              view.snapshot.multiplayer.mode != .joining else { return }
        let owner = view.inspectorState
        let tree = view.snapshot.state.workspaces.first { $0.id == workspaceID }
        guard workspaceID == nil || tree != nil else { return notify("Checkout unavailable.") }
        let directory = tree?.git.path ?? location.root
        let branch = tree?.git.branch ?? owner.branch
        let base = tree.map { "Changes since " + $0.git.base.prefix(10) } ?? "Uncommitted changes against HEAD"
        let sheet = MetalInspectorChanges(branch: branch, directory: directory, base: base, includeNew: includeNew)
        sheet.present(in: window) { [weak self] showNew in
            guard let self, self.location == location, view.inspectorState === owner,
                  !view.loading, !view.snapshot.multiplayer.isRemote, view.snapshot.multiplayer.mode != .joining,
                  workspaceID == nil || view.snapshot.state.workspaces.contains(where: {
                      $0.id == workspaceID && $0.git.path == directory
                  }) else { throw ConductorError("Checkout unavailable.") }
            if let engine {
                return try await engine.inspect(workspaceID: workspaceID, includeUntrackedContents: showNew)
            }
            return try await Task.detached {
                try GitWorktrees(root: location.root, storage: location.worktrees)
                    .inspect(path: directory, includeUntrackedContents: showNew)
            }.value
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
        jumpToMessage(message, in: agent, sequence: file.sequence)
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
                let dialog = Dialog(file.name, url.path, icon: "eye", width: 680)
                let frame = NSRect(x: 0, y: 0, width: 600, height: file.kind == .audio ? 80 : 380)
                let player = AVPlayerView(frame: frame)
                if file.kind == .image {
                    let result = await InspectorMedia.shared.preview(file, pixels: 2048)
                    guard let image = result.image else { throw ConductorError(result.failure?.rawValue ?? "Image unavailable.") }
                    let imageView = NSImageView(frame: frame)
                    imageView.image = NSImage(cgImage: image, size: .zero)
                    imageView.imageScaling = .scaleProportionallyUpOrDown
                    dialog.custom(imageView, height: frame.height)
                } else {
                    let asset = try await InspectorMedia.shared.playableAsset(file)
                    player.player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
                    dialog.custom(player, height: frame.height)
                }
                guard view.inspectorState === owner, view.dragURL(file) == url else { return }
                dialog.present(close: "Close", parent: window) { _ in
                    player.player?.pause()
                    player.player = nil
                }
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
        let bounds = window.screen?.visibleFrame ?? window.frame
        let dialog = Dialog(file.lastPathComponent, icon: "globe", width: min(960, max(360, bounds.width-180)))
        let status = MetalField(wrappingLabelWithString: "Offline preview")
        status.textColor = muted.native
        status.isSelectable = true
        dialog.custom(status, height: 34)
        let session = PreviewSession(file: file, root: root) { [weak status] error in
            guard let status else { return }
            status.stringValue = error ?? "Offline preview"
            status.textColor = error == nil ? muted.native : MetalColor.trouble.native
            MetalChrome.refresh(in: status)
        }
        let web = session.makeWebView()
        dialog.custom(web, height: min(620, max(240, bounds.height-290)))
        dialog.present(close: "Close", parent: window) { _ in session.close(web) }
    }
}

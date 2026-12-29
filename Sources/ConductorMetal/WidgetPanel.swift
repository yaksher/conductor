import AppKit
import ConductorCore

extension Desktop {
    @objc func askForWidget() {
        guard view.localWidgets, !view.loading, engine != nil else { return notify("Open a local project to create widgets.") }
        showThread(Agent.mainID)
        guard view.selected == Agent.mainID, view.editable else { return }
        if view.input.string.isEmpty && view.files.isEmpty {
            view.input.insertText("Create a project widget that ", replacementRange: NSRange(location: 0, length: 0))
        }
        window.makeFirstResponder(view.input)
        view.refresh()
    }

    func addInstallAppWidget() {
        guard let engine, view.localWidgets else { notify("Open a local project to add widgets."); return }
        run { try await engine.installAppWidget() }
    }

    func widgetMenu(_ widget: ProjectWidget) {
        guard let engine, let event = NSApp.currentEvent, view.localWidgets else { return }
        let menu = NSMenu()
        menu.addItem(WidgetMenuItem("Review Script…") { [weak self] in
            guard let self, self.engine === engine else { return }
            self.presentWidget(widget, file: nil, review: true)
        })
        menu.addItem(WidgetMenuItem("Choose File…") { [weak self] in
            guard let self, self.engine === engine else { return }
            let picker = NSOpenPanel()
            picker.canChooseDirectories = true
            picker.treatsFilePackagesAsDirectories = false
            picker.beginSheetModal(for: self.window) { [weak self] response in
                guard response == .OK, let file = picker.url, let self, self.engine === engine else { return }
                self.runWidget(widget, file: file)
            }
        })
        menu.addItem(.separator())
        menu.addItem(WidgetMenuItem("Remove Widget…") { [weak self] in
            guard let self, self.engine === engine else { return }
            let dialog = Dialog("Remove “" + widget.name + "”?", "This removes the widget from this project.", icon: "trash")
            guard dialog.show(["Remove"], cautious: true, parent: self.window) == 0,
                  self.engine === engine, self.view.localWidgets else { return }
            self.run { try await engine.removeWidget(widget) }
        })
        MetalMenu.popUp(menu, at: view.convert(event.locationInWindow, from: nil), in: view)
    }

    func reviewWidget(_ widget: ProjectWidget) {
        presentWidget(widget, file: nil, review: true)
    }

    func runWidget(_ widget: ProjectWidget, file: URL?) {
        presentWidget(widget, file: file, review: file != nil)
    }

    private func presentWidget(_ widget: ProjectWidget, file: URL?, review: Bool) {
        guard !view.loading, widgetPanel == nil, window.attachedSheet == nil,
              let engine, engine.location == location, view.localWidgets,
              view.snapshot.state.widgets?.contains(widget) == true else {
            notify("Reopen the current widget in its local project.")
            return
        }
        let paths = [engine.location.root, file].compactMap { $0 }
        guard paths.allSatisfy({ $0.isFileURL && LocalCommand.reviewable($0.path) &&
            !$0.path.contains("\n") && !$0.path.contains("\t") }), LocalCommand.reviewable(widget.script) else {
            notify("The widget or file path cannot be displayed safely.")
            return
        }
        let panel = WidgetPanel(widget: widget, file: file, engine: engine)
        widgetPanel = panel
        panel.show(in: window, review: review) { [weak self] in
            guard let self, self.engine === engine, self.location == engine.location, !self.view.loading, self.view.localWidgets else { return false }
            let state = self.view.snapshot.state
            return state.widgets?.contains(widget) == true && !state.paused && !state.conductor.paused
        }
    }
}

/// AppKit provides native selection and scrolling for the script and the bounded output.
@MainActor final class WidgetPanel: NSObject {
    private struct Grant {
        let widget: ProjectWidget
        let file: URL?
        let engine: ProjectEngine
        var trustKey: String { "widgetApproval." + widget.id + "." + engine.location.id }
    }

    private let grant: Grant?
    private let command: LocalCommand
    private let dialog: Dialog
    let text: NSTextView
    let caption = MetalField(wrappingLabelWithString: "")
    private let trust: NSButton?
    var run: NSButton { dialog.buttons[0] }
    private var cancel: NSButton { dialog.buttons[1] }
    var available: (() -> Bool)?
    var job: Task<Void, Never>?
    convenience init(widget: ProjectWidget, file: URL?, engine: ProjectEngine) {
        let command = LocalCommand(source: widget.script, directory: engine.location.root, agentID: nil)
        self.init(command: command, grant: Grant(widget: widget, file: file, engine: engine))
    }

    convenience init(command: LocalCommand) {
        self.init(command: command, grant: nil)
    }

    private init(command: LocalCommand, grant: Grant?) {
        self.command = command
        self.grant = grant
        let warning = grant == nil
            ? "This runs in /bin/zsh on this Mac with your permissions, outside the Codex sandbox. Review every line before continuing."
            : "This zsh script runs with your Mac permissions, outside the agent sandbox. It can use all Conductor project tools. Review the commands and any files they run."
        let dialog = Dialog(grant?.widget.name ?? "Run a local command", warning, icon: "terminal", width: 590)
        self.dialog = dialog
        dialog.section("Working directory", icon: "folder")
        dialog.label(command.directory.path)
        if let file = grant?.file {
            dialog.section("Input file", icon: "doc")
            dialog.label(file.path)
        }
        dialog.section(grant == nil ? "Command" : "Script", icon: "chevron.left.forwardslash.chevron.right")
        text = dialog.text(command.source, height: 190)
        if let grant, grant.file == nil {
            let approved = UserDefaults.standard.string(forKey: grant.trustKey) == grant.widget.revision.uuidString
            trust = dialog.check("Run this version on click without asking again", on: approved)
        } else {
            trust = nil
        }
        super.init()
        caption.textColor = muted.native
        caption.isSelectable = true
        dialog.custom(caption, height: 35)
    }

    func show(in parent: NSWindow, review: Bool, available: @escaping () -> Bool) {
        self.available = available
        dialog.shouldClose = { [weak self] action in
            guard let self else { return true }
            if action == 0 { self.launch(); return false }
            if let job = self.job {
                self.cancel.isEnabled = false
                self.caption.stringValue = "Stopping…"
                MetalChrome.refresh(in: self.caption)
                job.cancel()
                return false
            }
            return true
        }
        dialog.present([grant == nil ? "Run Locally" : "Run Widget"], close: "Cancel",
                       cautious: true, parent: parent) { [self] _ in
            self.available = nil
            job?.cancel()
        }
        if !review && trust?.state == .on { launch() }
    }

    private func launch() {
        guard job == nil, !run.isHidden else { return }
        defer { MetalChrome.refresh(in: caption) }
        guard available?() == true, MetalCommand.checkedDirectory(command.directory) == command.directory,
              LocalCommand.reviewable(command.source) else {
            caption.stringValue = grant == nil ? "The command or its working directory is no longer available."
                : "Resume the project or reopen the current version of the widget."
            run.isEnabled = false
            return
        }
        if let grant, grant.file == nil {
            UserDefaults.standard.set(trust?.state == .on ? grant.widget.revision.uuidString : nil, forKey: grant.trustKey)
        }
        run.isHidden = true
        trust?.isHidden = true
        cancel.frame = run.frame
        cancel.title = "Stop"
        cancel.toolTip = cancel.title
        caption.stringValue = "Running…"
        text.string = command.source + "\n\nOutput\n"
        text.scrollToEndOfDocument(nil)
        job = Task { [self] in
            do {
                try Task.checkCancellation()
                let progress: @Sendable (LocalCommand.Output) async -> Void = { [weak self] output in
                    await self?.update(output)
                }
                let status: Int32
                if let grant {
                    status = try await grant.engine.executeWidget(grant.widget, file: grant.file, command: command, progress: progress)
                } else {
                    status = try await command.execute(progress: progress)
                }
                try Task.checkCancellation()
                caption.stringValue = "Exited with status \(status)"
            } catch {
                caption.stringValue = Task.isCancelled ? "Cancelled" : error.localizedDescription
            }
            cancel.title = "Close"
            cancel.toolTip = cancel.title
            cancel.isEnabled = true
            job = nil
            MetalChrome.refresh(in: caption)
        }
    }

    private func update(_ output: LocalCommand.Output) {
        text.string = command.source + "\n\nOutput\n" + String(decoding: output.bytes, as: UTF8.self)
        if output.truncated { text.string += "\n\n[Output limited to the first 64 KiB]" }
    }

    func cancelAndWait() async {
        available = nil
        let running = job
        running?.cancel()
        dialog.dismiss()
        await running?.value
    }
}

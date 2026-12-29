import AppKit
import ConductorCore

extension Desktop {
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
            let alert = NSAlert()
            alert.messageText = "Remove “" + widget.name + "” from this project?"
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Remove").hasDestructiveAction = true
            alert.beginSheetModal(for: self.window) { [weak self] response in
                guard response == .alertSecondButtonReturn, let self, self.engine === engine else { return }
                self.run { try await engine.removeWidget(widget) }
            }
        })
        NSMenu.popUpContextMenu(menu, with: event, for: view)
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
    let widget: ProjectWidget
    let file: URL?
    let engine: ProjectEngine
    let panel = NSPanel(contentRect: Rect(x:0,y:0,width:580,height:466),
                        styleMask: [.titled], backing: .buffered, defer: false)
    let text = NSTextView()
    let caption = NSTextField(wrappingLabelWithString: "")
    let trust = NSButton(checkboxWithTitle: "Run this version on click without asking again", target: nil, action: nil)
    let run = NSButton(title: "Run Widget",target:nil,action:nil)
    let cancel = NSButton(title: "Cancel",target:nil,action:nil)
    var available: (() -> Bool)?
    var job: Task<Void, Never>?
    var trustKey: String { "widgetApproval." + widget.id + "." + engine.location.id }

    init(widget: ProjectWidget, file: URL?, engine: ProjectEngine) {
        self.widget = widget
        self.file = file
        self.engine = engine
        super.init()
        panel.title = widget.name
        panel.isReleasedWhenClosed = false
        let content = panel.contentView!
        let title = NSTextField(labelWithString: widget.name)
        title.font = .systemFont(ofSize: 19, weight: .semibold)
        title.frame = Rect(x:20,y:415,width:540,height:28)
        content.addSubview(title)
        caption.frame = Rect(x:20,y:350,width:540,height:60)
        caption.stringValue = "This zsh script runs with your Mac permissions, outside the agent sandbox. It can use all Conductor project tools. Review the commands and any files they run."
        caption.isSelectable = true
        content.addSubview(caption)
        let scroll = NSScrollView(frame: Rect(x:20,y:94,width:540,height:248))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        text.frame.size = scroll.contentSize
        text.isRichText = false
        text.isEditable = false
        text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        text.textContainerInset = NSSize(width:6,height:8)
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.autoresizingMask = .width
        text.textContainer?.widthTracksTextView = true
        text.maxSize = NSSize(width:10000,height:CGFloat.greatestFiniteMagnitude)
        scroll.documentView = text
        content.addSubview(scroll)
        var header = "Project directory\n" + engine.location.root.path
        if let file { header += "\n\nInput file\n" + file.path }
        text.string = header + "\n\nScript\n" + widget.script
        trust.frame = Rect(x:20,y:60,width:540,height:24)
        trust.isHidden = file != nil
        trust.state = UserDefaults.standard.string(forKey: trustKey) == widget.revision.uuidString ? .on : .off
        content.addSubview(trust)
        run.frame = Rect(x:437,y:15,width:130,height:34)
        run.target = self
        run.action = #selector(launch)
        content.addSubview(run)
        cancel.frame = Rect(x:327,y:15,width:110,height:34)
        cancel.target = self
        cancel.action = #selector(stopOrClose)
        cancel.keyEquivalent = "\u{1b}"
        content.addSubview(cancel)
    }

    func show(in parent: NSWindow, review: Bool, available: @escaping () -> Bool) {
        self.available = available
        parent.beginSheet(panel) { [self] _ in job?.cancel() }
        if !review && file == nil && trust.state == .on { launch() }
    }

    @objc private func launch() {
        guard job == nil, !run.isHidden else { return }
        let root = engine.location.root
        guard available?() == true, root.resolvingSymlinksInPath() == root else {
            caption.stringValue = "Resume the project or reopen the current version of the widget."
            return
        }
        if file == nil {
            UserDefaults.standard.set(trust.state == .on ? widget.revision.uuidString : nil, forKey: trustKey)
        }
        let command = LocalCommand(source: widget.script, directory: root, agentID: nil)
        run.isHidden = true
        trust.isHidden = true
        cancel.frame = run.frame
        cancel.title = "Stop"
        caption.stringValue = "Running…"
        text.string = ""
        job = Task { [self] in
            do {
                try Task.checkCancellation()
                let status = try await engine.executeWidget(widget, file: file, command: command) { [weak self] output in
                    await self?.update(output)
                }
                try Task.checkCancellation()
                caption.stringValue = "Exited with status \(status)"
            } catch {
                caption.stringValue = Task.isCancelled ? "Cancelled" : error.localizedDescription
            }
            cancel.title = "Close"
            cancel.isEnabled = true
            job = nil
        }
    }

    private func update(_ output: LocalCommand.Output) {
        text.string = String(decoding: output.bytes, as: UTF8.self)
        if output.truncated { text.string += "\n\n[Output limited to the first 64 KiB]" }
    }

    @objc private func stopOrClose() {
        guard let job else { dismiss(); return }
        cancel.isEnabled = false
        caption.stringValue = "Stopping…"
        job.cancel()
    }

    func cancelAndWait() async {
        available = nil
        let running = job
        dismiss()
        await running?.value
    }

    private func dismiss() {
        job?.cancel()
        panel.sheetParent?.endSheet(panel)
    }
}

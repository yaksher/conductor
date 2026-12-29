import AppKit
import ConductorCore

extension Desktop {
    func newProject() {
        let panel = NSSavePanel()
        panel.title = "Create a local Git project"
        panel.prompt = "Create"
        panel.message = "Conductor creates a new folder, a Git repository, and an empty first commit."
        panel.nameFieldStringValue = "Untitled"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            self.run { [self] in
                let location = try await Task.detached(priority: .userInitiated) {
                    try ProjectLocation.create(at: url)
                }.value
                self.openFolder(location.root, history: false)
            }
        }
    }

    func prepareProject(_ location: ProjectLocation) async throws -> Bool {
        guard let plan = try await Task.detached(priority: .userInitiated, operation: {
            try location.requiredSetup()
        }).value else { return true }
        var files: MetalSetupFiles?
        var errorText: String?
        while true {
            let dialog = Dialog("Set up this folder for Conductor?", plan.location.root.path, icon: "folder", width: 560)
            dialog.label("Conductor uses Git to isolate workers and save tickets in .conductor/tasks.")
            dialog.label(plan.createsRepository
                ? "Conductor will create a local Git repository and a first commit on main. Nothing will be uploaded."
                : "Conductor will create the first commit on \(plan.branch). Existing files and staged changes will stay as they are.")
            let choose = plan.createsRepository && files == nil
            if let files, !files.paths.isEmpty {
                dialog.section("Include in first commit")
                dialog.custom(files, height: 212)
            } else {
                if files != nil { dialog.label("No files available to include. Git ignore rules apply.") }
                dialog.label("The first commit will be empty. Workers can use existing files once you commit them.")
            }
            if let errorText { dialog.label(errorText) }
            let buttons = choose ? ["Initialize and Open", "Choose files to include…"] : ["Initialize and Open"]
            guard let action = dialog.show(buttons, cautious: true, parent: window) else { return false }
            do {
                if action == 1 {
                    let candidates = try await Task.detached { try plan.candidateFiles() }.value
                    files = MetalSetupFiles(candidates)
                    errorText = nil
                    continue
                }
                guard action == 0 else { return false }
                let selected = files?.selected ?? []
                try await Task.detached(priority: .userInitiated) { try plan.initialize(including: selected) }.value
                return true
            } catch { errorText = error.localizedDescription }
        }
    }
}

@MainActor final class MetalSetupFiles: NSView, NSTableViewDataSource, NSTableViewDelegate {
    let paths: [String]
    private(set) var selected = Set<String>()
    private let table = NSTableView()
    private let summary = MetalField(wrappingLabelWithString: "")

    init(_ paths: [String]) {
        self.paths = paths
        super.init(frame: NSRect(x: 0, y: 0, width: 500, height: 212))
        for (index, title) in ["Select all", "Clear"].enumerated() {
            let button = MetalButton(title: title, target: self, action: #selector(changeAll))
            button.tag = index
            button.frame = NSRect(x: index * 100, y: 182, width: 98, height: 30)
            addSubview(button)
        }
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 42, width: 500, height: 138))
        scroll.autoresizingMask = .width
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none
        table.headerView = nil
        table.rowHeight = 23
        table.addTableColumn(NSTableColumn(identifier: .init("path")))
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.delegate = self
        table.dataSource = self
        scroll.documentView = table
        addSubview(scroll)
        summary.frame = NSRect(x: 0, y: 0, width: 500, height: 38)
        summary.autoresizingMask = .width
        summary.font = .systemFont(ofSize: 12)
        summary.textColor = muted.native
        addSubview(summary)
        updateSummary()
    }

    required init?(coder: NSCoder) { nil }

    func numberOfRows(in tableView: NSTableView) -> Int { paths.count }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let button = MetalButton(checkboxWithTitle: paths[row], target: self, action: #selector(toggle))
        button.tag = row
        button.toolTip = paths[row]
        button.cell?.lineBreakMode = .byTruncatingMiddle
        button.state = selected.contains(paths[row]) ? .on : .off
        return button
    }

    @objc private func changeAll(_ button: NSButton) {
        selected = button.tag == 0 ? Set(paths) : []
        table.reloadData()
        updateSummary()
    }

    @objc private func toggle(_ button: NSButton) {
        let path = paths[button.tag]
        if button.state == .on { selected.insert(path) } else { selected.remove(path) }
        updateSummary()
    }

    private func updateSummary() {
        summary.stringValue = selected.isEmpty
            ? "The first commit will be empty. Workers can use existing files once you commit them."
            : "\(selected.count) selected for Git history and available to workers. Check for secrets before continuing."
        MetalChrome.refresh(in: self)
    }
}

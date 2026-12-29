import AppKit
import ConductorCore

@MainActor
final class MetalInspectorChanges: NSObject {
    private let dialog: Dialog
    private let directory: URL
    private let includeNew: NSButton
    private let editor: NSTextView
    private var diff = ""
    private var read: ((Bool) async throws -> GitInspection)?
    private var task: Task<Void, Never>?

    init(branch: String, directory: URL, base: String, includeNew: Bool) {
        let dialog = Dialog(branch.isEmpty ? "Review changes" : "Changes · " + branch,
                            base + "\n" + directory.path, icon: "arrow.triangle.branch", width: 850)
        self.dialog = dialog
        self.directory = directory
        self.includeNew = dialog.check("Show new files", on: includeNew)
        editor = dialog.text("", height: 415)
        super.init()
        self.includeNew.toolTip = "Preview small untracked text files locally. This also affects Copy Diff."
        self.includeNew.target = self
        self.includeNew.action = #selector(refresh)
        editor.layoutManager?.allowsNonContiguousLayout = true
        editor.isAutomaticDataDetectionEnabled = false
    }

    func present(in window: NSWindow, read: @escaping (Bool) async throws -> GitInspection) {
        self.read = read
        dialog.shouldClose = { [weak self] index in
            guard let self, let index else { return true }
            switch index {
            case 0: self.copy(self.diff)
            case 1: self.refresh()
            case 2: NSWorkspace.shared.activateFileViewerSelecting([self.directory])
            case 3: self.copy(self.directory.path)
            default: break
            }
            return false
        }
        dialog.present(["Copy Diff", "Refresh", "Show Checkout", "Copy Checkout Path"], close: "Close",
                       parent: window) { [self] _ in
            task?.cancel()
            self.read = nil
        }
        guard dialog.buttons.count >= 4 else { return }
        dialog.buttons[1].keyEquivalent = "r"
        dialog.buttons[1].keyEquivalentModifierMask = .command
        refresh()
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func refresh() {
        guard let read else { return }
        task?.cancel()
        diff = ""
        dialog.buttons[0].isEnabled = false
        editor.string = "Reading changes…"
        let showNew = includeNew.state == .on
        task = Task { [weak self] in
            do {
                let result = try await read(showNew)
                guard let self, !Task.isCancelled else { return }
                diff = result.diff
                dialog.buttons[0].isEnabled = !diff.isEmpty
                let text = result.isClean && diff.isEmpty ? "This checkout is clean." : result.summary + "\n\n" + diff
                editor.textStorage?.setAttributedString(Self.highlight(text))
                editor.scrollToBeginningOfDocument(nil)
            } catch {
                guard !Task.isCancelled else { return }
                self?.editor.string = "Couldn’t read changes\n\n" + error.localizedDescription
            }
        }
    }

    static func highlight(_ text: String) -> NSAttributedString {
        let output = NSMutableAttributedString(string: text, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular), .foregroundColor: NSColor.labelColor
        ])
        let source = text as NSString
        var start = 0
        while start < source.length {
            let range = source.lineRange(for: NSRange(location: start, length: 0))
            let color: NSColor? = switch source.character(at: start) {
            case 43: .systemGreen
            case 45: .systemRed
            case 64: .systemTeal
            default: nil
            }
            if let color { output.addAttribute(.foregroundColor, value: color, range: range) }
            start = NSMaxRange(range)
        }
        return output
    }
}

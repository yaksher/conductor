import AppKit
import SwiftUI

/// Keep the macOS text system (IME, undo, Services, spell checking, selection)
/// in charge of the draft. A streaming event never reassigns the text storage.
struct ComposerEditor: NSViewRepresentable {
    var draft: Draft
    var placeholder: String
    var pasteAttachment: ((NSPasteboard) -> Bool)? = nil
    @Binding var height: CGFloat
    var accessibilityLabel = "Message"
    var maximumHeight: CGFloat = 200
    var resources: (project: ProjectWindow, agentID: String)? = nil
    var editLast: (() -> Void)? = nil
    let submit: (Bool) -> Void

    class Editor: NSTextView {
        var submit: ((Bool) -> Void)?
        var editLast: (() -> Void)?
        weak var picker: MentionPicker?
        var hint = "" { didSet { if oldValue != hint { needsDisplay = true } } }
        var onResize: (() -> Void)?
        var pasteAttachment: ((NSPasteboard) -> Bool)?

        private var attachmentTypes: [NSPasteboard.PasteboardType] {
            pasteAttachment == nil ? [] : [.fileURL] + AttachmentIntake.imageTypes
        }

        override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
            attachmentTypes + [.tabularText] + super.readablePasteboardTypes
        }

        override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
            attachmentTypes + super.acceptableDragTypes
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // TextKit registers its defaults before the composer opts in.
            if window != nil, pasteAttachment != nil { registerForDraggedTypes(acceptableDragTypes) }
        }

        private var plainTextOnly = false

        override func pasteAsPlainText(_ sender: Any?) {
            plainTextOnly = true
            defer { plainTextOnly = false }
            super.pasteAsPlainText(sender)
        }

        override func readSelection(from board: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
            if !plainTextOnly, let table = MarkdownTableClipboard.read(board) {
                insertTable(table)
                return true
            }
            // AppKit may select a legacy type such as NSStringPboardType even
            // when a screenshot offers modern representations on the board.
            if !plainTextOnly, pasteAttachment?(board) == true { return true }
            return super.readSelection(from: board, type: type)
        }

        func insertTable(_ table: String) {
            let range = selectedRange()
            let text = string as NSString
            let before = range.location > 0 && text.character(at: range.location - 1) != 10
            let after = NSMaxRange(range) < text.length && text.character(at: NSMaxRange(range)) != 10
            insertText((before ? "\n\n" : "") + table + (after ? "\n\n" : ""), replacementRange: range)
        }

        override func dragOperation(for sender: NSDraggingInfo, type: NSPasteboard.PasteboardType) -> NSDragOperation {
            if attachmentTypes.contains(type) {
                return sender.draggingSourceOperationMask.intersection(.copy)
            }
            return super.dragOperation(for: sender, type: type)
        }

        override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
            if sender.draggingSource as? NSTextView !== self,
               pasteAttachment?(sender.draggingPasteboard) == true { return true }
            // Text moves within this editor and ordinary text drops stay native.
            plainTextOnly = true
            defer { plainTextOnly = false }
            return super.performDragOperation(sender)
        }

        override func keyDown(with event: NSEvent) {
            if !hasMarkedText(), event.modifierFlags.intersection([.shift, .option, .control, .command]).isEmpty {
                if picker?.handle(event.keyCode) == true { return }
                if event.keyCode == 126, !event.isARepeat, string.isEmpty, let editLast { editLast(); return }
            }
            guard (event.keyCode == 36 || event.keyCode == 76), !hasMarkedText() else {
                super.keyDown(with: event)
                return
            }
            if event.modifierFlags.intersection([.shift, .option, .control]).isEmpty {
                submit?(!event.modifierFlags.contains(.command))
            } else { insertNewline(nil) }
        }

        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            guard textStorage?.length == 0 else { return }
            let attributes: [NSAttributedString.Key: Any] = [
                .font: font ?? NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor.secondaryLabelColor
            ]
            let x = textContainerInset.width + (textContainer?.lineFragmentPadding ?? 0)
            (hint as NSString).draw(in: CGRect(x: x, y: textContainerInset.height, width: max(0, bounds.width - x * 2),
                                              height: bounds.height), withAttributes: attributes)
        }

        override func setFrameSize(_ newSize: NSSize) {
            let widthChanged = abs(bounds.width - newSize.width) > 0.5
            super.setFrameSize(newSize)
            if widthChanged { onResize?() }
        }
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ComposerEditor
        weak var view: Editor?
        var focusRequest = -1
        var resizing = false
        var lastDraft = ""

        init(_ parent: ComposerEditor) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let view else { return }
            if !view.hasMarkedText() {
                lastDraft = view.string
                parent.draft.text = lastDraft
                ComposerMarkdown.refresh(view)
                if let scope = parent.resources {
                    parent.draft.mentions.update(view, project: scope.project, agentID: scope.agentID)
                }
            }
            resize()
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let view, let picker = view.picker, picker.query != nil else { return }
            if view.string == lastDraft && !picker.isCurrent(in: view) {
                picker.dismiss()
            }
        }

        func textDidEndEditing(_ notification: Notification) {
            view?.picker?.dismiss()
        }

        func resize() {
            guard !resizing else { return }
            resizing = true
            DispatchQueue.main.async { [weak self] in
                guard let self, let view = self.view else { return }
                self.resizing = false
                guard let manager = view.layoutManager, let container = view.textContainer, view.bounds.width > 0 else { return }
                // Measure only the visible area. Do not lay out a
                // multi-megabyte paste just to measure its first lines.
                manager.ensureLayout(forBoundingRect: NSRect(x: 0, y: 0, width: view.bounds.width, height: self.parent.maximumHeight + 12),
                                     in: container)
                let full = max(manager.usedRect(for: container).maxY, manager.extraLineFragmentRect.maxY)
                let desired = max(45, min(self.parent.maximumHeight, ceil(full) + view.textContainerInset.height * 2 + 2))
                if self.parent.height != desired { self.parent.height = desired }
                let overflow = (view.textStorage?.length ?? 0) > 0 && ceil(full) + view.textContainerInset.height * 2 > desired
                if let scroll = view.enclosingScrollView, scroll.hasVerticalScroller != overflow {
                    scroll.hasVerticalScroller = overflow
                }
            }
        }
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        coordinator.view?.picker?.dismiss()
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = false
        scroll.hasVerticalScroller = false
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        let editor = Editor(frame: .zero)
        editor.textContainerInset = NSSize(width: 2, height: 3)
        editor.textContainer?.lineFragmentPadding = 0
        editor.pasteAttachment = pasteAttachment
        editor.isRichText = false
        editor.isEditable = true
        editor.isSelectable = true
        editor.drawsBackground = false
        editor.allowsUndo = true
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.font = ComposerMarkdown.font
        editor.textColor = .labelColor
        editor.insertionPointColor = .labelColor
        editor.isHorizontallyResizable = false
        editor.isVerticallyResizable = true
        editor.layoutManager?.allowsNonContiguousLayout = true
        editor.autoresizingMask = [.width]
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.minSize = NSSize(width: 0, height: 42)
        editor.textContainer?.containerSize = NSSize(width: scroll.contentSize.width, height: CGFloat.greatestFiniteMagnitude)
        editor.textContainer?.widthTracksTextView = true
        editor.setAccessibilityLabel(accessibilityLabel)
        context.coordinator.view = editor
        editor.delegate = context.coordinator
        editor.onResize = { [weak delegate = context.coordinator] in delegate?.resize() }
        scroll.documentView = editor
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? Editor else { return }
        let coordinator = context.coordinator
        if coordinator.parent.draft !== draft {
            coordinator.parent.draft.mentionEditor = nil
            coordinator.parent.draft.mentions.dismiss()
            editor.undoManager?.removeAllActions(withTarget: editor)
        }
        if resources != nil { draft.mentionEditor = editor }
        editor.picker = resources == nil ? nil : draft.mentions
        coordinator.parent = self
        editor.hint = placeholder
        editor.setAccessibilityPlaceholderValue(placeholder)
        editor.pasteAttachment = pasteAttachment
        editor.editLast = editLast
        editor.submit = submit
        if coordinator.lastDraft != draft.text, !editor.hasMarkedText() {
            draft.mentions.dismiss()
            coordinator.lastDraft = draft.text
            editor.string = draft.text
            ComposerMarkdown.refresh(editor)
            editor.setSelectedRange(NSRange(location: (draft.text as NSString).length, length: 0))
            editor.undoManager?.removeAllActions(withTarget: editor)
            coordinator.resize()
        }
        if coordinator.focusRequest != draft.focusRequest {
            coordinator.focusRequest = draft.focusRequest
            DispatchQueue.main.async { [weak editor] in
                guard let editor, let window = editor.window, window.attachedSheet == nil else { return }
                window.makeFirstResponder(editor)
            }
        }
    }
}

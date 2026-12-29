import AppKit
import ConductorCore


struct MetalMention: Sendable, Equatable {
    let title: String
    let reference: String
    let icon: String

    var insertion: String {
        let quoted = reference.rangeOfCharacter(from: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"\\"))) != nil
        let escaped = reference.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return "@" + (quoted ? "\"\(escaped)\"" : reference) + " "
    }

    static func token(in text: NSString, selection: NSRange) -> NSRange? {
        guard selection.length == 0, selection.location <= text.length, selection.location > 0 else { return nil }
        let end = selection.location
        let boundary = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "([{"))
        let range = NSRange(location: max(0, end - 256), length: min(end, 256))
        let start = text.rangeOfCharacter(from: boundary, options: .backwards, range: range)
        let offset = start.location == NSNotFound ? 0 : NSMaxRange(start)
        guard offset >= range.location, offset < end, text.character(at: offset) == 64 else { return nil }
        return NSRange(location: offset, length: end - offset)
    }

    static func files(in root: URL) throws -> [Self] {
        let paths = try GitWorktrees.mentionPaths(in: root)
        var folders = Set<String>()
        var items = [Self]()
        for path in paths {
            try Task.checkCancellation()
            let name = (path as NSString).lastPathComponent
            items.append(Self(title: name, reference: path, icon: "doc"))
            var parent = (path as NSString).deletingLastPathComponent
            while !parent.isEmpty && folders.insert(parent).inserted {
                items.append(Self(title: (parent as NSString).lastPathComponent, reference: parent + "/", icon: "folder"))
                parent = (parent as NSString).deletingLastPathComponent
            }
        }
        return items
    }

    static func matches(_ items: [Self], query: String) -> [Self] {
        var groups = [[Self]](repeating: [], count: 4)
        for item in items {
            if Task.isCancelled { return [] }
            let rank: Int
            if query.isEmpty { rank = 0 }
            else if item.title.caseInsensitiveCompare(query) == .orderedSame { rank = 0 }
            else if item.title.range(of: query, options: [.anchored, .caseInsensitive]) != nil { rank = 1 }
            else if item.title.localizedCaseInsensitiveContains(query) { rank = 2 }
            else if item.reference.localizedCaseInsensitiveContains(query) { rank = 3 }
            else { continue }
            if groups[rank].count < 60 { groups[rank].append(item) }
            if groups[0].count == 60 { break }
        }
        return Array(groups.joined().prefix(60))
    }
}

@MainActor
final class MetalMentionPicker {
    private(set) var rows = [MetalMention]()
    private(set) var query: String?
    private(set) var loading = false
    private(set) var failed = false
    var selected = 0
    weak var editor: NSTextView?
    private var indexedRoot: URL?
    private var range: NSRange?
    private var index: Task<[MetalMention], Error>?
    private var search: Task<Void, Never>?

    func dismiss() {
        index?.cancel()
        search?.cancel()
        index = nil
        search = nil
        query = nil
        range = nil
        rows = []
        editor = nil
    }

    func update(_ view: NSTextView, surface: Surface, agentID: String) {
        guard !view.hasMarkedText(), !surface.snapshot.multiplayer.isRemote, surface.snapshot.multiplayer.mode != .joining,
              let agent = surface.snapshot.state.agents[agentID], !agent.retired,
              let token = MetalMention.token(in: view.string as NSString, selection: view.selectedRange()) else {
            if query != nil { dismiss() }
            return
        }
        let workspace = surface.snapshot.state.workspace(for: agent)
        guard agent.workspaceID == nil || workspace != nil else { dismiss(); return }
        guard let root = workspace?.git.path ?? surface.pages.root else { dismiss(); return }
        if root != indexedRoot { dismiss(); indexedRoot = root }
        if view === editor && isCurrent(in: view) { return }
        let term = String((view.string as NSString).substring(with: token).dropFirst())
        editor = view
        range = token
        query = term
        rows = []
        selected = 0
        loading = true
        failed = false
        search?.cancel()
        let files = index ?? Task.detached(priority: .userInitiated) { try MetalMention.files(in: root) }
        index = files
        let threads = surface.snapshot.state.agents.values.filter { !$0.retired }.map {
            MetalMention(title: $0.name, reference: $0.path, icon: "bubble.left")
        }.sorted { $0.reference < $1.reference }
        let tickets = surface.snapshot.tickets.map {
            MetalMention(title: $0.title, reference: "ticket:" + $0.id, icon: "ticket")
        }
        search = Task { [weak self, weak surface] in
            let paths = try? await files.value
            guard !Task.isCancelled else { return }
            let work = Task.detached(priority: .userInitiated) {
                if term.isEmpty {
                    return Array((paths ?? []).prefix(30)) + threads.prefix(10) + tickets.prefix(10)
                }
                return MetalMention.matches(threads + tickets + (paths ?? []), query: term)
            }
            let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, let self else { return }
            self.rows = result
            self.failed = paths == nil
            self.loading = false
            surface?.refresh()
        }
    }

    func isCurrent(in view: NSTextView) -> Bool {
        guard let range, let query, !view.hasMarkedText(),
              MetalMention.token(in: view.string as NSString, selection: view.selectedRange()) == range else { return false }
        return (view.string as NSString).substring(with: range) == "@" + query
    }

    func choose(_ i: Int) {
        guard rows.indices.contains(i), let view = editor, let range, isCurrent(in: view) else { dismiss(); return }
        var value = rows[i].insertion
        let text = view.string as NSString
        if NSMaxRange(range) < text.length,
           text.substring(from: NSMaxRange(range)).first?.isWhitespace == true { value.removeLast() }
        dismiss()
        view.window?.makeFirstResponder(view)
        view.insertText(value, replacementRange: range)
    }

    func handle(_ key: UInt16) -> Bool {
        guard query != nil else { return false }
        if key == 53 { dismiss(); return true }
        if loading && [36, 76, 48].contains(key) { return true }
        guard !rows.isEmpty else { return false }
        switch key {
        case 125, 126: selected = (selected + (key == 125 ? 1 : rows.count - 1)) % rows.count
        case 36, 76, 48: choose(selected)
        default: return false
        }
        return true
    }
}

extension Surface {
    func updateMainMentions() {
        guard editable, window?.firstResponder === input else { chatState.mentions.dismiss(); return }
        updateMentions(chatState.mentions, editor: input, agentID: selected)
    }

    func updateMentions(_ picker: MetalMentionPicker, editor: Input, agentID: String) {
        editor.mentionKey = { [weak self, weak picker, weak editor] key in
            guard let self, let picker, let editor, picker.isCurrent(in: editor),
                  !self.snapshot.multiplayer.isRemote, self.snapshot.multiplayer.mode != .joining,
                  picker.handle(key) else { return false }
            self.refresh()
            return true
        }
        picker.update(editor, surface: self, agentID: agentID)
        refresh()
    }

    func drawMentions(_ picker: MetalMentionPicker, above box: Rect, minY: CGFloat) {
        guard picker.query != nil else { return }
        guard !snapshot.multiplayer.isRemote, snapshot.multiplayer.mode != .joining,
              let editor = picker.editor, picker.isCurrent(in: editor) else { picker.dismiss(); return }
        let count = min(5, picker.rows.count, max(0, Int((box.minY-minY-63)/28)))
        let footer: CGFloat = picker.failed || picker.rows.isEmpty ? 24 : 0
        let h = 36 + CGFloat(count)*28 + footer
        let panel = Rect(x:box.minX, y:box.minY-h-4, width:box.width, height:h)
        hits.append((panel,.ignore))
        canvas.box(panel,line,12)
        canvas.box(panel.insetBy(dx:1,dy:1),backplate,11)
        let x = panel.minX+10
        canvas.label("Resources",x,panel.minY+8,83,12,ink,bold:true)
        let start = max(0,min(picker.rows.count-count,picker.selected-count/2))
        let paged = count > 0 && count < picker.rows.count
        let help = panel.width < 350 ? "↩ Insert  Esc Close" : "↑ ↓ Select    ↩ Insert    Esc Close"
        canvas.label(help,x+85,panel.minY+8,panel.width-(paged ? 162 : 104),11,muted)
        if paged {
            let previous: Action? = start > 0 ? .chat(.moveMention(picker,max(0,picker.selected-count))) : nil
            let next: Action? = start+count < picker.rows.count ?
                .chat(.moveMention(picker,min(picker.rows.count-1,picker.selected+count))) : nil
            button(Rect(x:panel.maxX-61,y:panel.minY+3,width:27,height:24),previous,"","chevron.up",tint:muted)
            button(Rect(x:panel.maxX-32,y:panel.minY+3,width:27,height:24),next,"","chevron.down",tint:muted)
        }
        for i in start..<(start+count) {
            let item = picker.rows[i]
            let r = Rect(x:x-4,y:panel.minY+30+CGFloat(i-start)*28,width:panel.width-12,height:28)
            hits.append((r,.chat(.choose(picker,i))))
            if i == picker.selected || r.contains(hover) { canvas.box(r,line,6) }
            badge(item.icon,x+3,r.minY+7,13,accent)
            let titleWidth = min(r.width*0.51,canvas.label(item.title,0,0,r.width,13,measure:true).width+2)
            canvas.label(item.title,x+23,r.minY+5,titleWidth,13,ink)
            if item.reference != item.title {
                canvas.label(item.reference,x+31+titleWidth,r.minY+6,r.width-titleWidth-38,12,muted)
            }
        }
        if footer > 0 {
            let text = picker.loading ? "Loading…" : picker.failed ? "Couldn’t list project files" : "No matching resources"
            canvas.label(text,x,panel.maxY-24,panel.width-20,12,muted)
        }
    }
}

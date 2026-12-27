import AppKit
import ConductorCore
import SwiftUI

struct ResourceMention: Sendable, Equatable {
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

@MainActor @Observable
final class MentionPicker {
    private(set) var rows = [ResourceMention]()
    private(set) var query: String?
    private(set) var loading = false
    private(set) var failed = false
    var selected = 0
    @ObservationIgnored weak var editor: NSTextView?
    @ObservationIgnored private var range: NSRange?
    @ObservationIgnored private var index: Task<[ResourceMention], Error>?
    @ObservationIgnored private var search: Task<Void, Never>?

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

    func update(_ view: NSTextView, project: ProjectWindow, agentID: String) {
        guard !view.hasMarkedText(), !project.remoteMode,
              let agent = project.state.agents[agentID], !agent.retired,
              let token = ResourceMention.token(in: view.string as NSString, selection: view.selectedRange()) else {
            if query != nil { dismiss() }
            return
        }
        let workspace = project.state.workspace(for: agent)
        guard agent.workspaceID == nil || workspace != nil else { dismiss(); return }
        let root = workspace?.git.path ?? project.location.root
        let term = String((view.string as NSString).substring(with: token).dropFirst())
        editor = view
        range = token
        query = term
        rows = []
        selected = 0
        loading = true
        failed = false
        search?.cancel()
        let files = index ?? Task.detached(priority: .userInitiated) { try ResourceMention.files(in: root) }
        index = files
        let threads = project.state.agents.values.filter { !$0.retired }.map {
            ResourceMention(title: $0.name, reference: $0.path, icon: "bubble.left")
        }.sorted { $0.reference < $1.reference }
        let tickets = project.tickets.map {
            ResourceMention(title: $0.title, reference: "ticket:" + $0.id, icon: "ticket")
        }
        search = Task { [weak self] in
            let paths = try? await files.value
            guard !Task.isCancelled else { return }
            let work = Task.detached(priority: .userInitiated) {
                if term.isEmpty {
                    return Array((paths ?? []).prefix(30)) + threads.prefix(10) + tickets.prefix(10)
                }
                return ResourceMention.matches(threads + tickets + (paths ?? []), query: term)
            }
            let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, let self else { return }
            self.rows = result
            self.failed = paths == nil
            self.loading = false
        }
    }

    func isCurrent(in view: NSTextView) -> Bool {
        guard let range, let query, !view.hasMarkedText(),
              ResourceMention.token(in: view.string as NSString, selection: view.selectedRange()) == range else { return false }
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

struct MentionList: View {
    let picker: MentionPicker
    var body: some View {
        if picker.query != nil {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Resources").fontWeight(.semibold)
                    Spacer()
                    Text("↑ ↓  Select    ↩  Insert    Esc  Close")
                }.font(.caption).foregroundStyle(Color.mutedInk).padding(.horizontal, 6)
                if picker.loading { ProgressView().controlSize(.small) }
                else if picker.rows.isEmpty { Text("No matching resources").font(.callout) }
                if picker.failed { Text("Couldn’t list project files").font(.caption) }
                ScrollViewReader { scroll in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(picker.rows.enumerated()), id: \.offset) { i, row in
                                Button { picker.choose(i) } label: {
                                    HStack {
                                        Symbol(row.icon, size: 13).frame(width: 18)
                                        Text(verbatim: row.title).layoutPriority(1)
                                        if row.title != row.reference {
                                            Text(verbatim: row.reference).foregroundStyle(Color.mutedInk).truncationMode(.middle)
                                        }
                                        Spacer(minLength: 0)
                                    }.lineLimit(1).font(.callout).padding(.horizontal, 6).frame(height: 28)
                                        .background(i == picker.selected ? Color.tintPanel : .clear, in: RoundedRectangle(cornerRadius: 6))
                                        .contentShape(Rectangle())
                                }.buttonStyle(.plain).id(i)
                            }
                        }
                    }.onChange(of: picker.selected) { _, value in scroll.scrollTo(value) }
                }.frame(height: CGFloat(min(5, picker.rows.count) * 28))
                Divider()
            }
        }
    }
}

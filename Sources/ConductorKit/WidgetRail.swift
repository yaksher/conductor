import AppKit
import ConductorCore
import SwiftUI

enum RailMode: Int, CaseIterable {
    case closed, icons, labels

    var width: CGFloat { [18, 50, 170][rawValue] }

    static func fitted(_ available: CGFloat, requested: RailMode?) -> RailMode {
        let automatic: RailMode = available >= 760 ? .labels : available >= 510 ? .icons : .closed
        let desired = requested ?? automatic
        if available < 385 { return .closed }
        return desired == .labels && available < 525 ? .icons : desired
    }

    static func snap(_ width: CGFloat) -> RailMode {
        width < 34 ? .closed : width < 110 ? .icons : .labels
    }
}

struct WidgetRail: View {
    let project: ProjectWindow
    let widgets: [ProjectWidget]
    let available: CGFloat
    @State private var requested: RailMode?
    @State private var dragStart: CGFloat?
    @State private var removing: ProjectWidget?

    private var mode: RailMode { .fitted(available, requested: requested) }
    private var preference: String { "widgetRail." + project.location.id }

    private func choose(_ value: RailMode?) {
        requested = value
        UserDefaults.standard.set(value?.rawValue, forKey: preference)
    }

    var body: some View {
        HStack(spacing: 0) {
            Rectangle().fill(Color.stroke).frame(width: 1).padding(.horizontal, 3)
                .contentShape(Rectangle())
                .onHover { inside in if inside { NSCursor.resizeLeftRight.set() } else { NSCursor.arrow.set() } }
                .gesture(DragGesture(minimumDistance: 2).onChanged { drag in
                    if dragStart == nil { dragStart = mode.width }
                    requested = .snap((dragStart ?? mode.width) - drag.translation.width)
                }.onEnded { _ in dragStart = nil; choose(requested) })
                .help("Drag to resize widgets")
            if mode == .closed {
                Button { choose(available >= 525 ? .labels : .icons) } label: {
                    Image(systemName: "chevron.left").font(.caption2.bold()).frame(maxHeight: .infinity)
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).help("Show widgets").accessibilityLabel("Show widgets")
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        if mode == .labels {
                            Text("Widgets").font(.callout.weight(.semibold)).padding(.leading, 6)
                            Spacer()
                        }
                        Menu {
                            Button("Automatic width") { choose(nil) }
                            Button("Icons and names") { choose(.labels) }
                            Button("Icons only") { choose(.icons) }
                            Button("Collapse") { choose(.closed) }
                        } label: { Symbol("slider.horizontal.3", size: 13).frame(width: 28, height: 26) }
                            .discreetMenu().accessibilityLabel("Widget layout").help("Widget layout")
                    }
                    ScrollView {
                        VStack(spacing: 5) {
                            ForEach(widgets) { widget in
                                WidgetButton(project: project, widget: widget, labels: mode == .labels) { removing = widget }
                            }
                        }
                    }
                    IconButton(mode == .labels ? "chevron.right" : "chevron.left",
                               mode == .labels ? "Show only icons" : "Show names", size: 11) {
                        choose(mode == .labels ? .icons : .labels)
                    }
                }.padding(.vertical, 10).padding(.trailing, 5)
            }
        }
        .frame(width: mode.width).background(Color.panel)
        .onAppear { requested = (UserDefaults.standard.object(forKey: preference) as? Int).flatMap(RailMode.init) }
        .confirmationDialog("Remove widget?", isPresented: Binding(get: { removing != nil },
            set: { if !$0 { removing = nil } }), presenting: removing) { widget in
            Button("Remove " + widget.name, role: .destructive) {
                project.run { try await project.client.removeWidget(widget) }
            }
        }
    }
}

private struct WidgetButton: View {
    let project: ProjectWindow
    let widget: ProjectWidget
    let labels: Bool
    let remove: () -> Void
    @State private var targeted = false
    private var icon: String {
        NSImage(systemSymbolName: widget.icon, accessibilityDescription: nil) == nil ? "terminal" : widget.icon
    }

    var body: some View {
        Button { project.sheet = .widget(widget, nil, review: false) } label: {
            HStack(spacing: 6) {
                Symbol(icon, size: 15).frame(width: 30, height: 32).foregroundStyle(Color.brand)
                if labels {
                    Text(verbatim: widget.name).font(.callout).lineLimit(2).multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                }
            }.frame(maxWidth: .infinity).contentShape(Rectangle())
        }
        .buttonStyle(HoverStyle()).help(widget.name + " · Click to run or drop a file")
        .accessibilityLabel(widget.name)
        .background(targeted ? Color.brandSurface : Color.clear, in: RoundedRectangle(cornerRadius: 7))
        .dropDestination(for: URL.self) { urls, _ in
            guard urls.count == 1, let url = urls.first, url.isFileURL, project.sheet == nil else { return false }
            project.sheet = .widget(widget, url, review: true)
            return true
        } isTargeted: { targeted = $0 }
        .contextMenu {
            Button("Review Script…") { project.sheet = .widget(widget, nil, review: true) }
            Button("Choose File…") {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                if panel.runModal() == .OK, let url = panel.url { project.sheet = .widget(widget, url, review: true) }
            }
            Divider()
            Button("Remove Widget…", role: .destructive, action: remove)
        }
    }
}

struct WidgetRunSheet: View {
    let project: ProjectWindow
    let widget: ProjectWidget
    let file: URL?
    let review: Bool
    @State private var runner: LocalCommandReview
    @State private var trusted = false
    @Environment(\.dismiss) private var dismiss

    init(project: ProjectWindow, widget: ProjectWidget, file: URL?, review: Bool) {
        self.project = project
        self.widget = widget
        self.file = file
        self.review = review
        _runner = State(initialValue: LocalCommandReview(LocalCommand(source: widget.script,
            directory: project.location.root, agentID: nil)))
    }

    private var trustKey: String { "widgetApproval." + widget.id + "." + project.location.id }
    private var available: Bool {
        !project.remoteMode && !project.reconnecting && !project.state.paused && !project.state.conductor.paused &&
        project.state.widgets?.contains(widget) == true && project.location.root.resolvingSymlinksInPath() == project.location.root
    }
    private func launch() {
        guard available else { return }
        if trusted { UserDefaults.standard.set(widget.revision.uuidString, forKey: trustKey) }
        else { UserDefaults.standard.removeObject(forKey: trustKey) }
        runner.confirm(currentDirectory: project.location.root) { [client = project.client, widget, file] command, progress in
            try await client.executeWidget(widget, file: file, command: command, progress: progress)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(verbatim: widget.name).font(.title2.bold())
            Text(verbatim: project.location.root.path).font(.callout.monospaced()).textSelection(.enabled)
            if let file { Text(verbatim: "Input file · " + file.path).textSelection(.enabled) }
            if runner.phase == .reviewing {
                Text("This zsh script runs with your Mac permissions and can use all Conductor project tools. Review commands and any files they run.")
                panel(widget.script)
                if file == nil { Toggle("Run this version on click without asking again", isOn: $trusted) }
                if !available { Text("Resume the project or reopen the current widget.").foregroundStyle(Color.trouble) }
            } else {
                Text(runner.output.truncated ? "Output · first 64 KiB" : "Output").font(.headline)
                panel(String(decoding: runner.output.bytes, as: UTF8.self))
            }
            HStack {
                switch runner.phase {
                case .reviewing:
                    Spacer()
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Run Widget", action: launch).buttonStyle(.borderedProminent).disabled(!available)
                case .running, .stopping:
                    ProgressView().controlSize(.small)
                    Text(runner.phase == .running ? "Running" : "Stopping…")
                    Spacer()
                    Button("Stop") { runner.cancel() }.disabled(runner.phase == .stopping)
                case .finished(let result):
                    Text(verbatim: result).textSelection(.enabled)
                    Spacer()
                    Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }
        }
        .padding(24).frame(width: 580)
        .interactiveDismissDisabled(runner.phase == .running || runner.phase == .stopping)
        .onAppear {
            trusted = UserDefaults.standard.string(forKey: trustKey) == widget.revision.uuidString
            if trusted && !review && file == nil { launch() }
        }
        .onDisappear { runner.cancel() }
    }

    private func panel(_ text: String) -> some View {
        ScrollView {
            Text(verbatim: text).textSelection(.enabled).font(.system(size: 12, design: .monospaced))
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading).padding(10)
        }.frame(height: 225).background(Color.panel, in: RoundedRectangle(cornerRadius: 8))
    }
}

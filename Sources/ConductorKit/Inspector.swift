import AppKit
import ConductorCore
import SwiftUI

struct Inspector: View {
    let project: ProjectWindow
    private var agent: Agent { project.agent }
    private var tree: Workspace? { project.workspace }
    private var permissions: PermissionSettings { project.state.settings.permissions }
    var body: some View {
        OverflowScrollView {
            VStack(alignment: .leading, spacing: 14) {
                InspectorArtifacts(project: project)
                Line()
                tickets
                if !project.children.isEmpty || agent.role.canSpawnSubagents {
                    Line()
                    HStack(spacing: 4) {
                        GroupHeading(agent.role == .worker ? "Subagents" : "Delegated threads").fixedSize()
                        Spacer(minLength: 0)
                        if agent.role.isCoordinator {
                            RunningWorkerCount(count: project.state.runningWorkerCount)
                        }
                        if agent.role.canSpawnSubagents && !agent.retired && project.canUseAgentControls {
                            IconButton("plus", "Spawn a subagent", size: 12) {
                                project.sheet = .dispatch(.subagent, parent: agent.id, workspace: agent.workspaceID, ticket: nil)
                            }
                        }
                    }
                    ForEach(project.children) { child in
                        Button { project.show(child.id) } label: {
                            HStack(spacing: 6) {
                                Symbol(child.role.symbol, size: 12)
                                Text(child.name).lineLimit(1)
                                Spacer()
                                StateMark(agent: child, approval: project.snapshot.approvals.contains { $0.agentID == child.id })
                            }
                        }.buttonStyle(.plain)
                    }
                }
                Line()
                Text("Thread details").fontWeight(.semibold)
                VStack(alignment: .leading, spacing: 4) {
                    Text(agent.name).font(.system(size: 17, weight: .semibold)).lineLimit(2)
                    Text(agent.path).font(.system(size: 11, design: .monospaced)).lineLimit(3)
                        .foregroundStyle(Color.mutedInk).textSelection(.enabled)
                }
                fact("Status", agent.status)
                fact("Role", agent.role.title)
                Button("Edit " + agent.role.rawValue + " prompts…") { project.sheet = .settings(.prompts) }.buttonStyle(.borderless)
                fact("Model", project.model?.name ?? "Codex default")
                fact("Effort", project.modelEffort?.readableEffort ?? "Default")
                if let count = agent.run?.tokenCount ?? agent.lastTokenCount {
                    fact("Total tokens", count.formatted())
                }
                Line()
                GroupHeading("Permissions")
                fact("Sandbox", permissions.sandbox(for: agent).title)
                fact("Approval", permissions.mode.title)
                Button("Edit permissions…") { project.sheet = .settings(.permissions) }.buttonStyle(.borderless)
                Line()
                GroupHeading("Checkout")
                Text(tree?.git.branch ?? project.branch).font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                if let tree { fact("Files cloned", tree.git.clonedFiles.formatted()) }
                entry("doc.text.magnifyingglass", "Review changes") { project.sheet = .diff(workspace: agent.workspaceID) }
                entry("folder", "Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([project.directory]) }
                entry("doc.richtext", "Preview HTML…") { project.chooseDemo() }
            }.padding(.horizontal, 18).padding(.top, 10).padding(.bottom, 24)
        }.background(Color.canvas)
    }

    private var tickets: some View {
        let index = TicketAgents(project.snapshot)
        let tickets = agent.role == .conductor ? project.tickets.filter { !$0.status.terminal } : project.myTickets
        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                GroupHeading(agent.role == .conductor ? "Open tickets" : "Assigned tickets")
                Spacer()
                Button("All tickets") { project.select(.tickets) }.buttonStyle(.borderless).font(.callout)
                if !project.remoteMode {
                    IconButton("plus", "Create a ticket", size: 12) { project.sheet = .ticket(.init(title: "")) }
                }
            }
            if tickets.isEmpty {
                Text("No tickets").font(.callout).foregroundStyle(Color.faintInk)
            }
            ForEach(tickets.prefix(10)) { ticket in
                let links = index[ticket]
                VStack(alignment: .leading, spacing: 3) {
                    Button { project.sheet = .ticket(ticket) } label: {
                        HStack(alignment: .top, spacing: 7) {
                            Symbol(ticket.status.icon, size: 12).foregroundStyle(ticket.status.color)
                            Text(ticket.title).lineLimit(2).multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain).help("\(ticket.status.title) · \(ticket.title)")
                    if ticket.assignee != nil || !links.isEmpty {
                        TicketAgentList(project: project, ticket: ticket, links: links).padding(.leading, 16)
                    }
                }
            }
        }
    }

    private func entry(_ icon: String, _ title: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Symbol(icon, size: 13).foregroundStyle(Color.mutedInk)
                Text(title)
                Spacer()
            }.contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
    private func fact(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(label).foregroundStyle(Color.mutedInk)
            Spacer()
            Text(value).multilineTextAlignment(.trailing).lineLimit(2)
        }.font(.system(size: 12))
    }
}

struct ChangesSheet: View {
    var project: ProjectWindow
    let workspace: String?
    @State private var inspection: GitInspection?
    @State private var problem: String?
    @State private var refresh = UUID()
    @State private var includeNewFiles = true
    @Environment(\.dismiss) private var dismiss
    private var tree: Workspace? { project.state.workspaces.first { $0.id == workspace } }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Symbol("arrow.triangle.branch", size: 15)
                Text(tree?.git.branch ?? project.branch).fontWeight(.semibold).lineLimit(1)
                Spacer()
                Toggle("Show new files", isOn: $includeNewFiles)
                    .toggleStyle(.checkbox).controlSize(.small)
                    .help("Preview small untracked text files locally. Your selection also affects Copy Diff.")
                    .onChange(of: includeNewFiles) { refresh = UUID() }
                IconButton("doc.on.doc", "Copy checkout path") {
                    project.copy((tree?.git.path ?? project.location.root).path)
                }
                IconButton("folder", "Show checkout") {
                    NSWorkspace.shared.activateFileViewerSelecting([tree?.git.path ?? project.location.root])
                }
                IconButton("arrow.clockwise", "Refresh changes") { refresh = UUID() }.keyboardShortcut("r")
                IconButton("xmark", "Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(.horizontal, 17).frame(height: 46)
            Line()
            if let problem {
                ContentUnavailableView("Couldn’t read changes", systemImage: "exclamationmark.triangle",
                                       description: Text(problem))
            } else if let inspection {
                if inspection.diff.isEmpty && inspection.isClean {
                    ContentUnavailableView("No changes", systemImage: "checkmark.circle",
                                           description: Text("This checkout is clean."))
                } else {
                    CodeOutput(text: inspection.summary + "\n\n" + inspection.diff)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Line()
            HStack {
                Text(tree.map { "Changes since " + $0.git.base.prefix(10) } ?? "Uncommitted changes against HEAD")
                    .foregroundStyle(Color.mutedInk).font(.callout)
                Spacer()
                if let inspection {
                    Button("Copy Diff") { project.copy(inspection.diff) }.disabled(inspection.diff.isEmpty)
                }
            }.padding(14)
        }.frame(minWidth: 660, idealWidth: 920, minHeight: 410, idealHeight: 650)
            .background(Color.canvas)
            .task(id: refresh) {
                problem = nil
                inspection = nil
                do {
                    let value = try await project.client.inspect(workspaceID: workspace, includeUntrackedContents: includeNewFiles)
                    if !Task.isCancelled { inspection = value }
                } catch { if !Task.isCancelled { problem = error.localizedDescription } }
            }
    }
}

/// AppKit lays out visible output as you scroll. Diff highlighting is applied
/// once per document, avoiding a SwiftUI view hierarchy per line.
struct CodeOutput: NSViewRepresentable {
    let text: String
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        if let editor = scroll.documentView as? NSTextView {
            editor.isEditable = false
            editor.isSelectable = true
            editor.drawsBackground = false
            editor.textContainerInset = NSSize(width: 13, height: 9)
            editor.layoutManager?.allowsNonContiguousLayout = true
            editor.isAutomaticDataDetectionEnabled = false
        }
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? NSTextView, editor.string != text else { return }
        let output = NSMutableAttributedString(string: text, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular), .foregroundColor: NSColor.labelColor
        ])
        let source = text as NSString
        var offset = 0
        while offset < source.length {
            let range = source.lineRange(for: NSRange(location: offset, length: 0))
            let color: NSColor? = switch source.character(at: offset) {
            case 43: NSColor(Color.success)
            case 45: NSColor(Color.trouble)
            case 64: NSColor(Color.brand)
            default: nil
            }
            if let color { output.addAttribute(.foregroundColor, value: color, range: range) }
            offset = NSMaxRange(range)
        }
        editor.textStorage?.setAttributedString(output)
        editor.scrollToBeginningOfDocument(nil)
    }
}

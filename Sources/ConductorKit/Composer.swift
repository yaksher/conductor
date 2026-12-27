import AppKit
import ConductorCore
import SwiftUI

struct Composer: View {
    var project: ProjectWindow
    @State private var height: CGFloat = 45
    @State private var targeted = false
    @State private var showPermissions = false
    private var draft: Draft { project.draft }
    private var agent: Agent { project.agent }
    private var running: Bool { agent.run != nil }
    private var canSend: Bool { project.connected && draft.canSend && !agent.retired }
    private var placeholder: String {
        if project.state.paused || agent.paused { return "Queue a message for when work resumes…" }
        if agent.automaticPause != nil { return "\(agent.name) is auto-paused. Send a message to resume…" }
        if running { return "Steer \(agent.name), or press ⌘Return to queue…" }
        if agent.role == .conductor { return "Ask Conductor to plan or build something…" }
        return "Message \(agent.name)…"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if !project.connected { ConnectionBanner(project: project) }
            if let reply = draft.reply {
                HStack(alignment: .top) {
                    ReplyPreview(project: project, reply: reply, composing: true)
                    Spacer(minLength: 4)
                    IconButton("xmark", "Cancel reply", size: 12) { draft.setReply(nil) }
                }
                .padding(8).background(Color.tintPanel, in: RoundedRectangle(cornerRadius: 9))
            }
            if !draft.files.isEmpty { attachments }
            ComposerEditor(draft: draft, placeholder: placeholder, height: $height) { steer in
                if canSend { project.submit(steer: steer) }
            }.frame(height: height).padding(.horizontal, 3)
            HStack(spacing: 5) {
                Menu {
                    Button { draft.attach() } label: { Label("Attach File or Folder…", systemImage: "paperclip") }
                    Button { project.chooseDemo() } label: { Label("Preview HTML…", systemImage: "rectangle.on.rectangle") }
                    Divider()
                    if agent.role.canSpawnSubagents {
                        Button("Spawn Subagent…") {
                            project.sheet = .dispatch(.subagent, parent: agent.id, workspace: agent.workspaceID, ticket: nil)
                        }
                    }
                    if agent.role.isCoordinator {
                        Button("Add Worker…") { project.addWorker() }
                        Button("New Ticket…") { project.sheet = .ticket(.init(title: "")) }
                    }
                    Button("Project Context…") { project.sheet = .settings(.context) }
                    Button("Role Prompts…") { project.sheet = .settings(.prompts) }
                } label: { Symbol("plus", size: 16).frame(width: 24, height: 24) }
                .discreetMenu().help("Attach files and more").accessibilityLabel("Attach and tools")
                ModelMenu(project: project)
                EffortMenu(project: project)
                Spacer(minLength: 4)
                Button { showPermissions.toggle() } label: {
                    let settings = project.state.settings.permissions
                    let sandbox = settings.sandbox(for: agent)
                    HStack(spacing: 4) {
                        Symbol(sandbox == .full ? "exclamationmark.shield" : "shield", size: 13)
                        ViewThatFits(in: .horizontal) {
                            Text(sandbox == .workspace ? "Workspace" : sandbox.title).lineLimit(1).fixedSize()
                            EmptyView()
                        }
                        Symbol("chevron.down", size: 9)
                    }.foregroundStyle(sandbox == .full ? Color.trouble : Color.mutedInk)
                        .padding(.horizontal, 5).frame(height: 26)
                }
                .buttonStyle(HoverStyle()).help("Sandbox and approvals")
                .popover(isPresented: $showPermissions, arrowEdge: .bottom) {
                    PermissionPopover(project: project, showing: $showPermissions)
                }
                if running {
                    if draft.canSend {
                        IconButton("text.append", "Queue for the next turn (⌘Return)") { project.submit(steer: false) }
                            .disabled(!canSend)
                    }
                    Button { project.control(agent.id, .stop) } label: {
                        Symbol("stop.fill", size: 11).frame(width: 29, height: 29)
                            .background(Color.panel, in: Circle())
                    }.buttonStyle(.plain).help("Stop this turn").accessibilityLabel("Stop turn")
                }
                if !running || draft.canSend {
                    Button { project.submit() } label: {
                        Symbol("arrow.up", size: 16, weight: .semibold)
                            .foregroundStyle(canSend ? Color.canvas : Color.white)
                            .frame(width: 30, height: 30)
                            .background(canSend ? Color.ink : Color.gray.opacity(0.4), in: Circle())
                    }
                    .buttonStyle(.plain).disabled(!canSend).help(running ? "Steer now (Return)" : "Send (Return)")
                    .accessibilityLabel(running ? "Steer now" : "Send")
                }
            }
            .font(.system(size: 12, weight: .medium)).foregroundStyle(Color.mutedInk)
        }
        .padding(.horizontal, 14).padding(.top, 13).padding(.bottom, 11)
        .background(Color.raised, in: RoundedRectangle(cornerRadius: 21, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 21, style: .continuous)
            .strokeBorder(targeted ? Color.brand : Color.strongStroke, lineWidth: targeted ? 2 : 1))
        .shadow(color: Color.black.opacity(0.045), radius: 8, y: 3)
        .dropDestination(for: URL.self) { items, _ in
            for file in items where file.isFileURL && !draft.files.contains(file) { draft.files.append(file) }
            draft.focus()
            return items.contains(where: \.isFileURL)
        } isTargeted: { targeted = $0 }
    }

    private var attachments: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack {
                ForEach(draft.files, id: \.self) { file in
                    HStack(spacing: 4) {
                        Symbol("paperclip", size: 12)
                        Text(file.lastPathComponent).lineLimit(1).truncationMode(.middle).frame(maxWidth: 185)
                        IconButton("xmark", "Remove \(file.lastPathComponent)", size: 10) {
                            draft.files.removeAll { $0 == file }
                        }
                    }
                    .font(.callout).padding(.leading, 8).padding(.trailing, 2).padding(.vertical, 2)
                    .background(Color.panel, in: RoundedRectangle(cornerRadius: 8)).help(file.path)
                }
            }
        }.frame(height: 32)
    }
}

struct ModelMenu: View {
    var project: ProjectWindow
    var body: some View {
        Menu {
            ForEach(project.snapshot.models) { model in
                Button {
                    let current = project.agent.model.effort
                    let effort = current.flatMap { model.efforts.contains($0) ? $0 : nil } ?? model.defaultEffort
                    project.modelChanged(.init(model: model.id, effort: effort))
                } label: {
                    if project.model?.id == model.id { Label(model.name, systemImage: "checkmark") }
                    else { Text(model.name) }
                }
            }
            Divider()
            Button("Account settings…") { project.sheet = .settings(.account) }
        } label: {
            HStack(spacing: 3) {
                Text(project.model?.name ?? project.agent.model.model ?? "Codex").lineLimit(1)
                    .frame(maxWidth: 142)
                Symbol("chevron.down", size: 9)
            }.padding(.horizontal, 3)
        }
        .discreetMenu().help("Model for the next turn").accessibilityLabel("Choose model")
    }
}

struct EffortMenu: View {
    var project: ProjectWindow
    var body: some View {
        if let model = project.model, !model.efforts.isEmpty {
            let selected = project.agent.model.effort ?? model.defaultEffort
            Menu {
                ForEach(model.efforts, id: \.self) { effort in
                    Button {
                        project.modelChanged(.init(model: model.id, effort: effort))
                    } label: {
                        if selected == effort { Label(effort.readableEffort, systemImage: "checkmark") }
                        else { Text(effort.readableEffort) }
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Text(selected?.readableEffort ?? "Effort").lineLimit(1)
                    Symbol("chevron.down", size: 9)
                }.padding(.horizontal, 3)
            }
            .discreetMenu().help("Reasoning effort").accessibilityLabel("Choose reasoning effort")
        }
    }
}

struct ConnectionBanner: View {
    var project: ProjectWindow
    var body: some View {
        HStack(spacing: 10) {
            switch project.snapshot.connection {
            case .signedOut:
                Symbol("person.crop.circle")
                Text("Use your ChatGPT account for Codex.")
                Spacer()
                Button("Sign in with ChatGPT") { project.signIn() }.buttonStyle(FilledStyle())
            case .signingIn:
                ProgressView().controlSize(.small)
                Text("Complete sign-in in your browser.")
                Spacer()
                Button("Cancel") { project.run { try await project.engine.cancelLogin() } }
            case .failed(let reason):
                Symbol("exclamationmark.circle").foregroundStyle(Color.trouble)
                Text(reason).lineLimit(3).help(reason)
                Spacer()
                Button("Retry") { Task { await project.engine.connect() } }
            case .offline, .connecting:
                ProgressView().controlSize(.small)
                Text("Connecting to local Codex…")
                Spacer()
            case .ready: EmptyView()
            }
        }
        .font(.callout).padding(10).background(Color.panel, in: RoundedRectangle(cornerRadius: 10))
    }
}

private struct PermissionPopover: View {
    var project: ProjectWindow
    @Binding var showing: Bool
    var body: some View {
        let settings = project.state.settings.permissions
        VStack(alignment: .leading, spacing: 9) {
            Text("Sandbox and approvals").font(.headline)
            if project.agent.isConductorHelper {
                Text("Conductor’s subagents use a read-only shell and report directly in the main chat.")
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(Color.mutedInk)
            } else if project.agent.role.isCoordinator {
                Text("Coordinators use a read-only Codex shell. They can manage tickets and delegate work.")
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(Color.mutedInk)
            } else {
                ForEach([Sandbox.readOnly, .workspace], id: \.self) { sandbox in
                    Button {
                        var updated = settings
                        updated.sandbox = sandbox
                        project.permissions(updated)
                        showing = false
                    } label: {
                        HStack {
                            Text(sandbox.title)
                            Spacer()
                            if settings.sandbox == sandbox { Symbol("checkmark", size: 12) }
                        }.padding(7)
                    }.buttonStyle(HoverStyle(selected: settings.sandbox == sandbox))
                }
                Text("Applies to all workers on their next turn.").font(.callout).foregroundStyle(Color.mutedInk)
            }
            Line()
            HStack {
                Text("Approval policy")
                Spacer()
                Text(settings.mode.title).foregroundStyle(Color.mutedInk)
            }
            Button("Configure permissions…") {
                showing = false
                project.sheet = .settings(.permissions)
            }.buttonStyle(.borderless)
        }.padding(16).frame(width: 286)
    }
}

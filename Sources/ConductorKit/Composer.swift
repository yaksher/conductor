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
            if !project.connected && !project.reconnecting { ConnectionBanner(project: project) }
            if let reply = draft.reply, reply.canDisplay(in: agent.id) {
                HStack(alignment: .top) {
                    ReplyPreview(project: project, reply: reply, composing: true)
                    Spacer(minLength: 4)
                    IconButton("xmark", "Cancel reply", size: 12) { draft.setReply(nil) }
                }
                .padding(8).background(Color.tintPanel, in: RoundedRectangle(cornerRadius: 9))
            }
            if draft.pendingAttachments > 0 {
                ProgressView("Attaching image…").controlSize(.small)
            }
            if !draft.files.isEmpty { attachments }
            MentionList(picker: draft.mentions)
            ComposerEditor(draft: draft, placeholder: placeholder, pasteAttachment: paste, height: $height,
                           resources: (project, agent.id), editLast: { project.editLastMessage() }) { steer in
                if canSend { project.submit(steer: steer) }
            }.frame(height: height).padding(.horizontal, 3)
            HStack(spacing: 5) {
                Menu {
                    if !project.remoteMode {
                        Button { draft.beginMention() } label: { Label("Mention Resource (@)", systemImage: "at") }
                    }
                    Button { draft.attach(in: project) } label: { Label("Attach File or Folder…", systemImage: "paperclip") }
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
                if let model = project.model, model.supportsFast == true {
                    FastModeButton(selection: project.agent.model, change: project.modelChanged)
                }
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
            draft.receiveAttachments(items, in: project)
        } isTargeted: { targeted = $0 }
    }

    private func paste(_ board: NSPasteboard) -> Bool {
        draft.receivePaste(board, in: project)
    }

    private var attachments: some View {
        let artifacts = draft.files.compactMap { file in
            ProjectArtifact(selectedFile: file).map { (file: file, artifact: $0) }
        }
        let hasImages = artifacts.contains { $0.artifact.kind == .image }
        return ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 7) {
                ForEach(artifacts, id: \.file) { file, artifact in
                    DraftAttachment(artifact: artifact) { draft.files.removeAll { $0 == file } }
                }
            }
        }.frame(height: hasImages ? 84 : 48)
    }
}

extension Draft {
    @discardableResult
    func addAttachments(_ urls: [URL]) -> Bool {
        let local = urls.compactMap { ProjectArtifact(selectedFile: $0)?.url }
        guard !local.isEmpty else { return false }
        var seen = Set(files.map(\.path))
        files += local.filter { seen.insert($0.path).inserted }
        focus()
        return true
    }
}

private struct DraftAttachment: View {
    let artifact: ProjectArtifact
    let remove: () -> Void
    @State private var preview: LocalMedia.Preview?
    @State private var expanded = false

    @State private var hovered = false
    @FocusState private var removeFocused: Bool

    private var canPlay: Bool { artifact.kind == .video || artifact.kind == .audio }

    var body: some View {
        Group {
            if let image = preview?.image {
                AttachmentThumbnail(image: image, name: artifact.name, height: 76) { expanded = true }
                    .frame(width: 96)
                    .overlay(alignment: .topTrailing) {
                        Button(action: remove) {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .semibold))
                                .frame(width: 23, height: 23)
                                .foregroundStyle(.white)
                                .background(.black.opacity(hovered || removeFocused ? 0.86 : 0.58), in: Circle())
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .focused($removeFocused)
                        .accessibilityLabel("Remove \(artifact.name)")
                        .help("Remove \(artifact.name)")
                        .padding(4)
                    }
                    .onHover { hovered = $0 }
            } else {
                HStack(spacing: 5) {
                    Button { expanded = true } label: {
                        HStack(spacing: 7) {
                            Symbol(artifact.kind.attachmentSymbol, size: 18).foregroundStyle(Color.brand)
                                .frame(width: 34, height: 34)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: artifact.name).font(.callout).lineLimit(1).truncationMode(.middle)
                                if let failure = preview?.failure {
                                    Text(failure.rawValue).font(.caption).foregroundStyle(Color.warn)
                                } else if canPlay {
                                    Text("Sent as a file path").font(.caption).foregroundStyle(Color.mutedInk)
                                }
                            }.frame(maxWidth: 165, alignment: .leading)
                        }
                    }
                    .buttonStyle(.plain).disabled(!canPlay)
                    .accessibilityLabel(artifact.name)
                    .accessibilityValue(preview?.failure?.rawValue ?? "")
                    IconButton("xmark", "Remove \(artifact.name)", size: 10, action: remove)
                }
                .padding(5).background(Color.panel, in: RoundedRectangle(cornerRadius: 9))
                .help(artifact.url.path)
            }
        }
        .sheet(isPresented: $expanded) { MediaPreview(artifact: artifact) }
        .task(id: artifact.id) {
            let result = await LocalMedia.shared.preview(artifact, pixels: 256)
            if !Task.isCancelled { preview = result }
        }
    }
}

struct ModelMenu: View {
    var project: ProjectWindow
    var body: some View {
        Menu {
            ForEach(project.snapshot.models) { model in
                Button {
                    let current = project.agent.model.effort
                    let effort = current.flatMap { model.supports($0) ? $0 : nil } ?? model.validDefaultEffort
                    project.modelChanged(.init(model: model.id, effort: effort, fastMode: model.supportsFast == true ? project.agent.model.fastMode : nil))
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
            let selected = project.modelEffort
            Menu {
                ForEach(model.efforts, id: \.self) { effort in
                    Button {
                        project.modelChanged(.init(model: model.id, effort: effort, fastMode: model.supportsFast == true ? project.agent.model.fastMode : nil))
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
                Button("Cancel") { project.run { try await project.client.cancelLogin() } }
            case .failed(let reason):
                Symbol("exclamationmark.circle").foregroundStyle(Color.trouble)
                Text(reason).lineLimit(3).help(reason)
                Spacer()
                Button("Retry") { project.run { try await project.client.connect() } }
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
                Text("Conductor’s subagents use a read-only shell. Their results appear in Full Stream.")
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

struct FastModeButton: View {
    let selection: ModelSelection
    let change: (ModelSelection) -> Void

    var body: some View {
        let active = selection.fastMode == true
        Button {
            var next = selection
            next.fastMode = !active
            change(next)
        } label: {
            Symbol(active ? "bolt.fill" : "bolt", size: 14)
                .foregroundStyle(active ? Color.brand : Color.mutedInk)
                .frame(width: 25, height: 25)
                .background(active ? Color.tintPanel : .clear, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Fast mode")
        .accessibilityValue(active ? "On" : "Off")
        .help(active ? "Disable Fast mode for future turns" : "Enable Fast mode for future turns. May use more credits.")
    }
}

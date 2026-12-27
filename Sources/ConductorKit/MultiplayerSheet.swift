import AppKit
import ConductorCore
import SwiftUI

extension MultiplayerStatus {
    var displayMode: String {
        switch mode {
        case .solo: "Local"
        case .hosting: "Hosting"
        case .joining: "Joining"
        case .joined: "Connected"
        case .disconnected: "Disconnected"
        }
    }
}

struct MultiplayerSheet: View {
    private enum Connection: String, CaseIterable {
        case direct = "Direct TLS"
        case ssh = "SSH tunnel"
    }

    let project: ProjectWindow
    @Environment(\.dismiss) private var dismiss
    @State private var machineName = Host.current().localizedName ?? "Mac"
    @State private var connection = Connection.direct
    @State private var address = ""
    @State private var sshDestination = ""
    @State private var invite = ""
    @State private var port = ""
    @State private var loopback = true
    @State private var joiningForm = false
    @State private var operation: UUID?
    @State private var problem: String?
    @State private var confirmingLeave = false
    @State private var copiedInvite = false
    private var status: MultiplayerStatus { project.snapshot.multiplayer }
    private var busy: Bool { operation != nil }
    private var hostPort: UInt16? { port.clean.isEmpty ? 0 : UInt16(port.clean) }
    private var machines: [MultiplayerPeer] { status.peers }
    private var isJoinForm: Bool { status.isRemote || joiningForm }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let review = status.settingsReview {
                reviewBody(review)
            } else {
                header
                ScrollView {
                    VStack(alignment: .leading, spacing: 17) {
                        switch status.mode {
                        case .solo, .disconnected: connectionForm
                        case .joining:
                            Text(status.syncStatus.isEmpty ? "Connecting…" : status.syncStatus)
                        case .hosting, .joined: sessionDetails
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                errorMessage
                footer
            }
        }
        .padding(22)
        .frame(minWidth: 580, idealWidth: 710, minHeight: 430, idealHeight: 520)
        .background(Color.canvas)
        .interactiveDismissDisabled(busy || status.mode == .joining)
        .onChange(of: status.mode) { _, _ in copiedInvite = false }
        .confirmationDialog(status.isRemote ? "Detach from the remote project?" : "Stop hosting this project?",
                            isPresented: $confirmingLeave) {
            Button(status.isRemote ? "Detach" : "Stop Hosting", role: .destructive) {
                perform { await project.engine.leaveMultiplayer() }
            }
        } message: {
            Text(status.isRemote
                 ? "Detaching restores local project operation. Applied settings and existing remote worktrees stay on this Mac."
                 : "Connected machines will lose access. Review any work they still need to sync first.")
        }
    }

    private var header: some View {
        HStack {
            Text("Multiplayer").font(.title2.weight(.semibold))
            Spacer()
            if status.isRemote { Label("Remote", systemImage: "network").foregroundStyle(Color.brand) }
            Text(status.displayMode).foregroundStyle(Color.mutedInk)
        }.font(.callout)
    }

    private var connectionForm: some View {
        VStack(alignment: .leading, spacing: 14) {
            if status.isRemote {
                Text("Reconnect to the host with its current invite. Work stays paused while this project is disconnected.")
            } else {
                Picker("Session", selection: $joiningForm) {
                    Text("Host").tag(false)
                    Text("Join").tag(true)
                }.pickerStyle(.segmented).labelsHidden()
            }
            Labeled("Machine name") {
                TextField("Name teammates will see", text: $machineName).textFieldStyle(.roundedBorder)
            }
            if isJoinForm {
                if !status.isRemote {
                    Text("Open a full Git checkout that shares history with the host before joining.")
                        .font(.callout).foregroundStyle(Color.mutedInk)
                }
                Picker("Connection", selection: $connection) {
                    ForEach(Connection.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented)
                if connection == .direct {
                    Labeled("Host address") {
                        TextField("Hostname or IP address", text: $address).textFieldStyle(.roundedBorder)
                    }
                } else {
                    Labeled("SSH destination") {
                        TextField("user@hostname", text: $sshDestination).textFieldStyle(.roundedBorder)
                    }
                    Text("SSH needs a saved host key and noninteractive authentication on the client.")
                        .font(.callout).foregroundStyle(Color.mutedInk)
                }
                Labeled("Private invite") {
                    SecureField("Paste the invite from the host", text: $invite).textFieldStyle(.roundedBorder)
                }
                Text("Join only a host you trust. It can send assignments that run under your local Codex account and permissions. Committed worker output and board activity are shared with the project.")
                    .font(.callout).foregroundStyle(Color.mutedInk)
            } else {
                Toggle("Listen on this Mac only (for SSH forwarding)", isOn: $loopback)
                Labeled("Listening port") {
                    TextField("Automatic", text: $port).textFieldStyle(.roundedBorder)
                }
                Text("Hosting shares the project’s Git history, tickets, board history (including addressed posts), prompts, standing instructions, and memory. Anyone with the invite can join while this listener is open. Share it privately with people you trust.")
                    .font(.callout).foregroundStyle(Color.mutedInk)
            }
            if status.isRemote { clientRestrictions }
        }
        .disabled(busy)
        .onChange(of: joiningForm) { _, isJoining in if !isJoining { invite = "" } }
    }

    private var sessionDetails: some View {
        VStack(alignment: .leading, spacing: 16) {
            if status.mode == .hosting, let invite = status.invite {
                HStack {
                    Text("Share the invite and this Mac’s hostname privately with each client.")
                    Spacer(minLength: 12)
                    Button(copiedInvite ? "Invite Copied" : "Copy Private Invite") { copyInvite(invite) }.disabled(busy)
                }
            }
            if status.isRemote { clientRestrictions }
            VStack(alignment: .leading, spacing: 7) {
                Text("Machines").font(.headline)
                if status.mode == .hosting {
                    HStack {
                        Label(status.name + " (This Mac)", systemImage: "desktopcomputer")
                        Spacer()
                        Text("\(project.state.liveWorkers) / \(project.state.settings.maxWorkers) worker slots")
                            .font(.callout).monospacedDigit().foregroundStyle(Color.mutedInk)
                    }
                    if machines.isEmpty { Text("Waiting for clients…").foregroundStyle(Color.mutedInk) }
                }
                ForEach(machines) { machine in
                    HStack {
                        Image(systemName: machine.connected ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(machine.connected ? Color.success : Color.mutedInk)
                            .accessibilityHidden(true)
                        Text(machine.name + (machine.id == status.machineID ? " (This Mac)" : ""))
                        Text(machine.connected ? "Connected" : "Disconnected")
                            .font(.callout).foregroundStyle(Color.mutedInk)
                        Spacer()
                        Text("\(machine.active) / \(machine.capacity) worker slots").monospacedDigit()
                            .font(.callout).foregroundStyle(Color.mutedInk)
                        if status.mode == .hosting && machine.id != status.machineID && machine.connected {
                            Button("Sync Git") { perform { try await project.engine.syncMultiplayer(machineID: machine.id) } }
                                .disabled(busy).accessibilityLabel("Sync Git with \(machine.name)")
                        }
                    }
                }
            }
            VStack(alignment: .leading, spacing: 7) {
                Text("Git exchange").font(.headline)
                if let base = status.base {
                    HStack {
                        Text("Shared base")
                        Text(base).font(.callout.monospaced()).textSelection(.enabled)
                        Spacer(minLength: 0)
                        Button("Copy Base") { project.copy(base) }
                    }
                }
                if !status.syncStatus.isEmpty {
                    Text(status.syncStatus).foregroundStyle(Color.mutedInk)
                }
                Text("Sync exchanges committed work. Review imported refs before integrating changes.")
                    .font(.callout).foregroundStyle(Color.mutedInk)
            }
            if !status.agents.isEmpty {
                VStack(alignment: .leading, spacing: 7) {
                    Text("Agent directory").font(.headline)
                    ForEach(status.agents) { agent in
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(agent.name) · \(agent.role.title) · \(machineName(for: agent.machineID))")
                            Text("\(agent.path) · \(agent.status)")
                                .font(.callout).foregroundStyle(Color.mutedInk).textSelection(.enabled)
                            if let branch = agent.branch {
                                Text(branch).font(.callout.monospaced()).textSelection(.enabled)
                            }
                            if let ref = agent.ref {
                                HStack {
                                    Text(ref).font(.callout.monospaced()).textSelection(.enabled)
                                    Spacer(minLength: 0)
                                    Button("Copy Ref") { project.copy(ref) }
                                        .accessibilityLabel("Copy imported Git ref for \(agent.name)")
                                }
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }

    private var clientRestrictions: some View {
        Text("The host runs the Conductor and owns the ticket queue. This Mac runs assigned workers and their helpers using local settings and approvals.")
            .font(.callout).foregroundStyle(Color.mutedInk)
    }

    private var errorMessage: some View {
        Group {
            if let problem = problem ?? status.error {
                Text(problem).font(.callout).foregroundStyle(Color.trouble).textSelection(.enabled)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if busy { ProgressView().controlSize(.small) }
            if status.mode == .hosting || status.isRemote && status.mode != .joining {
                Button(status.isRemote ? "Detach…" : "Stop Hosting…", role: .destructive) {
                    confirmingLeave = true
                }.disabled(busy)
            }
            if status.mode == .joined {
                Button("Disconnect") { perform { await project.engine.disconnectMultiplayer() } }.disabled(busy)
            }
            Spacer()
            if status.mode == .joining {
                Button(status.isRemote ? "Disconnect" : "Cancel Join", role: .cancel, action: cancelJoin)
                    .keyboardShortcut(.cancelAction)
            } else {
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
            }
            if status.mode == .solo || status.mode == .disconnected {
                if isJoinForm {
                    Button(status.isRemote ? "Reconnect" : "Join") { join() }
                        .buttonStyle(FilledStyle()).disabled(busy || machineName.clean.isEmpty || invite.clean.isEmpty ||
                            (connection == .direct ? address.clean.isEmpty : sshDestination.clean.isEmpty))
                } else {
                    Button("Start Hosting") {
                        guard let port = hostPort else { return }
                        perform { try await project.engine.hostMultiplayer(name: machineName, port: port, loopbackOnly: loopback) }
                    }.buttonStyle(FilledStyle()).disabled(busy || machineName.clean.isEmpty || hostPort == nil)
                }
            } else if status.mode == .hosting {
                Button("Sync All Git") {
                    perform { try await project.engine.syncMultiplayer() }
                }.buttonStyle(FilledStyle())
                    .disabled(busy || !machines.contains { $0.id != status.machineID && $0.connected })
            }
        }
    }

    private func reviewBody(_ review: MultiplayerSettingsReview) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Review settings from \(review.hostName)").font(.title2.weight(.semibold))
            Text("Choose which settings to use before accepting work. This choice is saved for future connections to this project.")
            VStack(alignment: .leading, spacing: 4) {
                Text("Settings kept on this Mac").fontWeight(.semibold)
                Text(review.localOnly.joined(separator: " · ")).foregroundStyle(Color.mutedInk)
                    .fixedSize(horizontal: false, vertical: true)
            }.font(.callout)
            Divider()
            if review.changes.isEmpty {
                Text("The shared settings already match.").frame(maxHeight: .infinity, alignment: .topLeading)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        ForEach(review.changes) { change in
                            VStack(alignment: .leading, spacing: 8) {
                                Label(change.title, systemImage: change.oldValue == nil ? "plus.circle" :
                                        change.newValue == nil ? "minus.circle" : "arrow.left.arrow.right")
                                    .font(.headline)
                                settingValue("Local", value: change.oldValue)
                                settingValue("Host", value: change.newValue)
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Divider()
            errorMessage
            HStack(spacing: 10) {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", role: .cancel) { resolve(.cancel) }.keyboardShortcut(.cancelAction)
                Button("Keep Local") { resolve(.keepLocal) }
                Button("Apply") { resolve(.apply) }.buttonStyle(FilledStyle())
            }.disabled(busy)
        }
    }

    private func settingValue(_ title: String, value: String?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(Color.mutedInk)
            if let value, !value.isEmpty {
                Text(verbatim: value).font(.callout.monospaced()).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(value == nil ? "Absent" : "Empty").font(.callout.italic())
                    .foregroundStyle(Color.mutedInk)
            }
        }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.raised, in: RoundedRectangle(cornerRadius: 6))
    }

    private func machineName(for id: String) -> String {
        machines.first { $0.id == id }?.name ?? id
    }

    private func copyInvite(_ credential: String) {
        let board = NSPasteboard.general
        let item = NSPasteboardItem()
        item.setString(credential, forType: .string)
        item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        board.clearContents()
        guard board.writeObjects([item]) else {
            problem = "Couldn’t copy the private invite."
            return
        }
        problem = nil
        copiedInvite = true
        let count = board.changeCount
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(120))
            if NSPasteboard.general.changeCount == count { NSPasteboard.general.clearContents() }
        }
    }

    private func join() {
        let credential = invite.clean
        invite = ""
        perform {
            try await project.engine.joinMultiplayer(invite: credential, name: machineName,
                host: connection == .direct ? address.clean : nil,
                sshDestination: connection == .ssh ? sshDestination.clean : nil)
        }
    }

    private func cancelJoin() {
        operation = nil
        problem = nil
        Task { await project.engine.disconnectMultiplayer() }
    }

    private func resolve(_ choice: MultiplayerSettingsChoice) {
        perform { try await project.engine.resolveMultiplayerSettings(choice) }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        let id = UUID()
        operation = id
        problem = nil
        Task { @MainActor in
            defer { if operation == id { operation = nil } }
            do { try await action() }
            catch is CancellationError {}
            catch { if operation == id { problem = error.localizedDescription } }
        }
    }
}

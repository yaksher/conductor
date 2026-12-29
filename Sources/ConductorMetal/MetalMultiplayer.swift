import AppKit
import ConductorCore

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

struct MetalMultiplayerForm {
    enum Route: Equatable {
        case host(port: UInt16, loopback: Bool)
        case direct(String)
        case ssh(String)
    }

    var joining = false
    var ssh = false
    var loopback = true

    func route(name: String, port: String, destination: String, invite: String, remote: Bool) -> Route? {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        if joining || remote {
            let destination = destination.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !destination.isEmpty, !invite.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return ssh ? .ssh(destination) : .direct(destination)
        }
        let port = port.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = UInt16(port.isEmpty ? "0" : port) else { return nil }
        return .host(port: value, loopback: loopback)
    }
}

extension Desktop {
    func showMultiplayer() {
        guard multiplayerPanel == nil else { return }
        let panel = MetalMultiplayerPanel(self)
        multiplayerPanel = panel
        panel.present()
    }

    func updateMultiplayer() {
        if let multiplayerPanel {
            multiplayerPanel.refresh()
        } else if engine?.client != nil, view.snapshot.multiplayer.settingsReview != nil {
            showMultiplayer()
        }
    }
}

@MainActor final class MetalMultiplayerPanel: NSObject, NSTextFieldDelegate {
    private final class Document: NSView {
        override var isFlipped: Bool { true }
    }

    private final class Button: NSButton {
        var handler: ((MetalMultiplayerPanel) -> Void)?
    }

    private weak var desktop: Desktop?
    private weak var session: Session?
    private let client: ProjectClient?
    private let dialog: Dialog
    private let content = Document()
    private let scroll = NSScrollView()
    private let body = Document()
    private let actions = NSStackView()
    private let name = NSTextField(string: Host.current().localizedName ?? "Mac")
    private let port = NSTextField()
    private let address = NSTextField()
    private let destination = NSTextField()
    private let invite = NSSecureTextField()
    private var form = MetalMultiplayerForm()
    private weak var submit: NSButton?
    private var status = MultiplayerStatus()
    private var workers = 0
    private var capacity = 0
    private var operation: UUID?
    private var cancelling = false
    private var problem: String?
    private var confirmingLeave = false
    private var copied = false
    private var y: CGFloat = 0
    private var width: CGFloat { dialog.width - 24 }
    private var busy: Bool { operation != nil }
    private var current: Bool {
        guard let desktop else { return false }
        return desktop.multiplayerPanel === self && desktop.session === session && desktop.engine?.client === client
    }

    init(_ desktop: Desktop) {
        self.desktop = desktop
        session = desktop.session
        client = desktop.engine?.client
        dialog = Dialog("Multiplayer", icon: "network", width: min(650, desktop.window.frame.width - 90))
        super.init()
    }

    func present() {
        guard let desktop else { return }
        let height = min(430, max(275, desktop.window.frame.height - 235))
        dialog.custom(content, height: height)
        scroll.frame = NSRect(x: 0, y: 0, width: dialog.width, height: height)
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.documentView = body
        content.addSubview(scroll)
        actions.orientation = .horizontal
        actions.spacing = 8
        refresh(force: true)
        dialog.shouldClose = { [weak self] _ in
            guard let self, current, client != nil else { return true }
            if confirmingLeave { confirmingLeave = false; render(); return false }
            if let review = status.settingsReview { resolve(.cancel, review); return false }
            if status.mode == .joining { cancelJoin(); return false }
            return !busy
        }
        dialog.present([], close: "Close", parent: desktop.window) { [weak self, weak desktop] _ in
            guard let self else { return }
            invite.stringValue = ""
            if desktop?.multiplayerPanel === self { desktop?.multiplayerPanel = nil }
        }
        if let root = dialog.buttons.last?.superview {
            root.addSubview(actions)
            layoutFooter()
        }
    }

    private func layoutFooter() {
        guard let close = dialog.buttons.last else { return }
        let joining = status.mode == .joining && status.settingsReview == nil
        let title = confirmingLeave || status.settingsReview != nil ? "Cancel" :
            joining ? (status.isRemote ? "Disconnect" : "Cancel Join") : "Close"
        let right = close.frame.maxX
        close.title = client == nil ? "Close" : title
        close.toolTip = close.title
        close.isEnabled = joining ? !cancelling : !busy
        close.frame.size.width = max(84, close.intrinsicContentSize.width + 8)
        close.frame.origin.x = right - close.frame.width
        let size = actions.fittingSize
        actions.frame = NSRect(x: right - dialog.width, y: close.frame.midY - size.height / 2,
                               width: size.width, height: size.height)
        dialog.panel.recalculateKeyViewLoop()
    }

    func refresh(force: Bool = false) {
        guard let desktop, current else { dialog.dismiss(); return }
        let snapshot = desktop.view.snapshot
        let next = snapshot.multiplayer
        let nextWorkers = snapshot.state.liveWorkers
        let nextCapacity = snapshot.state.settings.maxWorkers
        guard force || next != status ||
                (next.mode == .hosting && (nextWorkers != workers || nextCapacity != capacity)) else { return }
        let changed = next.mode != status.mode || next.isRemote != status.isRemote ||
            next.settingsReview != status.settingsReview || next.invite != status.invite
        if changed {
            invite.stringValue = ""
            confirmingLeave = false
            copied = false
            problem = nil
        }
        status = next
        workers = nextWorkers
        capacity = nextCapacity
        render(reset: changed)
    }

    private func render(reset: Bool = false) {
        let offset = reset ? NSPoint.zero : scroll.contentView.bounds.origin
        body.subviews.forEach { $0.removeFromSuperview() }
        actions.arrangedSubviews.forEach { $0.removeFromSuperview() }
        submit = nil
        y = 0
        if client == nil {
            label("Open a live project to manage multiplayer.", heading: true)
            label(status.displayMode)
            label(status.syncStatus)
        } else if let review = status.settingsReview {
            reviewBody(review)
        } else if confirmingLeave {
            confirmation()
        } else {
            label((status.isRemote ? "Remote  ·  " : "") + status.displayMode, heading: true)
            switch status.mode {
            case .solo, .disconnected: connectionForm()
            case .joining:
                label(status.syncStatus.isEmpty ? "Connecting…" : status.syncStatus)
            case .hosting, .joined: sessionDetails()
            }
            if status.mode == .hosting || (status.isRemote && status.mode != .joining) {
                action(status.isRemote ? "Detach…" : "Stop Hosting…", destructive: true) {
                    $0.confirmingLeave = true
                    $0.render(reset: true)
                }
            }
            if status.mode == .joined {
                action("Disconnect") { panel in panel.perform { try await $0.disconnectMultiplayer() } }
            }
        }
        let message = problem ?? status.error ?? ""
        dialog.problem(message)
        if message.count > 100 { label(message, color: .systemRed) }
        if busy {
            let progress = NSProgressIndicator()
            progress.style = .spinning
            progress.controlSize = .small
            progress.startAnimation(nil)
            actions.addArrangedSubview(progress)
        }
        layoutFooter()
        body.frame.size = NSSize(width: width, height: y)
        scroll.contentView.scroll(to: offset)
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    private func connectionForm() {
        if status.isRemote {
            label("Reconnect to the host with its current invite. Work stays paused while this project is disconnected.")
        } else {
            segments(["Host", "Join"], second: form.joining, action: #selector(changeSession))
        }
        field(name, "Machine name", "Name teammates will see")
        if status.isRemote || form.joining {
            if !status.isRemote { label("Open a full Git checkout that shares history with the host before joining.") }
            segments(["Direct TLS", "SSH tunnel"], second: form.ssh, action: #selector(changeTransport))
            if form.ssh {
                field(destination, "SSH destination", "user@hostname")
                label("SSH needs a saved host key and noninteractive authentication on the client.")
            } else {
                field(address, "Host address", "Hostname or IP address")
            }
            field(invite, "Private invite", "Paste the invite from the host")
            label("Join only a host you trust. It can send assignments that run under your local Codex account and permissions. Committed worker output and board activity are shared with the project.")
            if status.isRemote { restrictions() }
            submit = action(status.isRemote ? "Reconnect" : "Join", primary: true) { $0.connect() }
        } else {
            let local = NSButton(checkboxWithTitle: "Listen on this Mac only (for SSH forwarding)",
                                 target: self, action: #selector(changeLoopback))
            local.state = form.loopback ? .on : .off
            local.isEnabled = !busy
            add(local, height: 22)
            field(port, "Listening port", "Automatic")
            label("Hosting shares the project’s Git history, tickets, board history (including addressed posts), prompts, standing instructions, and memory. Anyone with the invite can join while this listener is open. Share it privately with people you trust.")
            submit = action("Start Hosting", primary: true) { $0.connect() }
        }
        validate()
    }

    private func restrictions() {
        label("The host runs the Conductor and owns the ticket queue. This Mac runs assigned workers and their helpers using local settings and approvals.")
    }

    @objc private func changeSession(_ control: NSSegmentedControl) {
        form.joining = control.selectedSegment == 1
        if !form.joining { invite.stringValue = "" }
        problem = nil
        render(reset: true)
    }

    @objc private func changeTransport(_ control: NSSegmentedControl) {
        form.ssh = control.selectedSegment == 1
        render()
    }

    @objc private func changeLoopback(_ control: NSButton) { form.loopback = control.state == .on }

    func controlTextDidChange(_ obj: Notification) { validate() }

    private var route: MetalMultiplayerForm.Route? {
        form.route(name: name.stringValue, port: port.stringValue,
                   destination: (form.ssh ? destination : address).stringValue,
                   invite: invite.stringValue, remote: status.isRemote)
    }

    private func validate() { submit?.isEnabled = !busy && route != nil }

    private func connect() {
        guard let route, !busy else { return }
        let machine = name.stringValue
        let credential = invite.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        invite.stringValue = ""
        perform { client in
            switch route {
            case let .host(port, loopback):
                try await client.hostMultiplayer(name: machine, port: port, loopbackOnly: loopback)
            case let .direct(host):
                try await client.joinMultiplayer(invite: credential, name: machine, host: host)
            case let .ssh(destination):
                try await client.joinMultiplayer(invite: credential, name: machine, sshDestination: destination)
            }
        }
    }

    private func sessionDetails() {
        let hosting = status.mode == .hosting
        if hosting && status.invite != nil {
            label("Share the invite and this Mac’s hostname privately with each client.")
            inline(copied ? "Invite Copied" : "Copy Private Invite") { panel in
                guard let value = panel.status.invite else { return }
                panel.copied = MetalPrivateClipboard.shared.copy(value)
                panel.problem = panel.copied ? nil : "Couldn’t copy the private invite."
                panel.render()
            }
        }
        if status.isRemote { restrictions() }
        label("Machines", heading: true)
        if hosting {
            label("\(status.name) (This Mac)  ·  \(workers) / \(capacity) worker slots")
            if status.peers.isEmpty { label("Waiting for clients…") }
        }
        for peer in status.peers {
            let local = peer.id == status.machineID
            let machine = reviewText(peer.name) + (local ? " (This Mac)" : "")
            let state = peer.connected ? "Connected" : "Disconnected"
            label("\(machine)  ·  \(state)  ·  \(peer.active) / \(peer.capacity) worker slots",
                  color: peer.connected ? .labelColor : .secondaryLabelColor)
            if hosting && !local && peer.connected {
                inline("Sync Git", accessibility: "Sync Git with \(machine)") { panel in
                    panel.perform { try await $0.syncMultiplayer(machineID: peer.id) }
                }
            }
        }
        if hosting {
            let sync = action("Sync All Git", primary: true) { panel in
                panel.perform { try await $0.syncMultiplayer() }
            }
            sync.isEnabled = !busy && status.peers.contains { $0.id != status.machineID && $0.connected }
        }
        label("Git exchange", heading: true)
        if let base = status.base {
            label("Shared base  ·  " + base, mono: true)
            inline("Copy Base") { $0.copyReference(base) }
        }
        label(status.syncStatus)
        label("Sync exchanges committed work. Review imported refs before integrating changes.")
        if !status.agents.isEmpty { label("Agent directory", heading: true) }
        for agent in status.agents {
            let machine = status.peers.first { $0.id == agent.machineID }?.name ?? agent.machineID
            label(reviewText("\(agent.name)  ·  \(agent.role.title)  ·  \(machine)"), color: .labelColor)
            label(reviewText("\(agent.path)  ·  \(agent.status)"))
            if let branch = agent.branch { label(reviewText(branch), mono: true) }
            if let ref = agent.ref {
                label(reviewText(ref), mono: true)
                inline("Copy Ref", accessibility: "Copy imported Git ref for \(agent.name)") { $0.copyReference(ref) }
            }
            y += 6
        }
    }

    private func copyReference(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    private func confirmation() {
        let remote = status.isRemote
        label(remote ? "Detach from the remote project?" : "Stop hosting this project?", heading: true)
        label(remote
              ? "Detaching restores local project operation. Applied settings and existing remote worktrees stay on this Mac."
              : "Connected machines will lose access. Review any work they still need to sync first.")
        action(remote ? "Detach" : "Stop Hosting", destructive: true) { panel in
            panel.confirmingLeave = false
            panel.perform { try await $0.leaveMultiplayer() }
        }
    }

    private func reviewBody(_ review: MultiplayerSettingsReview) {
        label("Review settings from " + reviewText(review.hostName), heading: true)
        label("Choose which settings to use before accepting work. This choice is saved for future connections to this project.")
        label("Settings kept on this Mac", heading: true)
        label(review.localOnly.joined(separator: " · "))
        if review.changes.isEmpty { label("The shared settings already match.") }
        for change in review.changes {
            let kind = change.oldValue == nil ? "Added" : change.newValue == nil ? "Removed" : "Changed"
            label(kind + "  ·  " + reviewText(change.title), heading: true)
            for (title, value) in [("Local", change.oldValue), ("Host", change.newValue)] {
                label(title, color: .labelColor)
                if let value, !value.isEmpty { label(reviewText(value), mono: true) }
                else { label(value == nil ? "Absent" : "Empty") }
            }
        }
        action("Keep Local") { $0.resolve(.keepLocal, review) }
        action("Apply", primary: true) { $0.resolve(.apply, review) }
    }

    private func resolve(_ choice: MultiplayerSettingsChoice, _ review: MultiplayerSettingsReview) {
        guard !busy, status.settingsReview == review else { return }
        perform { [weak self] client in
            let latest = try await client.snapshot()
            guard let self, current, status.settingsReview == review,
                  latest.multiplayer.settingsReview == review else {
                throw ConductorError("The settings review changed. Check the current comparison before continuing.")
            }
            try await client.resolveMultiplayerSettings(choice)
        }
    }

    private func cancelJoin() {
        guard status.mode == .joining, !cancelling else { return }
        perform(cancel: true) { try await $0.disconnectMultiplayer() }
    }

    // Joining may still be awaiting its RPC when the user cancels. Only the
    // most recent operation may clear progress or publish an error.
    private func perform(cancel: Bool = false, _ work: @escaping @MainActor (ProjectClient) async throws -> Void) {
        guard current, let client, !busy || cancel else { return }
        let id = UUID()
        operation = id
        cancelling = cancel
        problem = nil
        render()
        Task { [weak self] in
            guard let self, current, operation == id else { return }
            do { try await work(client) }
            catch is CancellationError {}
            catch { if current, operation == id { problem = error.localizedDescription } }
            guard current, operation == id else { return }
            operation = nil
            cancelling = false
            render()
            if problem != nil { body.scrollToVisible(NSRect(x: 0, y: y - 8, width: 1, height: 1)) }
        }
    }

    private func add(_ view: NSView, height: CGFloat, width customWidth: CGFloat? = nil) {
        view.frame = NSRect(x: 2, y: y, width: customWidth ?? width - 4, height: height)
        body.addSubview(view)
        y += height + 8
    }

    private func label(_ text: String, heading: Bool = false, mono: Bool = false, color: NSColor = .secondaryLabelColor) {
        guard !text.isEmpty else { return }
        if heading && y > 0 { y += 6 }
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = mono ? .monospacedSystemFont(ofSize: 12, weight: .regular) :
            .systemFont(ofSize: heading ? 14 : 13, weight: heading ? .semibold : .regular)
        label.textColor = heading ? .labelColor : color
        label.isSelectable = true
        label.preferredMaxLayoutWidth = width - 4
        add(label, height: ceil(label.intrinsicContentSize.height) + 2)
    }

    private func field(_ input: NSTextField, _ title: String, _ hint: String) {
        input.delegate = self
        input.isEnabled = !busy
        input.placeholderString = hint
        input.setAccessibilityLabel(title)
        input.bezelStyle = .roundedBezel
        let caption = NSTextField(labelWithString: title)
        caption.frame = NSRect(x: 2, y: y + 4, width: 135, height: 21)
        body.addSubview(caption)
        input.frame = NSRect(x: 140, y: y, width: width - 144, height: 25)
        body.addSubview(input)
        y += 36
    }

    private func segments(_ titles: [String], second: Bool, action: Selector) {
        let picker = NSSegmentedControl(labels: titles, trackingMode: .selectOne, target: self, action: action)
        picker.selectedSegment = second ? 1 : 0
        picker.segmentDistribution = .fillEqually
        picker.isEnabled = !busy
        add(picker, height: 27)
    }

    @objc private func clicked(_ button: Button) {
        guard current, button.isEnabled, button.window != nil else { return }
        button.handler?(self)
    }

    private func button(_ title: String, _ handler: @escaping (MetalMultiplayerPanel) -> Void) -> Button {
        let button = Button(title: title, target: self, action: #selector(clicked))
        button.bezelStyle = .rounded
        button.isEnabled = !busy
        button.handler = handler
        button.sizeToFit()
        return button
    }

    @discardableResult
    private func action(_ title: String, primary: Bool = false, destructive: Bool = false,
                        _ handler: @escaping (MetalMultiplayerPanel) -> Void) -> NSButton {
        let button = button(title, handler)
        button.controlSize = .large
        button.font = .systemFont(ofSize: 13, weight: .medium)
        if primary {
            button.bezelColor = Dialog.color(accent)
            button.contentTintColor = Dialog.color(dark)
        }
        if destructive { button.contentTintColor = .systemRed }
        actions.addArrangedSubview(button)
        return button
    }

    private func inline(_ title: String, accessibility: String? = nil,
                        _ handler: @escaping (MetalMultiplayerPanel) -> Void) {
        let button = button(title, handler)
        if let accessibility { button.setAccessibilityLabel(accessibility) }
        add(button, height: 28, width: button.frame.width)
    }
}

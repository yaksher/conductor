import AppKit
import ConductorCore
import CoreImage.CIFilterBuiltins

extension MobileSessionDuration {
    var renewalLabel: String {
        switch self {
        case .twelveHours: "12 hours"
        case .oneDay: "1 day"
        case .threeDays: "3 days"
        case .sevenDays: "7 days"
        }
    }
}

extension Desktop {
    func attachMobile() {
        guard mobileControl == nil else { return }
        let control = MetalMobileControl(client: MobileClient())
        mobileControl = control
        view.mobileControl = control
        control.onUpdate = { [weak self] in self?.view.refresh() }
        Task { await control.refresh() }
    }

    func prepareMobileDetach() async -> Bool {
        await mobileControl?.prepareToDetach() ?? true
    }

    func detachMobile() {
        mobileControl?.detach()
        mobileControl = nil
        view.mobileControl = nil
    }

    func showMobile() {
        guard let mobileControl, window.attachedSheet == nil else { return }
        MetalMobileSheet(control: mobileControl).present(parent: window)
    }
}

@MainActor
final class MetalMobileSheet: NSView, NSTextFieldDelegate {
    override var isFlipped: Bool { true }
    private final class Devices: NSView { override var isFlipped: Bool { true } }
    private let control: MetalMobileControl
    private let address = MetalField()
    private let port = MetalField(string: "8787")
    private let start = MetalButton()
    private let devices = NSScrollView()
    private var direct = false
    private var consent = MobileConsent()
    private var duration = MobileSessionDuration.sevenDays
    private var includeCode = false
    private var copied = false
    private var confirmingStop = false
    private weak var terminalDialog: Dialog?
    private var dismissing = false
    private var displayedExpiry: Date?
    private weak var countdown: NSTextField?
    private var expiryTimer: Task<Void, Never>?
    private var qrImage: NSImage?
    private var qrOrigin = ""
    private var busy: Bool { control.busy || control.starting }
    private var enabled: Bool { !busy && !control.statusUnavailable }

    init(control: MetalMobileControl) {
        self.control = control
        super.init(frame: NSRect(x: 0, y: 0, width: 530, height: 424))
        address.placeholderString = "https://mac.example.ts.net"
        address.setAccessibilityLabel("HTTPS address on the phone")
        address.delegate = self
        port.setAccessibilityLabel("Local port")
        devices.hasVerticalScroller = true
        devices.drawsBackground = false
        devices.documentView = Devices()
    }

    required init?(coder: NSCoder) { fatalError() }

    func present(parent: NSWindow) {
        let dialog = Dialog("Mobile control", "All current and future projects hosted by this copy of Conductor", icon: "iphone", width: bounds.width)
        dialog.custom(self, height: bounds.height)
        dialog.shouldClose = { [weak control] _ in
            guard control?.starting != true else { return false }
            control?.cancelPairing()
            return true
        }
        control.onSheetUpdate = { [weak self, weak dialog] in
            guard let self else { return }
            dialog?.busy = control.starting
            dialog?.problem(control.error ?? control.warning?.message ?? "")
            render()
        }
        dialog.problem(control.error ?? control.warning?.message ?? "")
        control.dismissSheet = { [weak self, weak dialog] in
            self?.dismissing = true
            if let confirmation = self?.terminalDialog {
                // Let the child detach before ending its parent sheet.
                confirmation.dismiss()
            } else {
                dialog?.dismiss()
            }
        }
        render()
        if !control.running { dialog.focus = address }
        dialog.present([], close: "Done", parent: parent) { [self] _ in
            dismissing = true
            terminalDialog?.dismiss()
            control.onSheetUpdate = nil
            control.dismissSheet = nil
            control.cancelPairing()
            expiryTimer?.cancel()
            qrImage = nil
            subviews = []
        }
        Task { await control.refresh() }
    }

    private func place(_ view: NSView, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) {
        view.frame = NSRect(x: x, y: y, width: width, height: height)
        addSubview(view)
    }

    @discardableResult
    private func label(_ text: String, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat,
                       _ color: NSColor = muted.native, bold: Bool = false) -> NSTextField {
        let field = MetalField(wrappingLabelWithString: text)
        field.font = .systemFont(ofSize: 12, weight: bold ? .semibold : .regular)
        field.textColor = color
        place(field, x, y, width, height)
        return field
    }

    @discardableResult
    private func button(_ title: String, _ action: Selector, _ x: CGFloat, _ y: CGFloat,
                        _ width: CGFloat, destructive: Bool = false) -> MetalButton {
        let button = MetalButton(title: title, target: self, action: action)
        button.hasDestructiveAction = destructive
        button.role = destructive ? .destructive : .normal
        button.isEnabled = enabled
        place(button, x, y, width, 30)
        return button
    }

    private func toggle(_ title: String, _ action: Selector, _ on: Bool, _ y: CGFloat) {
        let check = MetalButton(checkboxWithTitle: title, target: self, action: action)
        check.state = on ? .on : .off
        check.isEnabled = enabled
        place(check, 1, y, 525, 20)
    }

    private func render() {
        defer { MetalChrome.refresh(in: self) }
        subviews = []
        let running = control.running
        let unavailable = control.statusUnavailable
        let state = unavailable ? "Unavailable" : running ? "On" : control.starting ? "Starting…" : "Off"
        label(state, 0, 1, 110, 20, unavailable ? MetalColor.warn.native : running ? MetalColor.success.native : muted.native, bold: true)
        if let warning = control.warning {
            label(warning == .pending ? "Waiting for host confirmation" : "Host revocation unconfirmed",
                  114, 1, 416, 20, MetalColor.warn.native, bold: true)
        }
        if displayedExpiry != control.pairing?.expiresAt || qrOrigin != control.origin {
            displayedExpiry = control.pairing?.expiresAt
            qrOrigin = control.origin
            copied = false
            includeCode = false
            qrImage = nil
            expiryTimer?.cancel()
            if let expiry = displayedExpiry {
                expiryTimer = Task { [weak self] in
                    while expiry > Date() {
                        self?.countdown?.stringValue = Self.remaining(expiry)
                        do { try await Task.sleep(for: .seconds(min(1, max(0, expiry.timeIntervalSinceNow)))) }
                        catch { return }
                    }
                }
            }
        }
        if running { sessions() }
        else { confirmingStop = false; setup() }
    }

    private func setup() {
        label("Paired phones can read chats and board posts, change tickets and direct or interrupt work using your Mac’s account and permissions. This includes hidden and background projects.", 0, 28, 530, 49, ink.native)
        let tabs = MetalSegments(labels: ["HTTPS proxy", "Direct TLS"], trackingMode: .selectOne,
                                      target: self, action: #selector(changeConnectionMode))
        tabs.segmentDistribution = .fillEqually
        tabs.selectedSegment = direct ? 1 : 0
        tabs.isEnabled = enabled
        place(tabs, 0, 79, 530, 28)
        label("HTTPS address on the phone", 0, 118, 400, 19, ink.native, bold: true)
        address.isEnabled = enabled
        place(address, 0, 139, direct ? 530 : 420, 25)
        if !direct {
            label("Local port", 434, 118, 96, 19, ink.native, bold: true)
            port.isEnabled = enabled
            place(port, 434, 139, 96, 25)
        }
        label(direct
              ? "Listens on all interfaces at the address’s port (443 by default). Restrict access with a firewall. Choose a Keychain identity matching the name or IP and trusted by your phone."
              : "Use Tailscale Serve or another trusted HTTPS proxy on this Mac. Forward the entire site to 127.0.0.1 on the local port. Preserve Host and set X-Forwarded-Proto to https.",
              0, 173, 530, 57, direct ? MetalColor.warn.native : muted.native)
        toggle("Allow access to all current and future projects hosted by Metal", #selector(changeScope), consent.allProjects, 233)
        toggle("Allow command approvals from paired phones", #selector(changeApprovals), consent.approvals, 259)
        label("Every paired phone could authorize commands on this Mac. Keep this off to review commands here.",
              0, 283, 530, 37, consent.approvals ? MetalColor.warn.native : muted.native)
        label("Terminal is off by default and requires separate permission per iOS device. To run Standard and Metal together, use different ports and different HTTPS hostnames for web access.",
              0, 323, 530, 55)
        start.title = direct ? "Choose Identity & Start…" : "Start Mobile Control"
        start.role = .primary
        start.target = self
        start.action = #selector(begin)
        place(start, 308, 384, 222, 30)
        updateStart()
    }

    func controlTextDidChange(_ obj: Notification) { updateStart() }
    private func updateStart() {
        start.isEnabled = enabled && control.warning != .pending && consent.allProjects && !address.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @objc private func changeConnectionMode(_ sender: NSSegmentedControl) { direct = sender.selectedSegment == 1; render() }
    @objc private func changeScope(_ sender: NSButton) { consent.allProjects = sender.state == .on; updateStart() }
    @objc private func changeApprovals(_ sender: NSButton) { consent.approvals = sender.state == .on; render() }
    @objc private func begin() {
        let origin = address.stringValue
        let proxy = direct ? nil : port.stringValue
        guard consent.allProjects else { return }
        let allow = consent
        consent = MobileConsent()
        Task { await control.start(address: origin, proxyPort: proxy, consent: allow) }
    }

    static func qrAddress(origin: String, pairing: MobilePairing?, includeCode: Bool) -> String {
        guard includeCode, let pairing, pairing.expiresAt > Date() else { return origin }
        return origin + "/#code=" + pairing.code.replacingOccurrences(of: "-", with: "")
    }

    private static func remaining(_ expiry: Date) -> String {
        let seconds = max(0, Int(ceil(expiry.timeIntervalSinceNow)))
        return String(format: "Single use · %d:%02d left", seconds / 60, seconds % 60)
    }

    private func sessions() {
        label("Open on your phone", 136, 0, 370, 18, ink.native, bold: true)
        let origin = label(control.origin, 136, 21, 390, 32, Dialog.color(accent))
        origin.isSelectable = true
        origin.toolTip = control.origin
        let target = control.localPort.map { "Proxy target · http://127.0.0.1:\($0)" }
        label(target ?? "Direct TLS · All interfaces", 136, 57, 390, 17, target == nil ? MetalColor.warn.native : muted.native)
        label(control.allowsApprovals ? "Phone command approvals enabled" : "Review commands on this Mac",
              136, 77, 390, 18, control.allowsApprovals ? MetalColor.warn.native : muted.native)
        if qrImage == nil {
            let filter = CIFilter.qrCodeGenerator()
            filter.message = Data(Self.qrAddress(origin: control.origin, pairing: control.pairing, includeCode: includeCode).utf8)
            if let output = filter.outputImage {
                let scaled = output.transformed(by: CGAffineTransform(scaleX: 6, y: 6))
                if let cg = CIContext().createCGImage(scaled, from: scaled.extent) {
                    qrImage = NSImage(cgImage: cg, size: NSSize(width: 88, height: 88))
                }
            }
        }
        let qr = NSImageView()
        qr.image = qrImage
        qr.wantsLayer = true
        qr.layer?.backgroundColor = NSColor.white.cgColor
        qr.setAccessibilityLabel(includeCode ? "Private pairing QR code" : "Mobile address QR code")
        place(qr, 0, 20, 110, 110)
        if confirmingStop {
            label("Revoke all sessions?", 136, 105, 146, 21, MetalColor.trouble.native, bold: true)
            button("Keep On", #selector(toggleStop), 286, 98, 100)
            button("Stop & Revoke", #selector(stop), 388, 98, 142, destructive: true).isEnabled = !busy
        } else {
            button("Stop Mobile Control…", #selector(toggleStop), 130, 98, 192, destructive: true).isEnabled = !busy
        }
        var y: CGFloat = 141
        if let pairing = control.pairing {
            // Keep the transient secret out of Canvas's shared glyph cache.
            let code = NSTextField(labelWithString: pairing.code)
            code.textColor = ink.native
            place(code, 0, y + 3, 320, 24)
            code.font = .monospacedSystemFont(ofSize: 16, weight: .semibold)
            countdown = label(Self.remaining(pairing.expiresAt), 374, y + 33, 156, 19)
            button(copied ? "Copied" : "Copy Code", #selector(copyCode), 322, y - 2, 100)
            button("Cancel Code", #selector(cancelCode), 422, y - 2, 108).isEnabled = true
            toggle("Include code in QR for automatic pairing", #selector(changeQR), includeCode, y + 31)
            label(includeCode ? "Anyone who scans can pair. The URL may appear in scanner history."
                              : "Keep this code private. Switching apps or closing this sheet cancels it.",
                  0, y + 55, 530, 32, includeCode ? MetalColor.warn.native : muted.native)
            y += 89
        } else if control.cancellationPending {
            label(busy ? "Cancelling pairing code…" : "Cancellation unconfirmed. The code may still work.",
                  0, y + 2, 340, 34, MetalColor.warn.native)
            button("Retry Cancellation", #selector(cancelCode), 345, y, 185).isEnabled = !busy
            y += 40
        } else {
            label("Renewal window", 0, y + 6, 118, 19, ink.native, bold: true)
            let picker = MetalPicker()
            picker.addItems(withTitles: MobileSessionDuration.allCases.map(\.renewalLabel))
            picker.selectItem(at: MobileSessionDuration.allCases.firstIndex(of: duration) ?? 0)
            picker.setAccessibilityLabel("Renewal window")
            picker.target = self
            picker.action = #selector(changeDuration)
            picker.isEnabled = enabled
            place(picker, 122, y, 142, 28)
            button("Pair a Phone", #selector(pair), 385, y, 145).role = .primary
            label("Each renewal resets this window. Access can continue until you revoke it.", 0, y + 32, 530, 20)
            y += 58
        }
        label("Paired devices (\(control.devices.count))", 0, y, 530, 19, ink.native, bold: true)
        y += 21
        if control.devices.isEmpty {
            label("No paired devices", 0, y, 530, 20)
        } else if let document = devices.documentView {
            place(devices, 0, y, 530, 380 - y)
            document.subviews = []
            document.frame.size = NSSize(width: 510, height: CGFloat(control.devices.count) * 46)
            for (index, device) in control.devices.enumerated() {
                let top = CGFloat(index * 46)
                let name = MetalField(labelWithString: reviewText(device.name))
                name.lineBreakMode = .byTruncatingMiddle
                name.frame = NSRect(x: 0, y: top, width: 168, height: 19)
                document.addSubview(name)
                let kind = device.isNative ? "iOS" : "Web"
                let identity = MetalField(labelWithString: "\(kind) · \(device.shortID)")
                identity.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
                identity.frame = NSRect(x: 170, y: top, width: 117, height: 19)
                document.addSubview(identity)
                if device.isNative {
                    let toggle = MetalButton(checkboxWithTitle: "Terminal", target: self, action: #selector(changeTerminal))
                    toggle.identifier = .init(device.id.uuidString)
                    toggle.state = device.allowsTerminal ? .on : .off
                    toggle.isEnabled = enabled
                    toggle.setAccessibilityLabel("Terminal access for device \(device.shortID)")
                    toggle.frame = NSRect(x: 298, y: top, width: 108, height: 20)
                    document.addSubview(toggle)
                }
                let times = MetalField(labelWithString: "Last seen \(device.lastSeen.formatted(.relative(presentation: .numeric))) · Expires \(device.expiresAt.formatted(.relative(presentation: .numeric)))")
                times.font = .systemFont(ofSize: 11)
                times.textColor = muted.native
                times.frame = NSRect(x: 0, y: top + 20, width: 407, height: 18)
                document.addSubview(times)
                let revoke = MetalButton(title: "Revoke", target: self, action: #selector(revoke))
                revoke.role = .destructive
                revoke.hasDestructiveAction = true
                revoke.identifier = .init(device.id.uuidString)
                revoke.setAccessibilityLabel("Revoke access for device \(device.shortID)")
                revoke.isEnabled = enabled
                revoke.frame = NSRect(x: 410, y: top + 4, width: 100, height: 29)
                document.addSubview(revoke)
            }
        }
        label("Mobile access can stay on while Conductor runs in the background. Stop mobile control to revoke all sessions.", 0, 386, 530, 35)
    }

    @objc private func toggleStop() { confirmingStop.toggle(); render() }
    @objc private func stop() { confirmingStop = false; Task { await control.stop() } }
    @objc private func changeDuration(_ sender: NSPopUpButton) {
        duration = MobileSessionDuration.allCases[sender.indexOfSelectedItem]
    }
    @objc private func pair() { control.beginPairing(duration: duration) }
    @objc private func cancelCode() { control.cancelPairing() }
    @objc private func copyCode(_ sender: NSButton) {
        guard sender.superview === self, let pairing = control.pairing, pairing.expiresAt == displayedExpiry else { return }
        copied = control.copyPairing(pairing, to: .shared)
        render()
    }
    @objc private func changeQR(_ sender: NSButton) {
        includeCode = sender.state == .on
        qrImage = nil
        render()
    }
    @objc private func changeTerminal(_ sender: NSButton) {
        let enable = sender.state == .on
        // A grant is reflected only after confirmation and a fresh service response.
        sender.state = enable ? .off : .on
        guard enabled, let window,
              let device = control.devices.first(where: { $0.id.uuidString == sender.identifier?.rawValue }),
              device.isNative else { return }
        guard enable else { control.disableTerminal(device.id); return }
        guard let request = TerminalGrant(device), terminalDialog == nil, !dismissing,
              let parent = window.sheetParent, window.attachedSheet == nil else { return }
        let confirmation = Dialog("Allow full shell access for device \(request.shortID)?",
                                  icon: "exclamationmark.triangle", width: 530)
        confirmation.label(MobileDevice.terminalWarning)
        terminalDialog = confirmation
        confirmation.present(["Allow Terminal"], cautious: true, parent: window) { [weak self, weak window, weak parent] choice in
            guard let self else { return }
            terminalDialog = nil
            if dismissing { control.dismissSheet?(); return }
            guard choice == 0, let parent, let window, self.window === window,
                  window.sheetParent === parent, parent.attachedSheet === window else { return }
            control.allowTerminal(request)
        }
    }

    @objc private func revoke(_ sender: NSButton) {
        guard let id = sender.identifier.flatMap({ UUID(uuidString: $0.rawValue) }) else { return }
        control.revoke(id)
    }
}

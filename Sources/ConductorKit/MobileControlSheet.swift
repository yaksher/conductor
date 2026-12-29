import AppKit
import ConductorCore
import CoreImage.CIFilterBuiltins
import SwiftUI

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

struct MobileControlSheet: View {
    let mobile: MacMobileControl
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var port = "8787"
    @State private var direct = false
    @State private var duration = MobileSessionDuration.sevenDays
    @State private var consent = MobileConsent()

    @State private var includeCode = false
    @State private var copied = false
    @State private var terminalRequest: TerminalGrant?

    static func qrAddress(origin: String, code: String?) -> String {
        guard let code else { return origin }
        let compact = code.replacingOccurrences(of: "-", with: "")
        guard compact.utf8.count == 26, compact.utf8.allSatisfy({ "0123456789ABCDEFGHJKMNPQRSTVWXYZ".utf8.contains($0) }) else { return origin }
        return origin + "/#code=" + compact
    }

    private var qrAddress: String {
        Self.qrAddress(origin: mobile.origin, code: includeCode ? mobile.pairing?.code : nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Mobile control").font(.system(size: 19, weight: .semibold))
                    Text("Conductor · Standard edition on this Mac").font(.callout).foregroundStyle(Color.mutedInk)
                }
                Spacer()
                Label(mobile.statusUnavailable ? "Unavailable" : mobile.running ? "On" : "Off", systemImage: "iphone")
                    .foregroundStyle(mobile.statusUnavailable ? Color.warn : mobile.running ? Color.success : Color.mutedInk)
            }
            Line()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if mobile.running { sessions } else { setup }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(3)
                .disabled(mobile.busy || mobile.statusUnavailable)
            }
            if mobile.cancellationPending {
                HStack {
                    Text(mobile.busy ? "Cancelling pairing code…" : "Cancellation unconfirmed. The code may still work.")
                        .font(.callout).foregroundStyle(Color.warn)
                    Spacer()
                    Button("Retry Cancellation") { mobile.cancelPairing() }
                        .disabled(mobile.busy)
                }
            }
            if let warning = mobile.warning {
                Label(warning.message, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(Color.warn).fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            if let error = mobile.error {
                Text(error).font(.callout).foregroundStyle(Color.trouble).lineLimit(3).textSelection(.enabled)
            }
            Line()
            HStack(spacing: 10) {
                if mobile.running {
                    Button("Stop Mobile Control", role: .destructive) {
                        Task { await mobile.stop() }
                    }.foregroundStyle(Color.trouble)
                } else if mobile.starting {
                    ProgressView().controlSize(.small)
                    Text("Starting…")
                }
                Spacer()
                Button(mobile.running ? "Done" : "Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction).buttonStyle(FilledStyle(prominent: false))
                if !mobile.running {
                    Button(direct ? "Choose Identity & Start…" : "Start Mobile Control") {
                        Task {
                            await mobile.start(address: address, proxyPort: direct ? nil : port, consent: consent)
                            consent = MobileConsent()
                        }
                    }
                    .buttonStyle(FilledStyle()).disabled(mobile.warning == .pending || mobile.cancellationPending || !consent.allProjects || address.clean.isEmpty || mobile.statusUnavailable)
                }
            }.disabled(mobile.starting || mobile.busy)
        }
        .padding(24).frame(width: 570, height: 526).background(Color.canvas)
        .interactiveDismissDisabled(mobile.starting)
        .task { await mobile.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in
            mobile.cancelPairing()
        }
        .onChange(of: mobile.pairing?.code) {
            includeCode = false
            copied = false
        }
        .onDisappear { mobile.cancelPairing() }
        .alert(item: $terminalRequest) { request in
            Alert(
                title: Text("Allow full shell access for device \(request.shortID)?"),
                message: Text(MobileDevice.terminalWarning),
                primaryButton: .destructive(Text("Allow Terminal")) { mobile.allowTerminal(request) },
                secondaryButton: .cancel()
            )
        }
    }

    private var setup: some View {
        Group {
            Text("Paired phones can read chats and board posts, send instructions, change tickets, and start or interrupt work using your Mac’s account and permissions.")
            Picker("Connection", selection: $direct) {
                Text("HTTPS proxy").tag(false)
                Text("Direct TLS").tag(true)
            }.pickerStyle(.segmented).labelsHidden()
            HStack(alignment: .top) {
                Labeled("HTTPS address on the phone") {
                    TextField("HTTPS address", text: $address, prompt: Text(verbatim: "https://mac.example.ts.net"))
                }
                if !direct {
                    Labeled("Local port") { TextField("8787", text: $port) }.frame(width: 92)
                }
            }
            if direct {
                Text("Listens on all interfaces at the address’s port (443 by default). Restrict access with a firewall. Choose a Keychain identity whose certificate matches the name or IP and is trusted by your phone.")
                    .foregroundStyle(Color.warn)
            } else {
                Text("Use Tailscale Serve or another trusted HTTPS proxy on this Mac. Forward the entire site to 127.0.0.1 on the local port. Preserve Host and set X-Forwarded-Proto to https.")
                    .foregroundStyle(Color.mutedInk)
            }
            VStack(alignment: .leading, spacing: 5) {
                Toggle("Allow paired phones to control all current and future projects hosted by this Standard installation, including hidden and background projects.", isOn: $consent.allProjects)
                Toggle("Also allow paired phones to approve commands on this Mac", isOn: $consent.approvals)
                    .padding(.top, 6)
                Text("Every paired phone could authorize commands on this Mac. Keep this off to review commands here.")
                    .foregroundStyle(consent.approvals ? Color.warn : Color.mutedInk).font(.callout)
            }
            Text("This controls the Standard edition only. Use a different port and HTTPS hostname for Metal. Terminal access is off by default and requires separate permission for each paired iOS device.")
                .font(.callout).foregroundStyle(Color.mutedInk)
        }.fixedSize(horizontal: false, vertical: true).disabled(mobile.starting)
    }

    private func deviceRow(_ device: MobileDevice) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(verbatim: device.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text(verbatim: (device.isNative ? "iOS · " : "Web · ") + device.shortID)
                    .font(.callout.monospaced()).fixedSize()
                Button("Revoke") { mobile.revoke(device.id) }
                    .accessibilityLabel("Revoke access for device \(device.shortID)")
            }
            Text("Last seen \(device.lastSeen, style: .relative) ago · Expires \(device.expiresAt, style: .relative) from now")
                .font(.caption).foregroundStyle(Color.mutedInk)
            if device.isNative {
                Toggle("Terminal", isOn: Binding(
                    get: { device.allowsTerminal },
                    set: { enabled in
                        if enabled { terminalRequest = TerminalGrant(device) }
                        else { mobile.disableTerminal(device.id) }
                    }
                ))
                .toggleStyle(.switch).controlSize(.small)
                .accessibilityLabel("Terminal access for device \(device.shortID)")
                if device.allowsTerminal {
                    Text("Full shell access as your Mac user. Turning this off closes the remote terminal.")
                        .font(.callout).foregroundStyle(Color.warn)
                }
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder private var sessions: some View {
        Text("Each paired phone can control all current and future projects hosted by this Standard installation, including hidden and background projects.")
            .fixedSize(horizontal: false, vertical: true)
        HStack(spacing: 16) {
            MobileAddressQR(origin: qrAddress).id(qrAddress).privacySensitive()
            VStack(alignment: .leading, spacing: 5) {
                Text("Open on your phone").fontWeight(.semibold)
                Text(verbatim: mobile.origin).textSelection(.enabled).foregroundStyle(Color.brand)
                if let port = mobile.localPort {
                    Text(verbatim: "Proxy target · http://127.0.0.1:\(port)")
                } else {
                    Text("Direct TLS · All interfaces").foregroundStyle(Color.warn)
                }
                Text(mobile.allowsApprovals ? "Phone command approvals enabled" : "Review commands on this Mac")
                    .foregroundStyle(mobile.allowsApprovals ? Color.warn : Color.mutedInk)
            }
        }.font(.callout)
        VStack(alignment: .leading, spacing: 8) {
            if let pairing = mobile.pairing {
                HStack {
                    Text(verbatim: pairing.code).monospaced().font(.title3.weight(.semibold))
                        .privacySensitive().textSelection(.disabled).accessibilityHidden(true)
                    Spacer()
                    Button(copied ? "Copied" : "Copy Code") {
                        copied = mobile.copyPairing(pairing, to: .shared)
                    }
                    .accessibilityLabel(copied ? "Pairing code copied" : "Copy pairing code")
                    .accessibilityHint("The private clipboard copy clears after two minutes.")
                }
                Toggle("Include code in QR for automatic pairing", isOn: $includeCode)
                if includeCode {
                    Text("Anyone who scans can pair. Your browser or scanner may save the code in its history.")
                        .foregroundStyle(Color.warn).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Text("Single use · Expires in \(pairing.expiresAt, style: .timer)").monospacedDigit()
                    Spacer()
                    Button("Cancel Code") { mobile.cancelPairing() }
                }
                Text("Keep this code private. Switching apps or closing this sheet requests cancellation.")
            } else if !mobile.cancellationPending {
                HStack {
                    Picker("Renewal window", selection: $duration) {
                        ForEach(MobileSessionDuration.allCases, id: \.self) { window in
                            Text(window.renewalLabel).tag(window)
                        }
                    }.fixedSize()
                    Spacer()
                    Button("Pair a Phone") { mobile.beginPairing(duration: duration) }
                }
                Text("Each renewal resets this window. Access can continue until you revoke it.")
            }
        }
        .font(.callout).padding(12).background(Color.tintPanel, in: RoundedRectangle(cornerRadius: 10))
        VStack(alignment: .leading, spacing: 8) {
            GroupHeading("Paired devices (\(mobile.devices.count))")
            if mobile.devices.isEmpty {
                Text("No paired devices").foregroundStyle(Color.mutedInk)
            }
            ForEach(mobile.devices, id: \.id) { device in
                deviceRow(device)
            }
        }
        Text("Mobile access can stay on while Conductor runs in the background. Stop mobile control to revoke all devices and codes. Restart to change approval permissions.")
            .font(.callout).foregroundStyle(Color.mutedInk)
    }
}

private struct MobileAddressQR: View {
    let origin: String
    @State private var image: CGImage?
    var body: some View {
        ZStack {
            if let image {
                Image(decorative: image, scale: 1).interpolation(.none).resizable()
                    .frame(width: 96, height: 96)
            }
        }
        .frame(width: 124, height: 124)
        .background(Color.white)
        .task(id: origin) {
            let filter = CIFilter.qrCodeGenerator()
            filter.message = Data(origin.utf8)
            if let output = filter.outputImage {
                image = CIContext().createCGImage(output, from: output.extent)
            }
        }
    }
}

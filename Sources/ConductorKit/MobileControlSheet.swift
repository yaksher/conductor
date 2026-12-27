import AppKit
import ConductorCore
import CoreImage.CIFilterBuiltins
import SwiftUI

struct MobileControlSheet: View {
    let project: ProjectWindow
    private var mobile: ProjectMobileControl { project.mobile }
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var port = "8787"
    @State private var direct = false
    @State private var duration = MobileSessionDuration.twelveHours
    @State private var approvals = false

    @State private var includeCode = false
    @State private var copied = false

    private var qrAddress: String {
        guard includeCode, let pairing = mobile.pairing else { return mobile.origin }
        return mobile.origin + "/?code=" + pairing.code.replacingOccurrences(of: "-", with: "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Mobile control").font(.system(size: 19, weight: .semibold))
                    Text(project.location.root.path).font(.callout).foregroundStyle(Color.mutedInk)
                        .lineLimit(1).truncationMode(.middle)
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
                            await mobile.start(address: address, proxyPort: direct ? nil : port, approvals: approvals)
                            approvals = false
                        }
                    }
                    .buttonStyle(FilledStyle()).disabled(address.clean.isEmpty || mobile.statusUnavailable)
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
    }

    private var setup: some View {
        Group {
            Text("Pair a trusted phone to read project chats, tickets and board posts. It can send instructions, steer agents and interrupt work using your Mac’s account and permissions.")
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
                Toggle("Allow command approvals from paired phones", isOn: $approvals)
                Text("Every paired phone could authorize commands on this Mac. Keep this off to review commands here.")
                    .foregroundStyle(approvals ? Color.warn : Color.mutedInk).font(.callout)
            }
        }.fixedSize(horizontal: false, vertical: true).disabled(mobile.starting)
    }

    @ViewBuilder private var sessions: some View {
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
                        .privacySensitive().textSelection(.enabled)
                    Spacer()
                    Button(copied ? "Copied" : "Copy Code") {
                        copied = PrivateClipboard.shared.copy(pairing.code)
                    }
                }
                Toggle("Include code in QR for automatic pairing", isOn: $includeCode)
                if includeCode {
                    Text("Anyone who scans can pair. The URL may appear in proxy logs or scanner history.")
                        .foregroundStyle(Color.warn).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Text("Single use · Expires in \(pairing.expiresAt, style: .timer)").monospacedDigit()
                    Spacer()
                    Button("Cancel Code") { mobile.cancelPairing() }
                }
                Text("Keep this code private. Switching apps or closing this sheet cancels it.")
            } else {
                HStack {
                    Picker("Session length", selection: $duration) {
                        Text("12 hours").tag(MobileSessionDuration.twelveHours)
                        Text("1 day").tag(MobileSessionDuration.oneDay)
                        Text("3 days").tag(MobileSessionDuration.threeDays)
                        Text("7 days").tag(MobileSessionDuration.sevenDays)
                    }.fixedSize()
                    Spacer()
                    Button("Pair a Phone") { mobile.beginPairing(duration: duration) }
                }
                Text("The phone can renew for the same duration before expiry.")
            }
        }
        .font(.callout).padding(12).background(Color.tintPanel, in: RoundedRectangle(cornerRadius: 10))
        VStack(alignment: .leading, spacing: 8) {
            GroupHeading("Paired devices (\(mobile.devices.count))")
            if mobile.devices.isEmpty {
                Text("No paired devices").foregroundStyle(Color.mutedInk)
            }
            ForEach(mobile.devices, id: \.id) { device in
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: device.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                        Text("Last seen \(device.lastSeen, style: .relative) ago · Expires \(device.expiresAt, style: .relative) from now")
                            .font(.caption).foregroundStyle(Color.mutedInk)
                    }
                    Spacer()
                    Button("Revoke") { mobile.revoke(device.id) }
                        .accessibilityLabel("Revoke access for \(device.name)")
                }
            }
        }
        Text("Mobile access can stay on while Conductor runs in the background. Stop mobile control to revoke all sessions.")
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

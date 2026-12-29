import SwiftUI

struct PairingView: View {
    let onPair: @MainActor (URL, String, String) async throws -> Void
    @State private var input = PairingInput(name: UIDevice.current.userInterfaceIdiom == .pad ? "My iPad" : "My iPhone")
    @State private var scanProblem: String?
    @State private var scanning = false
    @State private var pending: PairingInput.Confirmation?
    @State private var approved: PairingInput.Confirmation?
    @State private var busy = false
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: 14) {
                        Image(systemName: "macbook.and.iphone")
                            .font(.system(size: 48)).foregroundStyle(.tint).accessibilityHidden(true)
                        Text("In Conductor on your Mac, open Mobile Control and choose Pair a Phone.")
                            .multilineTextAlignment(.center)
                        Button { scanning = true } label: {
                            Label("Scan QR Code", systemImage: "qrcode.viewfinder")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                    }.padding(.vertical, 8)
                }
                Section {
                    TextField("HTTPS address", text: Binding(get: { input.address }, set: {
                        if $0 != input.address { input.code = "" }
                        input.address = $0
                    }))
                    .keyboardType(.URL).textInputAutocapitalization(.never)
                    .autocorrectionDisabled().accessibilityLabel("Mac HTTPS address")
                    SecureField("Pairing code", text: $input.code)
                        .textContentType(.oneTimeCode).keyboardType(.asciiCapable)
                        .textInputAutocapitalization(.characters).autocorrectionDisabled()
                        .privacySensitive()
                } header: {
                    Text("Mac details")
                } footer: {
                    Text("You can also enter both fields manually. Each code works once and expires in five minutes.")
                }
                Section("Device name on Mac") {
                    TextField("Device name", text: $input.name).accessibilityLabel("Device name")
                }
                Section {
                    Button {
                        do { pending = try input.confirmation() }
                        catch { show(error) }
                    } label: {
                        if busy {
                            ProgressView("Connecting…")
                        } else {
                            Text("Review Connection").frame(maxWidth: .infinity)
                        }
                    }
                }
            }
            .disabled(busy)
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Connect to Mac")
            .sheet(isPresented: $scanning, onDismiss: {
                problem = scanProblem
                scanProblem = nil
            }) {
                QRScanner { value in
                    do { try input.scan(value) }
                    catch { scanProblem = "Scan the QR code in Mobile Control or enter the details manually." }
                }
            }
            .sheet(item: $pending, onDismiss: {
                if let request = approved {
                    approved = nil
                    pair(request)
                }
            }) { request in
                NavigationStack {
                    Form {
                        Section("Check this address against your Mac") {
                            Text(verbatim: request.origin.absoluteString).font(.body.monospaced())
                            LabeledContent("Device", value: request.name)
                        }
                        Section("Project access") {
                            Text("This device will be able to read chats and control all projects hosted by this edition of Conductor, including background and future projects.")
                            Text("Terminal access is separate and off by default. Enabling it for this device on the Mac gives full shell access as the Mac user.")
                            Text("Only pair with a Mac you trust. You can revoke access in Mobile Control.")
                                .foregroundStyle(.secondary)
                        }
                        Button("Pair Device") {
                            approved = request
                            pending = nil
                        }
                    }
                    .navigationTitle("Trust this Mac?")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { pending = nil }
                        }
                    }
                }
            }
            .alert("Couldn’t pair device", isPresented: Binding(get: { problem != nil }, set: {
                if !$0 { problem = nil }
            })) { Button("OK") {} } message: { Text(problem ?? "") }
        }
    }

    private func pair(_ request: PairingInput.Confirmation) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                try await onPair(request.origin, request.code, request.name)
                input.code = ""
            } catch {
                show(error)
            }
        }
    }

    private func show(_ error: Error) {
        if let invalid = error as? PairingInput.Invalid {
            problem = invalid.message
        } else if let failure = error as? PhoneClientError {
            switch failure {
            case .unauthorized:
                input.code = ""
                problem = "The code may have expired or already been used. Request a new code on your Mac."
            case .offline:
                problem = "Check your network or VPN and make sure Mobile Control is running on your Mac. Then try again."
            default:
                problem = failure.localizedDescription
            }
        } else {
            problem = "Check the Mac address and try again with a fresh pairing code."
        }
    }
}

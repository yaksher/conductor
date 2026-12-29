import SwiftUI

struct ConnectionView: View {
    let origin: URL
    let deviceName: String
    let expiresAt: Date
    let isOffline: Bool
    let onRetry: @MainActor () -> Void
    let onDisconnect: @MainActor () -> Void
    let onRevoke: @MainActor () async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var disconnecting = false
    @State private var revoking = false
    @State private var busy = false
    @State private var failed = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Mac") {
                    Text(verbatim: origin.absoluteString).font(.body.monospaced())
                    LabeledContent("Device", value: deviceName)
                    if isOffline {
                        Label("Offline", systemImage: "wifi.slash")
                        Text("Check your network or VPN and make sure Mobile Control is running on your Mac.")
                            .foregroundStyle(.secondary)
                        Button("Retry Connection", action: onRetry)
                    }
                }
                Section {
                    LabeledContent("Access expires", value: expiresAt.formatted(date: .abbreviated, time: .shortened))
                    Text("This device can access all current and future projects hosted by this Mac.")
                } header: {
                    Label("Security", systemImage: "lock.shield")
                } footer: {
                    Text("Access renews automatically while connected. If it expires, pair again using a new code.")
                }
                Section {
                    Button("Disconnect on This Device", role: .destructive) { disconnecting = true }
                        .alert("Disconnect on this device?", isPresented: $disconnecting) {
                            Button("Disconnect", role: .destructive) {
                                dismiss()
                                onDisconnect()
                            }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("This removes local access. The session stays on your Mac until you revoke it there or it expires.")
                        }
                    Button("Revoke Access on Mac", role: .destructive) { revoking = true }
                        .alert("Revoke this device’s access?", isPresented: $revoking) {
                            Button("Revoke Access", role: .destructive) { revoke() }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("This ends the session on your Mac and removes local access. Pair again to reconnect.")
                        }
                    if busy { ProgressView("Revoking access…") }
                } footer: {
                    Text("You can also revoke this device from Mobile Control on your Mac.")
                }
            }
            .disabled(busy)
            .navigationTitle("Connection")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.disabled(busy)
                }
            }
            .alert("Couldn’t confirm revocation", isPresented: $failed) {
                Button("OK") {}
            } message: {
                Text("Reconnect and try again, or revoke this device directly on your Mac.")
            }
        }
        .interactiveDismissDisabled(busy)
    }

    private func revoke() {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                try await onRevoke()
                dismiss()
            } catch {
                failed = true
            }
        }
    }
}

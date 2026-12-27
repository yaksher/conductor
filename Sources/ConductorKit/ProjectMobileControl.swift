import AppKit
import ConductorCore
import Observation
import SecurityInterface

/// Only the management service owns the listener and paired sessions. A window
/// keeps a status view and, briefly, the code it requested for the pairing sheet.
@MainActor @Observable
final class ProjectMobileControl {
    private let client: MobileClient
    private var status: MobileStatus?
    private var operationError: String?
    private var statusError: String?
    @ObservationIgnored private var monitor: Task<Void, Never>?
    @ObservationIgnored private var operation: Task<Void, Never>?
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var requestingCode = false
    @ObservationIgnored private var cancellationPending = false
    @ObservationIgnored private var detached = false
    private(set) var starting = false
    private(set) var busy = false
    private(set) var pairing: MobilePairing?
    var error: String? { operationError ?? statusError }
    var statusUnavailable: Bool { statusError != nil }
    var readyToDetach: Bool { !busy && !starting && pairing == nil && !cancellationPending }
    var running: Bool { status?.running == true }
    var origin: String { status?.origin ?? "" }
    var localPort: UInt16? { status?.localPort }
    var allowsApprovals: Bool { status?.allowsApprovals == true }
    var devices: [MobileDevice] { status?.devices ?? [] }

    init(client: MobileClient) {
        self.client = client
    }

    deinit { monitor?.cancel() }

    func start(address: String, proxyPort: String?, approvals: Bool) async {
        guard !running, !busy, !starting, !detached else { return }
        starting = true
        operationError = nil
        defer { starting = false }
        do {
            let origin = try MobileClient.normalizedOrigin(address.trimmingCharacters(in: .whitespacesAndNewlines))
            let port: UInt16
            let identity: SecIdentity?
            if let proxyPort {
                guard let number = UInt16(proxyPort), number > 0 else {
                    throw ConductorError("Enter a local port between 1 and 65535.")
                }
                port = number
                identity = nil
            } else {
                guard let url = URL(string: origin), let host = url.host(percentEncoded: false),
                      let number = UInt16(exactly: url.port ?? 443), number > 0 else {
                    throw ConductorError("Enter an HTTPS address with a valid port.")
                }
                port = number
                guard let selected = try Self.chooseIdentity(host: host) else { return }
                identity = selected
            }
            await perform { [self] in
                status = try await client.start(origin: origin, port: port, identity: identity, approvals: approvals)
            }.value
        } catch {
            operationError = error.localizedDescription
        }
    }

    func stop() async {
        guard !busy, !detached else { return }
        pairing = nil
        await perform { [self] in
            try await client.stop()
            status = nil
            cancellationPending = false
        }.value
    }

    @discardableResult
    func beginPairing(duration: MobileSessionDuration = .twelveHours) -> Task<Void, Never>? {
        guard running, !busy, !detached else { return nil }
        requestingCode = true
        return perform { [self] in
            defer { requestingCode = false }
            let code = try await client.issuePairing(duration: duration)
            if requestingCode { pairing = code }
        }
    }

    func cancelPairing() {
        guard pairing != nil || requestingCode || (cancellationPending && !busy) else { return }
        // Hide immediately and order revocation after any in-flight issuance.
        requestingCode = false
        pairing = nil
        cancellationPending = true
        perform { [self] in
            try await client.cancelPairing()
            cancellationPending = false
        }
    }

    func revoke(_ id: UUID) {
        guard !busy, !detached else { return }
        perform { [client] in try await client.revoke(id) }
    }

    func detach() {
        detached = true
        monitor?.cancel()
    }

    @discardableResult
    private func perform(_ action: @escaping @MainActor () async throws -> Void) -> Task<Void, Never> {
        let previous = operation
        revision &+= 1
        let version = revision
        busy = true
        operationError = nil
        let task = Task {
            await previous?.value
            do { try await action() }
            catch { operationError = error.localizedDescription }
            guard revision == version else { return }
            operation = nil
            busy = false
            await refresh()
        }
        operation = task
        return task
    }

    func refresh() async {
        guard !busy, !detached else { return }
        revision &+= 1
        let version = revision
        do {
            let updated = try await client.status()
            guard version == revision, !detached else { return }
            if running, !updated.running, operationError == nil {
                operationError = "The mobile listener stopped. Check the project connection and start mobile control again."
            }
            status = updated
            statusError = nil
            if updated.pairingExpiresAt != pairing?.expiresAt { pairing = nil }
            if updated.pairingExpiresAt == nil { cancellationPending = false }
        } catch {
            guard version == revision, !detached else { return }
            statusError = error.localizedDescription
        }
        // A transport failure does not prove that the listener has stopped.
        if !running && !statusUnavailable {
            monitor?.cancel()
            monitor = nil
        } else if monitor == nil {
            monitor = Task { [weak self] in
                while !Task.isCancelled, self != nil {
                    try? await Task.sleep(for: .seconds(self?.statusUnavailable == true ? 5 : 1))
                    guard !Task.isCancelled else { return }
                    await self?.refresh()
                }
            }
        }
    }

    /// Read identity references only on explicit direct-TLS startup. Never export a private key.
    private static func chooseIdentity(host: String) throws -> SecIdentity? {
        let query: [CFString: Any] = [kSecClass: kSecClassIdentity, kSecReturnRef: true,
                                      kSecMatchLimit: kSecMatchLimitAll]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let identities = result as? [SecIdentity], !identities.isEmpty,
              let panel = SFChooseIdentityPanel.shared() else {
            throw ConductorError("Add a server certificate and its private key to Keychain, or use an HTTPS proxy.")
        }
        panel.setPolicies(SecPolicyCreateSSL(true, host as CFString))
        guard panel.runModal(forIdentities: identities, message: "Choose the TLS server identity for \(host).")
                == NSApplication.ModalResponse.OK.rawValue else { return nil }
        return panel.identity()?.takeUnretainedValue()
    }
}

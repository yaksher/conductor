import AppKit
import ConductorCore
import Observation
import SecurityInterface

@MainActor
protocol MacMobileService {
    func status() async throws -> MobileStatus
    func start(origin: String, port: UInt16, identity: SecIdentity?, approvals: Bool) async throws -> MobileStatus
    func issuePairing(duration: MobileSessionDuration) async throws -> MobilePairing
    func cancelPairing() async throws
    func revoke(_ id: UUID) async throws
    func setTerminal(_ enabled: Bool, for deviceID: UUID) async throws
    func stop() async throws
}

extension MobileClient: MacMobileService {}

struct MobileConsent {
    var allProjects = false
    var approvals = false
}

extension MobileDevice {
    var shortID: String { String(id.uuidString.prefix(8)) }
}

/// The confirmation follows the pairing, never its editable display name or list position.
struct TerminalGrant: Identifiable {
    let id: UUID
    let pairedAt: Date
    let shortID: String

    init?(_ device: MobileDevice) {
        guard device.isNative, !device.allowsTerminal else { return nil }
        id = device.id
        pairedAt = device.pairedAt
        shortID = device.shortID
    }

    func isCurrent(in devices: [MobileDevice], now: Date = .now) -> Bool {
        devices.contains {
            $0.id == id && $0.pairedAt == pairedAt && $0.isNative && !$0.allowsTerminal && $0.expiresAt > now
        }
    }
}

/// Only the management service owns the listener and paired sessions. The app
/// keeps a status view and, briefly, the code it requested for the pairing sheet.
@MainActor @Observable
final class MacMobileControl {
    private let client: any MacMobileService
    private let now: () -> Date
    @ObservationIgnored private var expiry: Task<Void, Never>?
    @ObservationIgnored private var issued: MobilePairing?
    private var status: MobileStatus?
    private var operationError: String?
    private var statusError: String?
    @ObservationIgnored private var monitor: Task<Void, Never>?
    @ObservationIgnored private var operation: Task<Void, Never>?
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var requestingCode = false
    private(set) var cancellationPending = false
    @ObservationIgnored private var detached = false
    private(set) var starting = false
    private(set) var busy = false
    private(set) var pairing: MobilePairing?
    var error: String? { operationError ?? statusError }
    var warning: MobileStatus.ShutdownWarning? { status?.warning }
    var statusUnavailable: Bool { statusError != nil }
    var readyToDetach: Bool { !busy && !starting && pairing == nil && !cancellationPending }
    var running: Bool { status?.running == true }
    var origin: String { status?.origin ?? "" }
    var localPort: UInt16? { status?.localPort }
    var allowsApprovals: Bool { status?.allowsApprovals == true }
    var devices: [MobileDevice] { status?.devices ?? [] }

    init(client: any MacMobileService, now: @escaping () -> Date = Date.init) {
        self.now = now
        self.client = client
    }

    deinit { monitor?.cancel(); expiry?.cancel() }

    func start(address: String, proxyPort: String?, consent: MobileConsent) async {
        guard consent.allProjects, !running, warning != .pending, !statusUnavailable, !cancellationPending, !busy, !starting, !detached else { return }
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
                status = try await client.start(origin: origin, port: port, identity: identity, approvals: consent.approvals)
            }.value
        } catch {
            operationError = error.localizedDescription
        }
    }

    func stop() async {
        guard !detached, !busy || requestingCode || issued != nil else { return }
        hideCode()
        await perform { [self] in
            do {
                try await client.stop()
                status = nil
            } catch {
                // A failed stop may leave the listener and its challenge active.
                if cancellationPending { try await client.cancelPairing() }
                throw error
            }
        }.value
    }

    @discardableResult
    func beginPairing(duration: MobileSessionDuration = .sevenDays) -> Task<Void, Never>? {
        guard running, !busy, !starting, !statusUnavailable, !cancellationPending,
              pairing == nil, !detached else { return nil }
        requestingCode = true
        return perform { [self] in
            guard requestingCode else { return }
            defer { requestingCode = false }
            do {
                let code = try await client.issuePairing(duration: duration)
                // Only publish after a fresh status confirms the same challenge.
                if requestingCode { issued = code }
            } catch {
                // The service may have issued the code before its reply was lost.
                if requestingCode {
                    hideCode()
                    try await client.cancelPairing()
                }
                throw error
            }
        }
    }

    func copyPairing(_ displayed: MobilePairing, to clipboard: PrivateClipboard) -> Bool {
        guard !detached, !statusUnavailable, !cancellationPending, let pairing,
              displayed.code == pairing.code, displayed.expiresAt == pairing.expiresAt,
              pairing.expiresAt > now() else { return false }
        return clipboard.copy(pairing.code)
    }

    private func hideCode() {
        if pairing != nil || requestingCode || issued != nil { cancellationPending = true }
        requestingCode = false
        issued = nil
        pairing = nil
        expiry?.cancel()
        expiry = nil
    }

    func cancelPairing() {
        guard !detached, pairing != nil || issued != nil || requestingCode || (cancellationPending && !busy) else { return }
        hideCode()
        perform { [client] in try await client.cancelPairing() }
    }

    private func show(_ code: MobilePairing) {
        issued = nil
        pairing = code
        expiry = Task { [weak self, deadline = code.expiresAt, now] in
            while !Task.isCancelled {
                let remaining = deadline.timeIntervalSince(now())
                guard remaining > 0 else { break }
                do { try await Task.sleep(for: .seconds(remaining)) }
                catch { return }
            }
            guard !Task.isCancelled, self?.pairing?.expiresAt == deadline else { return }
            self?.cancelPairing()
        }
    }

    func revoke(_ id: UUID) {
        guard !busy, !detached else { return }
        perform { [client] in try await client.revoke(id) }
    }

    func allowTerminal(_ request: TerminalGrant) {
        guard !busy, !detached else { return }
        perform { [self] in
            let fresh: MobileStatus
            do { fresh = try await client.status() }
            catch {
                markStatusUnavailable()
                throw error
            }
            guard !detached, fresh.running, request.isCurrent(in: fresh.devices) else {
                throw ConductorError("The pairing changed. Check the device ID and try again.")
            }
            try await client.setTerminal(true, for: request.id)
        }
    }

    func disableTerminal(_ id: UUID) {
        guard !busy, !detached else { return }
        perform { [client] in try await client.setTerminal(false, for: id) }
    }

    func detach() {
        cancelPairing()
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
            catch { if revision == version { operationError = error.localizedDescription } }
            guard revision == version else { return }
            // Serialize writes, but never queue cancellation behind a stalled status read.
            operation = nil
            await refresh(version: version)
            guard revision == version else { return }
            busy = false
        }
        operation = task
        return task
    }

    func markStatusUnavailable() {
        if !busy { revision &+= 1 }
        statusError = "Couldn’t verify mobile access. Check the management service."
        cancelPairing()
        updateMonitor()
    }

    func refresh() async {
        guard !busy, !detached else { return }
        revision &+= 1
        await refresh(version: revision)
    }

    private func refresh(version: Int) async {
        guard !detached else { return }
        do {
            let updated = try await client.status()
            guard version == revision, !detached else { return }
            if let warning = updated.warning, operationError == warning.message { operationError = nil }
            if running, !updated.running, updated.warning == nil, operationError == nil {
                operationError = "The mobile listener stopped. Check the management service and start mobile control again."
            }
            status = updated
            statusError = nil
            // Acknowledging cancel/stop is insufficient if status still reports a code.
            if !updated.running || updated.pairingExpiresAt == nil {
                hideCode()
                cancellationPending = false
            } else if let code = issued ?? pairing, code.expiresAt == updated.pairingExpiresAt,
                      code.expiresAt > now(), !cancellationPending {
                if issued != nil { show(code) }
            } else if !cancellationPending {
                // Expired, replaced, or left behind by a previous GUI.
                hideCode()
                cancellationPending = true
                perform { [client] in try await client.cancelPairing() }
            }
        } catch {
            guard version == revision, !detached else { return }
            statusError = error.localizedDescription
            if pairing != nil || issued != nil { cancelPairing() }
        }
        updateMonitor()
    }

    private func updateMonitor() {
        // A transport failure does not prove that the listener has stopped.
        if !running && !statusUnavailable && warning != .pending {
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

import AppKit
import ConductorCore
import SecurityInterface

@MainActor
protocol MetalMobileService {
    func status() async throws -> MobileStatus
    func start(origin: String, port: UInt16, identity: SecIdentity?, approvals: Bool) async throws -> MobileStatus
    func issuePairing(duration: MobileSessionDuration) async throws -> MobilePairing
    func cancelPairing() async throws
    func revoke(_ id: UUID) async throws
    func setTerminal(_ enabled: Bool, for deviceID: UUID) async throws
    func stop() async throws
}

extension MobileClient: MetalMobileService {}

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
@MainActor
final class MetalMobileControl: NSObject {
    private let client: any MetalMobileService
    private let now: () -> Date
    private var expiry: Task<Void, Never>?
    var onUpdate: (() -> Void)?
    var onSheetUpdate: (() -> Void)?
    var dismissSheet: (() -> Void)?
    private func update() {
        onUpdate?()
        onSheetUpdate?()
    }
    private var status: MobileStatus?
    private var operationError: String?
    private var statusError: String?
    private var monitor: Task<Void, Never>?
    private var operation: Task<Void, Never>?
    private var revision = 0
    private var requestingCode = false
    private var issued: MobilePairing?
    private(set) var cancellationPending = false
    private var detached = false
    private(set) var starting = false
    private(set) var busy = false
    private(set) var pairing: MobilePairing?
    var error: String? { operationError ?? statusError }
    var warning: MobileStatus.ShutdownWarning? { status?.warning }
    var statusUnavailable: Bool { statusError != nil }
    var readyToDetach: Bool { !busy && !starting && issued == nil && pairing == nil && !cancellationPending }
    var running: Bool { status?.running == true }
    var origin: String { status?.origin ?? "" }
    var localPort: UInt16? { status?.localPort }
    var allowsApprovals: Bool { status?.allowsApprovals == true }
    var devices: [MobileDevice] { status?.devices ?? [] }

    init(client: any MetalMobileService, notifications: NotificationCenter = .default, now: @escaping () -> Date = Date.init) {
        self.now = now
        self.client = client
        super.init()
        notifications.addObserver(self, selector: #selector(resigning(_:)),
            name: NSApplication.willResignActiveNotification, object: nil)
    }

    deinit { monitor?.cancel(); expiry?.cancel() }

    func start(address: String, proxyPort: String?, consent: MobileConsent) async {
        guard consent.allProjects, !running, warning != .pending, !statusUnavailable, !cancellationPending, !busy, !starting, !detached else { return }
        starting = true
        operationError = nil
        update()
        defer { starting = false; update() }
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
        guard !busy, !starting, !detached else { return }
        hideCode()
        await perform { [self] in
            do {
                try await client.stop()
                status = nil
            } catch {
                if cancellationPending { try await client.cancelPairing() }
                throw error
            }
        }.value
    }

    @discardableResult
    func beginPairing(duration: MobileSessionDuration = .sevenDays) -> Task<Void, Never>? {
        guard running, !busy, !statusUnavailable, !starting, !cancellationPending, issued == nil, pairing == nil, !detached else { return nil }
        requestingCode = true
        return perform { [self] in
            guard requestingCode else { return }
            defer { requestingCode = false }
            do {
                let code = try await client.issuePairing(duration: duration)
                // Keep a late reply private until status confirms the challenge.
                if requestingCode { issued = code }
            } catch {
                // A lost reply may have left a valid challenge on the host.
                // If dismissal already queued cancellation, let that write run.
                if requestingCode {
                    hideCode()
                    try await client.cancelPairing()
                }
                throw error
            }
        }
    }

    @objc private func resigning(_ notification: Notification) { cancelPairing() }

    func copyPairing(_ displayed: MobilePairing, to clipboard: MetalPrivateClipboard) -> Bool {
        guard !detached, !statusUnavailable, !cancellationPending, let pairing,
              displayed.code == pairing.code, displayed.expiresAt == pairing.expiresAt,
              pairing.expiresAt > now() else { return false }
        return clipboard.copy(pairing.code)
    }

    private func hideCode() {
        if pairing != nil || issued != nil || requestingCode { cancellationPending = true }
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
        guard running, !busy, !starting, !statusUnavailable, !detached else { return }
        perform { [client] in try await client.revoke(id) }
    }

    func allowTerminal(_ request: TerminalGrant) {
        guard running, !busy, !starting, !statusUnavailable, !detached else { return }
        perform { [self] in
            let fresh = try await client.status()
            guard !detached, fresh.running, request.isCurrent(in: fresh.devices) else {
                throw ConductorError("The pairing changed. Check the device ID and try again.")
            }
            try await client.setTerminal(true, for: request.id)
        }
    }

    func disableTerminal(_ id: UUID) {
        guard running, !busy, !starting, !statusUnavailable, !detached else { return }
        perform { [client] in try await client.setTerminal(false, for: id) }
    }

    func prepareToDetach(timeout: Duration = .seconds(3)) async -> Bool {
        cancelPairing()
        let deadline = ContinuousClock.now + timeout
        while busy || starting {
            guard ContinuousClock.now < deadline else { return false }
            do { try await Task.sleep(for: .milliseconds(25)) }
            catch { return false }
        }
        return readyToDetach
    }

    func detach() {
        dismissSheet?()
        cancelPairing()
        onUpdate = nil
        onSheetUpdate = nil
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
            // Serialize writes, but allow cancellation to supersede a stalled status read.
            operation = nil
            await refresh(version: version)
            guard revision == version else { return }
            busy = false
            update()
        }
        operation = task
        update()
        return task
    }

    func refresh() async {
        guard !busy, !detached else { return }
        revision &+= 1
        await refresh(version: revision)
    }

    private func refresh(version: Int) async {
        guard !detached else { return }
        let previous = status
        let previousError = statusError
        let previousPairing = pairing?.expiresAt
        let pending = cancellationPending
        do {
            let updated = try await client.status()
            guard version == revision, !detached else { return }
            if let warning = updated.warning, operationError == warning.message { operationError = nil }
            if running, !updated.running, updated.warning == nil, operationError == nil {
                operationError = "The mobile listener stopped. Check the management service and start mobile control again."
            }
            status = updated
            statusError = nil
            // Only status can confirm that a cancelled challenge is gone.
            if !updated.running || updated.pairingExpiresAt == nil {
                hideCode()
                cancellationPending = false
            } else if let code = issued ?? pairing, code.expiresAt == updated.pairingExpiresAt,
                      code.expiresAt > now(), !cancellationPending {
                if issued != nil { show(code) }
            } else if !cancellationPending {
                // Cancel expired, replaced or orphaned challenges once. Further
                // polls wait for confirmation or an explicit retry.
                hideCode()
                cancellationPending = true
                perform { [client] in try await client.cancelPairing() }
            }
        } catch {
            guard version == revision, !detached else { return }
            statusError = error.localizedDescription
            if pairing != nil || issued != nil { cancelPairing() }
        }
        // Preserve focus, selections and scroll position during unchanged status polls.
        if !busy, previous?.warning != warning || previous?.running != status?.running || previous?.origin != status?.origin ||
            previous?.localPort != status?.localPort || previous?.allowsApprovals != status?.allowsApprovals ||
            previous?.devices != status?.devices || previousError != statusError ||
            previousPairing != pairing?.expiresAt || pending != cancellationPending {
            update()
        }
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

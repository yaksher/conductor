import AppKit
import ConductorCore
import Observation
import SecurityInterface

/// Each open project owns its listener. Nothing here is written to project settings or defaults.
@MainActor @Observable
final class ProjectMobileControl {
    private let engine: ProjectEngine
    private var scope: UUID?
    private var server: MobileServer?
    @ObservationIgnored private var monitor: Task<Void, Never>?
    private(set) var starting = false
    private(set) var running = false
    private(set) var origin = ""
    private(set) var localPort: UInt16?
    private(set) var allowsApprovals = false
    private(set) var devices: [MobileDevice] = []
    private(set) var pairing: MobilePairing?
    var error: String?

    init(engine: ProjectEngine) {
        self.engine = engine
    }

    func start(address: String, proxyPort: String?, approvals: Bool) async {
        guard server == nil else { return }
        let listener = MobileServer()
        server = listener
        starting = true
        error = nil
        defer { if server === listener { starting = false } }
        do {
            guard let scope = engine.mobileScopeID else {
                throw ConductorError("Mobile control is unavailable for this project.")
            }
            self.scope = scope
            let origin = try MobileServer.normalizedOrigin(address.trimmingCharacters(in: .whitespacesAndNewlines))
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
                guard let selected = try Self.chooseIdentity(host: host) else { stop(); return }
                identity = selected
            }
            guard server === listener else { return }
            try await listener.start(origin: origin, port: port, identity: identity) { [engine] in
                let session = MobileControlSession(engine: engine, allowApprovals: approvals)
                // A pending code must never grant access to a changed project scope.
                if scope != engine.mobileScopeID { session.invalidate() }
                return session
            }
            guard server === listener else { listener.stop(); return }
            guard scope == engine.mobileScopeID else { stop(); return }
            self.origin = origin
            localPort = proxyPort == nil ? nil : port
            allowsApprovals = approvals
            running = true
            monitor = Task { [weak self] in
                while !Task.isCancelled, self != nil {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled else { return }
                    self?.refresh()
                }
            }
        } catch {
            guard server === listener else { return }
            stop()
            self.error = error.localizedDescription
        }
    }

    func stop() {
        monitor?.cancel()
        monitor = nil
        server?.stop()
        server = nil
        scope = nil
        starting = false
        running = false
        allowsApprovals = false
        devices = []
        pairing = nil
        origin = ""
        localPort = nil
        error = nil
    }

    func beginPairing() {
        refresh()
        guard running, let server else { return }
        error = nil
        do { pairing = try server.issuePairing() }
        catch { self.error = error.localizedDescription }
    }

    func cancelPairing() {
        server?.cancelPairing()
        pairing = nil
    }

    func revoke(_ id: UUID) {
        server?.revoke(id)
        refresh()
    }

    private func refresh() {
        guard running, let server else { return }
        guard scope == engine.mobileScopeID else {
            stop()
            error = "The project connection changed. Start mobile control again to pair a phone."
            return
        }
        guard server.isRunning else {
            stop()
            error = "The mobile listener stopped. Check the network settings and start it again."
            return
        }
        devices = server.devices
        if server.pairingExpiresAt == nil { pairing = nil }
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

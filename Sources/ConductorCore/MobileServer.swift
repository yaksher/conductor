import CryptoKit
import Darwin
import Foundation
import Network
import Security

/// A stable inode shared by every installation of this app edition for the user.
final class MobileListenerLock {
    static func family(enclosing app: URL?) throws -> ConductorInstallation.Family {
        guard let app else { return ConductorInstallation.frontend }
        guard let family = ConductorInstallation.Family.enclosing(app) else {
            throw ConductorError("Could not identify the Conductor edition for Mobile Control.")
        }
        return family
    }

    private let descriptor: Int32

    convenience init(support: URL) throws {
        try self.init(support: support, family: Self.family(enclosing: ConductorInstallation.appURL))
    }

    convenience init(support: URL, family: ConductorInstallation.Family) throws {
        try self.init(support: support, key: family.rawValue,
                      conflict: "Another Conductor installation of this edition is serving phones. Stop Mobile Control in that app, then try again.")
    }

    // Browser cookies are host-only, but shared by all ports on that host.
    // Hash the canonical host to keep the filename private and within NAME_MAX.
    convenience init(support: URL, origin: MobileOrigin) throws {
        let digest = SHA256.hash(data: Data(origin.host.utf8)).map { String(format: "%02x", $0) }.joined()
        try self.init(support: support, key: "host." + digest,
                      conflict: "Another edition is using this HTTPS hostname. Choose a different hostname to keep browser cookies separate. Changing the port alone won’t work.")
    }

    private init(support: URL, key: String, conflict: String) throws {
        let failure = ConductorError("Could not secure the Mobile Control lock. Check Conductor’s Application Support permissions.")
        let directory = support.appending(path: "Conductor", directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch { throw failure }
        let parent = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw failure }
        defer { Darwin.close(parent) }
        var info = stat()
        guard fstat(parent, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else { throw failure }
        let fd = openat(parent, key + ".MobileListener.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw failure }
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o600, info.st_nlink == 1 else {
            Darwin.close(fd)
            throw failure
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let busy = errno == EWOULDBLOCK
            Darwin.close(fd)
            if busy { throw ConductorError(conflict) }
            throw failure
        }
        descriptor = fd
    }

    deinit { Darwin.close(descriptor) }
}

/// An app-wide, opt-in listener. A reverse proxy must run on this Mac,
/// preserve the original Host and overwrite X-Forwarded-Proto with its scheme.
@MainActor
public final class MobileServer {
    private let support: URL
    private var lease: (edition: MobileListenerLock, host: MobileListenerLock)?
    private var listener: NWListener?
    private var starting: CheckedContinuation<Void, Error>?
    private var connections = [ObjectIdentifier: MobileConnection]()
    private var sessions: MobileSessions?
    public private(set) var isRunning = false
    public var devices: [MobileDevice] { sessions?.devices ?? [] }
    public var pairingExpiresAt: Date? { sessions?.pairingExpiresAt }

    public convenience init() { self.init(support: .applicationSupportDirectory) }

    init(support: URL) { self.support = support }

    deinit {
        listener?.cancel()
        for client in connections.values { client.connection.cancel() }
    }

    public static func normalizedOrigin(_ origin: String) throws -> String {
        try MobileOrigin(origin).value
    }

    public func start(origin: String, port: UInt16, identity: SecIdentity?,
                      makeSession: @escaping @MainActor () -> MobileControlSession) async throws {
        try await listen(origin: origin, port: port, identity: identity, makeSession: makeSession)
    }

    func listen(origin: String, port: UInt16, identity: SecIdentity?,
                makeSession: (@MainActor () -> MobileControlSession)? = nil) async throws {
        guard listener == nil else { throw ConductorError("Mobile access is already starting or running.") }
        let endpoint = try MobileOrigin(origin)
        guard port > 0, let localPort = NWEndpoint.Port(rawValue: port) else {
            throw ConductorError("Choose a port between 1 and 65535.")
        }
        let parameters: NWParameters
        if let identity {
            guard port == endpoint.port else { throw ConductorError("The TLS port must match the HTTPS address.") }
            parameters = try Self.tlsParameters(identity, origin: endpoint)
        } else {
            parameters = .tcp
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: localPort)
            parameters.requiredInterfaceType = .loopback
            parameters.acceptLocalOnly = true
        }
        // In proxy mode the loopback endpoint already specifies the port.
        let server = try NWListener(using: parameters, on: identity == nil ? .any : localPort)
        lease = try (MobileListenerLock(support: support), MobileListenerLock(support: support, origin: endpoint))
        listener = server
        sessions = MobileSessions(makeSession: makeSession)
        let proxy = identity == nil
        server.newConnectionHandler = { [weak self, weak server] connection in
            MainActor.assumeIsolated {
                guard let self, let server, self.listener === server, self.isRunning,
                      self.connections.count < 24,
                      !proxy || connection.endpoint.isIPv4Loopback else { connection.cancel(); return }
                let id = ObjectIdentifier(connection)
                let client = MobileConnection(connection: connection, authorizeImages: { [weak self, weak server] request in
                    guard let self, let server, self.listener === server,
                          let sessions = self.sessions else { throw MobileHTTPError.unavailable }
                    try request.validate(origin: endpoint, proxy: proxy)
                    return try sessions.authorizeImages(request)
                }) { [weak self] in
                    self?.connections.removeValue(forKey: id)
                }
                self.connections[id] = client
                client.start { [weak self, weak server] request in
                    guard let self, let server, self.listener === server,
                          let sessions = self.sessions else { throw MobileHTTPError.unavailable }
                    try request.validate(origin: endpoint, proxy: proxy)
                    if request.method == "GET" { return try MobileHTTPResponse.asset(request.path) }
                    return try await sessions.respond(request)
                }
            }
        }
        server.stateUpdateHandler = { [weak self, weak server] state in
            MainActor.assumeIsolated {
                guard let self, let server, self.listener === server else { return }
                switch state {
                case .ready:
                    self.isRunning = true
                    self.starting?.resume()
                    self.starting = nil
                case .failed, .waiting, .cancelled: self.stop()
                default: break
                }
            }
        }
        try await withTaskCancellationHandler {
            // Even when a different process takes over, never admit two
            // credential attempts less than one second apart.
            do { try await Task.sleep(for: .seconds(1)) }
            catch {
                if listener === server { stop() }
                throw error
            }
            guard listener === server else { throw CancellationError() }
            try await withCheckedThrowingContinuation { continuation in
                starting = continuation
                server.start(queue: .main)
            }
        } onCancel: { [weak self] in
            Task { @MainActor in
                if self?.listener === server { self?.stop() }
            }
        }
    }

    public func stop() {
        isRunning = false
        listener?.cancel()
        listener = nil
        starting?.resume(throwing: ConductorError("Could not start mobile access. Check the port and network settings."))
        starting = nil
        sessions?.stop()
        sessions = nil
        for client in connections.values { client.close() }
        connections.removeAll()
        lease = nil
    }

    public func issuePairing() throws -> MobilePairing { try issuePairing(for: nil) }

    func issuePairing(for remote: (any MobileAuthority)?, duration: MobileSessionDuration = .sevenDays) throws -> MobilePairing {
        guard isRunning, let sessions else { throw ConductorError("Start mobile access before pairing a phone.") }
        return try sessions.issuePairing(for: remote, duration: duration)
    }

    public func cancelPairing() { sessions?.cancelPairing() }
    public func revoke(_ id: UUID) { sessions?.revoke(id) }

    func setTerminal(_ enabled: Bool, for deviceID: UUID) throws {
        guard isRunning, let sessions else { throw MobileHTTPError.unavailable }
        try sessions.setTerminal(enabled, for: deviceID)
    }

    static func tlsTrust(_ certificate: SecCertificate, origin: MobileOrigin) throws -> SecTrust {
        let host = origin.host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates(certificate, SecPolicyCreateSSL(true, host as CFString), &trust) == errSecSuccess,
              let trust, SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess
        else { throw ConductorError("Could not prepare the TLS server certificate for verification.") }
        return trust
    }

    private static func tlsParameters(_ identity: SecIdentity, origin: MobileOrigin) throws -> NWParameters {
        var certificate: SecCertificate?
        guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess, let certificate,
              let trust = try? tlsTrust(certificate, origin: origin), SecTrustEvaluateWithError(trust, nil),
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let local = sec_identity_create_with_certificates(identity, Array(chain.dropFirst().dropLast()) as CFArray)
        else { throw ConductorError("Choose a trusted TLS server identity matching the HTTPS address.") }
        let options = NWProtocolTLS.Options()
        sec_protocol_options_add_tls_application_protocol(options.securityProtocolOptions, "http/1.1")
        sec_protocol_options_set_min_tls_protocol_version(options.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_local_identity(options.securityProtocolOptions, local)
        return NWParameters(tls: options)
    }
}

private extension NWEndpoint {
    var isIPv4Loopback: Bool {
        guard case .hostPort(.ipv4(let ip), _) = self else { return false }
        return ip.rawValue == IPv4Address.loopback.rawValue
    }
}

/// Reading, handshake and writing share one deadline, even for slow clients.
/// All Network callbacks run on the main queue, serialized with Mac revocation.
@MainActor
private final class MobileConnection {
    let connection: NWConnection
    private let authorizeImages: (MobileHTTPRequest) throws -> MobileSessions.ImageAdmission
    private let finished: () -> Void
    private var reader = MobileHTTPRequest.Reader()
    private var timeout: Task<Void, Never>?
    private var work: Task<Void, Never>?
    private var closed = false
    typealias Handler = @MainActor (MobileHTTPRequest) async throws -> MobileHTTPResponse

    init(connection: NWConnection, authorizeImages: @escaping (MobileHTTPRequest) throws -> MobileSessions.ImageAdmission,
         finished: @escaping () -> Void) {
        self.connection = connection
        self.authorizeImages = authorizeImages
        self.finished = finished
    }

    func start(_ handler: @escaping Handler) {
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            if !Task.isCancelled { self?.close() }
        }
        connection.start(queue: .main)
        read(handler)
    }

    func close() {
        guard !closed else { return }
        closed = true
        work?.cancel()
        timeout?.cancel()
        connection.cancel()
        finished()
    }

    private func read(_ handler: @escaping Handler) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, complete, error in
            MainActor.assumeIsolated {
                guard let self, !self.closed else { return }
                guard let data, !data.isEmpty, error == nil else { self.close(); return }
                do {
                    if let request = try self.reader.append(data, authorizeImages: self.authorizeImages) {
                        self.work = Task { [weak self] in
                            guard !Task.isCancelled else { return }
                            do {
                                let response = try await handler(request)
                                self?.send(response)
                            } catch { self?.fail(error) }
                        }
                    } else if complete { self.close() }
                    else { self.read(handler) }
                } catch { self.fail(error) }
            }
        }
    }

    private func fail(_ error: Error) {
        send(((error as? MobileHTTPError) ?? .invalid).response)
    }

    private func send(_ response: MobileHTTPResponse) {
        guard !closed else { return }
        connection.send(content: response.encoded, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        })
    }
}

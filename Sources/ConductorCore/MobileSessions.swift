import CryptoKit
import Foundation

public enum MobileSessionDuration: Int, Codable, CaseIterable, Sendable {
    case twelveHours = 12
    case oneDay = 24
    case threeDays = 72
    case sevenDays = 168

    var seconds: Int { rawValue * 3600 }
}

public struct MobilePairing: Codable, Sendable {
    public let code: String
    public let expiresAt: Date
}

public struct MobileDevice: Codable, Identifiable, Sendable, Equatable {
    public let id: UUID
    public let name: String
    public let pairedAt: Date
    public let duration: MobileSessionDuration
    public fileprivate(set) var expiresAt: Date
    public fileprivate(set) var lastSeen: Date
    public let isNative: Bool
    public fileprivate(set) var allowsTerminal = false

    package static let terminalWarning = """
    Compare this ID with the one on your phone. This device can run commands as your Mac user and read or delete files outside Conductor projects without command approval.

    Turning Terminal off, revoking the device or ending its session closes the shell. Deliberately detached processes can continue running.
    """
}

/// The listener authenticates before invoking either a local test session or
/// a capability bound to a host-side MobileControlSession.
protocol MobileAuthority: AnyObject, Sendable {
    var valid: Bool { get }
    func invalidate()
    func canPair() async -> Bool
    func projects() async -> Data
    func handle(_ data: Data, project: UUID, imageSubmission: Bool) async -> Data
}

protocol MobileTerminalGrant: AnyObject, Sendable {
    func invalidate()
    func handle(_ data: Data) async -> Data
}

extension MobileTerminalSession: MobileTerminalGrant {}

private final class LocalMobileAuthority: MobileAuthority {
    let control: MobileControlSession
    let id = UUID()

    init(_ control: MobileControlSession) { self.control = control }
    var valid: Bool { control.valid }
    func invalidate() { control.invalidate() }
    func projects() async -> Data {
        Data(#"{"projects":[{"id":"\#(id)","name":"Local project","ready":true}]}"#.utf8)
    }

    func handle(_ data: Data, project: UUID, imageSubmission: Bool) async -> Data {
        guard project == id else { return Data() }
        return await control.handle(data, imageSubmission: imageSubmission)
    }

    func canPair() async -> Bool { valid }
}

/// Owned by a single listener generation. Only the Mac can issue a code.
/// Neither the displayed code nor session cookies are persisted.
@MainActor
final class MobileSessions {
    private struct Challenge {
        // Bind the code to the authority at issuance, before the first phone request.
        let control: any MobileAuthority
        let digest: SHA256.Digest
        let expiresAt: Date
        let duration: MobileSessionDuration
        let deadline: ContinuousClock.Instant
        var attempts = 10
        var checking = false
    }

    fileprivate final class Session {
        var device: MobileDevice
        let control: any MobileAuthority
        var terminal: (any MobileTerminalGrant)?
        var access: SHA256.Digest
        var refresh: SHA256.Digest
        var spent = MobileSpentTokens()
        var accessExpiry: Date
        var accessDeadline: ContinuousClock.Instant
        var deadline: ContinuousClock.Instant
        var requests = Set<UUID>()
        var expiry: Task<Void, Never>?

        init(device: MobileDevice, control: any MobileAuthority,
             grant: MobileTokenGrant, instant: ContinuousClock.Instant) {
            access = MobileTokenGrant.digest(grant.access_token)
            refresh = MobileTokenGrant.digest(grant.refresh_token)
            accessExpiry = device.pairedAt.addingTimeInterval(Double(grant.expires_in))
            accessDeadline = instant.advanced(by: .seconds(grant.expires_in))
            deadline = instant.advanced(by: .seconds(grant.refresh_expires_in))
            self.device = device
            self.control = control
        }

        func invalidate() {
            expiry?.cancel()
            terminal?.invalidate()
            control.invalidate()
        }
    }

    private let makeSession: (@MainActor () -> MobileControlSession)?
    private let now: () -> Date
    private var pending: Challenge?
    private var sessions = [UUID: Session]()
    private let limiter: MobileTokenLimiter

    init(now: @escaping () -> Date = Date.init, limiter: MobileTokenLimiter? = nil,
         makeSession: (@MainActor () -> MobileControlSession)?) {
        self.now = now
        self.limiter = limiter ?? .shared
        self.makeSession = makeSession
    }

    deinit {
        pending?.control.invalidate()
        for session in sessions.values { session.invalidate() }
    }

    var devices: [MobileDevice] {
        expire()
        return sessions.values.map(\.device).sorted { $0.pairedAt < $1.pairedAt }
    }

    var pairingExpiresAt: Date? {
        expire()
        return pending?.expiresAt
    }

    func issuePairing(for remote: (any MobileAuthority)? = nil, duration: MobileSessionDuration = .sevenDays) throws -> MobilePairing {
        expire()
        guard sessions.count < 8 else { throw ConductorError("Revoke a device before pairing another phone.") }
        let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
        var random = SystemRandomNumberGenerator()
        let code = String((0..<26).map { _ in alphabet.randomElement(using: &random)! })
        let expiry = now().addingTimeInterval(300)
        cancelPairing()
        guard let control = remote ?? makeSession.map({ LocalMobileAuthority($0()) }), control.valid else {
            throw ConductorError("Mobile control is unavailable for this project.")
        }
        pending = Challenge(control: control, digest: SHA256.hash(data: Data(code.utf8)), expiresAt: expiry,
                            duration: duration, deadline: limiter.now().advanced(by: .seconds(300)))
        var display = code
        for index in [20, 15, 10, 5] {
            display.insert("-", at: display.index(display.startIndex, offsetBy: index))
        }
        return MobilePairing(code: display, expiresAt: expiry)
    }

    func cancelPairing() {
        pending?.control.invalidate()
        pending = nil
    }

    /// Called exclusively by the Mac control plane. A new grant starts empty.
    func setTerminal(_ allowed: Bool, for id: UUID,
                     makeTerminal: () -> any MobileTerminalGrant = { MobileTerminalSession() }) throws {
        expire()
        guard let session = sessions[id], session.device.isNative else { throw MobileHTTPError.forbidden }
        guard session.device.allowsTerminal != allowed else { return }
        session.terminal?.invalidate()
        session.terminal = allowed ? makeTerminal() : nil
        session.device.allowsTerminal = allowed
    }

    func revoke(_ id: UUID) {
        sessions.removeValue(forKey: id)?.invalidate()
    }

    func stop() {
        cancelPairing()
        for session in sessions.values { session.invalidate() }
        sessions.removeAll()
    }

    private func expire() {
        let date = now()
        let instant = limiter.now()
        if let pending, pending.expiresAt <= date || pending.deadline <= instant || !pending.control.valid { cancelPairing() }
        for (key, session) in sessions where session.device.expiresAt <= date || session.deadline <= instant || !session.control.valid {
            sessions.removeValue(forKey: key)?.invalidate()
        }
    }

    private func pair(_ request: MobileHTTPRequest) async throws -> MobileHTTPResponse {
        guard let challenge = pending, !challenge.checking else { throw MobileHTTPError.unauthorized }
        guard request.body.count <= 1024,
              let fields = try? JSONDecoder().decode([String: String].self, from: request.body),
              fields.count == 2, let submittedName = fields["name"], let submittedCode = fields["code"],
              submittedCode.utf8.allSatisfy({ $0 < 128 })
        else { throw MobileHTTPError.invalid }
        let name = submittedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...64).contains(name.utf8.count), name.rangeOfCharacter(from: .controlCharacters) == nil
        else { throw MobileHTTPError.invalid }
        let code = submittedCode.filter { $0 != "-" && $0 != " " }.uppercased()
        guard code.utf8.count == 26, SHA256.hash(data: Data(code.utf8)) == challenge.digest else {
            pending?.attempts -= 1
            if challenge.attempts == 1 {
                cancelPairing()
                throw MobileHTTPError.limited
            }
            throw MobileHTTPError.unauthorized
        }
        // A legitimate code can race a scope change or revocation. Validate
        // the host grant after authentication and before issuing any cookie.
        pending?.checking = true
        guard await challenge.control.canPair(), pending?.control === challenge.control,
              challenge.expiresAt > now(), challenge.deadline > limiter.now(), !Task.isCancelled else {
            if pending?.control === challenge.control { cancelPairing() }
            throw MobileHTTPError.unauthorized
        }
        pending = nil
        let date = now()
        let device = MobileDevice(id: UUID(), name: name, pairedAt: date, duration: challenge.duration,
                                  expiresAt: date.addingTimeInterval(Double(challenge.duration.seconds)), lastSeen: date,
                                  isNative: request.isNative)
        let tokens = MobileTokenGrant(deviceID: device.id, refresh_expires_in: device.duration.seconds)
        let session = Session(device: device, control: challenge.control,
                              grant: tokens, instant: limiter.now())
        guard session.control.valid else {
            session.invalidate()
            throw MobileHTTPError.unavailable
        }
        sessions[device.id] = session
        return try grant(session, tokens)
    }

    private func grant(_ session: Session, _ tokens: MobileTokenGrant) throws -> MobileHTTPResponse {
        let id = session.device.id
        let deadline = session.deadline
        session.expiry?.cancel()
        session.expiry = Task { [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            if !Task.isCancelled { self?.revoke(id) }
        }
        if session.device.isNative { return .init(body: try JSONEncoder().encode(tokens)) }
        var response = Self.info(session.device, remaining: tokens.expires_in)
        response.setCookie = Self.cookie(MobileHTTPResponse.cookie, tokens.access_token, seconds: tokens.expires_in)
        response.setRefreshCookie = Self.cookie(MobileHTTPResponse.refreshCookie, tokens.refresh_token,
                                                seconds: tokens.refresh_expires_in)
        return response
    }

    private static func info(_ device: MobileDevice, remaining: Int) -> MobileHTTPResponse {
        let data = #"""
        {"deviceID":"\#(device.id)","durationHours":\#(device.duration.rawValue),
         "expiresAt":\#(Int(device.expiresAt.timeIntervalSince1970)),"expires_in":\#(remaining)}
        """#
        return .init(body: Data(data.utf8))
    }

    private static func disconnected() -> MobileHTTPResponse {
        MobileHTTPResponse(body: Data("{}".utf8),
                           setCookie: cookie(MobileHTTPResponse.cookie, "", seconds: 0),
                           setRefreshCookie: cookie(MobileHTTPResponse.refreshCookie, "", seconds: 0))
    }

    private static func cookie(_ name: String, _ token: String, seconds: Int) -> String {
        "\(name)=\(token); Path=/; Secure; HttpOnly; SameSite=Strict; Max-Age=\(seconds)"
    }

    private func hasAccess(_ session: Session, _ digest: SHA256.Digest?) -> Bool {
        session.access == digest && session.accessExpiry > now() && session.accessDeadline > limiter.now()
    }

    // The caller checks the edition-wide gate before any credential work.
    // Keep check, comparison and debit on MainActor with no suspension.
    private func authenticated(_ request: MobileHTTPRequest) throws -> (session: Session, access: Bool) {
        let bootstrap = request.path == "/session" && !request.isNative
        let deviceID = request.deviceID
        func matches(_ session: Session) -> Bool {
            session.device.isNative == request.isNative &&
            (deviceID == session.device.id || (bootstrap && request.headers["x-mobile-device"] == nil))
        }
        let access = request.token.map(MobileTokenGrant.digest)
        if let access, let session = sessions.values.first(where: { matches($0) && hasAccess($0, access) }) {
            return (session, true)
        }
        // Missing/invalid access and refresh-only bootstrap share a single
        // debit. A valid access cookie never probes an accompanying refresh.
        try limiter.attempt()
        guard bootstrap, let refresh = request.refreshToken.map(MobileTokenGrant.digest) else {
            throw MobileHTTPError.unauthorized
        }
        // A reloaded browser may have no device ID yet. Detect reuse before
        // returning any metadata, including while a rotation awaits the host.
        if let owner = sessions.values.first(where: { matches($0) && $0.spent.contains(refresh) }) {
            revoke(owner.device.id)
            throw MobileHTTPError.unauthorized
        }
        guard let session = sessions.values.first(where: { matches($0) && $0.refresh == refresh })
        else { throw MobileHTTPError.unauthorized }
        return (session, false)
    }

    // Issued only to the reader that validated the immutable image headers.
    // Binding the access epoch prevents a pending body crossing rotation.
    struct ImageAdmission {
        fileprivate let session: Session
        fileprivate let epoch: SHA256.Digest
        fileprivate let headers: [String: String]
    }

    func authorizeImages(_ request: MobileHTTPRequest) throws -> ImageAdmission {
        try limiter.check()
        expire()
        guard request.path == MobileHTTPRequest.imagePath, let id = request.requestID else { throw MobileHTTPError.invalid }
        let session = try authenticated(request).session
        guard !session.requests.contains(id) else { throw MobileHTTPError.replay }
        return ImageAdmission(session: session, epoch: session.access, headers: request.headers)
    }

    private func renew(_ request: MobileHTTPRequest) async throws -> MobileHTTPResponse {
        guard let id = request.deviceID, let session = sessions[id], session.device.isNative == request.isNative,
              let token = request.refreshToken else { throw MobileHTTPError.unauthorized }
        let digest = MobileTokenGrant.digest(token)
        // Check reuse before the request ledger: even an exact replay
        // invalidates the entire family, including any in-flight rotation.
        if session.spent.contains(digest) {
            revoke(id)
            throw MobileHTTPError.unauthorized
        }
        guard session.refresh == digest else { throw MobileHTTPError.unauthorized }
        try record(request, session)
        session.spent.insert(digest, expires: session.deadline, now: limiter.now())
        let valid = await session.control.canPair()
        expire()
        guard sessions[id] === session, valid, !Task.isCancelled else {
            revoke(id)
            throw MobileHTTPError.unauthorized
        }
        let tokens = MobileTokenGrant(deviceID: id, refresh_expires_in: session.device.duration.seconds)
        let date = now()
        let instant = limiter.now()
        // Only this credential can authenticate requests in the new epoch.
        // Per-project mutation receipts remain on the unchanged authority.
        session.requests.removeAll()
        session.access = MobileTokenGrant.digest(tokens.access_token)
        session.refresh = MobileTokenGrant.digest(tokens.refresh_token)
        session.accessExpiry = date.addingTimeInterval(Double(tokens.expires_in))
        session.accessDeadline = instant.advanced(by: .seconds(tokens.expires_in))
        session.device.expiresAt = date.addingTimeInterval(Double(tokens.refresh_expires_in))
        session.deadline = instant.advanced(by: .seconds(tokens.refresh_expires_in))
        return try grant(session, tokens)
    }

    private func record(_ request: MobileHTTPRequest, _ session: Session) throws {
        guard let id = request.requestID else { throw MobileHTTPError.invalid }
        // Fail closed instead of evicting replay IDs within an access epoch.
        guard session.requests.count < 524_288 else {
            revoke(session.device.id)
            throw MobileHTTPError.limited
        }
        guard session.requests.insert(id).inserted else { throw MobileHTTPError.replay }
        session.device.lastSeen = now()
    }

    func respond(_ request: MobileHTTPRequest) async throws -> MobileHTTPResponse {
        // This browser-only endpoint clears local HttpOnly cookies. It
        // evaluates no credentials and never changes server-side authority.
        if request.path == "/forget", !request.isNative { return Self.disconnected() }
        let images = request.path == MobileHTTPRequest.imagePath
        if !images || request.imageAdmission == nil { try limiter.check() }
        expire()
        if request.path == "/pair" {
            try limiter.attempt()
            return try await pair(request)
        }
        guard images || ["/session", "/renew", "/logout", "/projects", "/api", "/terminal"].contains(request.path)
        else { throw MobileHTTPError.missing }
        if request.path == "/renew" { try limiter.attempt() }
        if request.path != "/api", request.path != "/terminal", !images {
            guard let fields = try? JSONDecoder().decode([String: String].self, from: request.body),
                  fields.isEmpty else { throw MobileHTTPError.invalid }
        }
        if request.path == "/renew" { return try await renew(request) }
        let session: Session
        let access: Bool
        if images {
            guard let admitted = request.imageAdmission, admitted.headers == request.headers,
                  sessions[admitted.session.device.id] === admitted.session,
                  hasAccess(admitted.session, admitted.epoch) else { throw MobileHTTPError.unauthorized }
            session = admitted.session
            access = true
        } else {
            (session, access) = try authenticated(request)
        }
        let epoch = session.access
        try record(request, session)
        switch request.path {
        case "/logout":
            revoke(session.device.id)
            return session.device.isNative ? MobileHTTPResponse(body: Data("{}".utf8)) : Self.disconnected()
        case "/session":
            let remaining = access
                ? min(Int(session.accessExpiry.timeIntervalSince(now())),
                      Int(limiter.now().duration(to: session.accessDeadline).components.seconds)) : 0
            return Self.info(session.device, remaining: max(0, remaining))
        default:
            let body: Data
            if request.path == "/terminal" {
                guard request.isNative, session.device.isNative, request.projectID == nil,
                      let terminal = session.terminal, !Task.isCancelled else { throw MobileHTTPError.forbidden }
                body = await terminal.handle(request.body)
                guard session.terminal === terminal else { throw MobileHTTPError.forbidden }
            } else if request.path == "/projects" {
                body = await session.control.projects()
            } else {
                guard let project = request.projectID else { throw MobileHTTPError.forbidden }
                body = await session.control.handle(request.body, project: project, imageSubmission: images)
            }
            expire()
            guard sessions[session.device.id] === session, !Task.isCancelled,
                  hasAccess(session, epoch) else { throw MobileHTTPError.unauthorized }
            guard !body.isEmpty else { throw MobileHTTPError.forbidden }
            guard body.count <= 256 * 1024 else { throw MobileHTTPError.tooLarge }
            return .init(body: body)
        }
    }
}

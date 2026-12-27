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
}

/// The listener authenticates before invoking either a local test session or
/// a capability bound to a host-side MobileControlSession.
protocol MobileAuthority: AnyObject, Sendable {
    var valid: Bool { get }
    func invalidate()
    func canPair() async -> Bool
    func handle(_ data: Data, imageSubmission: Bool) async -> Data
}

extension MobileControlSession: MobileAuthority {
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
        var attempts = 10
        var checking = false
    }

    private final class Session {
        var device: MobileDevice
        let control: any MobileAuthority
        var requests = Set<UUID>()
        var expiry: Task<Void, Never>?

        init(device: MobileDevice, control: any MobileAuthority) {
            self.device = device
            self.control = control
        }

        func invalidate() {
            expiry?.cancel()
            control.invalidate()
        }
    }

    private let makeSession: (@MainActor () -> MobileControlSession)?
    private let now: () -> Date
    private var pending: Challenge?
    private var sessions = [SHA256.Digest: Session]()

    init(now: @escaping () -> Date = Date.init, makeSession: (@MainActor () -> MobileControlSession)?) {
        self.now = now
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

    func issuePairing(for remote: (any MobileAuthority)? = nil, duration: MobileSessionDuration = .twelveHours) throws -> MobilePairing {
        expire()
        guard sessions.count < 8 else { throw ConductorError("Revoke a device before pairing another phone.") }
        let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
        var random = SystemRandomNumberGenerator()
        let code = String((0..<26).map { _ in alphabet.randomElement(using: &random)! })
        let expiry = now().addingTimeInterval(300)
        cancelPairing()
        guard let control = remote ?? makeSession?(), control.valid else {
            throw ConductorError("Mobile control is unavailable for this project.")
        }
        pending = Challenge(control: control, digest: SHA256.hash(data: Data(code.utf8)), expiresAt: expiry,
                            duration: duration)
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

    func revoke(_ id: UUID) {
        guard let key = sessions.first(where: { $0.value.device.id == id })?.key else { return }
        sessions.removeValue(forKey: key)?.invalidate()
    }

    func stop() {
        cancelPairing()
        for session in sessions.values { session.invalidate() }
        sessions.removeAll()
    }

    private func expire() {
        let date = now()
        if let pending, pending.expiresAt <= date || !pending.control.valid { cancelPairing() }
        for (key, session) in sessions where session.device.expiresAt <= date || !session.control.valid {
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
              challenge.expiresAt > now(), !Task.isCancelled else {
            if pending?.control === challenge.control { cancelPairing() }
            throw MobileHTTPError.unauthorized
        }
        pending = nil
        let token = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
        let date = now()
        let device = MobileDevice(id: UUID(), name: name, pairedAt: date, duration: challenge.duration,
                                  expiresAt: date.addingTimeInterval(Double(challenge.duration.seconds)), lastSeen: date)
        let session = Session(device: device, control: challenge.control)
        guard session.control.valid else {
            session.invalidate()
            throw MobileHTTPError.unavailable
        }
        sessions[SHA256.hash(data: Data(token.utf8))] = session
        return grant(session, token: token)
    }

    private func grant(_ session: Session, token: String) -> MobileHTTPResponse {
        let device = session.device
        let seconds = device.duration.seconds
        session.expiry?.cancel()
        session.expiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { self?.revoke(device.id) }
        }
        var response = Self.info(device)
        response.setCookie = Self.cookie(token, seconds: seconds)
        return response
    }

    private static func info(_ device: MobileDevice) -> MobileHTTPResponse {
        let data = #"{"deviceID":"\#(device.id)","durationHours":\#(device.duration.rawValue),"expiresAt":\#(Int(device.expiresAt.timeIntervalSince1970))}"#
        return .init(body: Data(data.utf8))
    }

    private static func cookie(_ token: String, seconds: Int) -> String {
        "\(MobileHTTPResponse.cookie)=\(token); Path=/; Secure; HttpOnly; SameSite=Strict; Max-Age=\(seconds)"
    }

    private func authenticated(_ request: MobileHTTPRequest) throws -> (SHA256.Digest, Session, UUID) {
        guard let token = request.token, let id = request.requestID else { throw MobileHTTPError.unauthorized }
        let key = SHA256.hash(data: Data(token.utf8))
        guard let session = sessions[key] else { throw MobileHTTPError.unauthorized }
        // Another tab can replace the shared cookie. Never move an open page's
        // drafts into the replacement pairing on its next poll.
        if let device = request.headers["x-mobile-device"], device != session.device.id.uuidString {
            throw MobileHTTPError.unauthorized
        }
        guard !session.requests.contains(id) else { throw MobileHTTPError.replay }
        return (key, session, id)
    }

    func authorizeImages(_ request: MobileHTTPRequest) throws {
        expire()
        _ = try authenticated(request)
    }

    func respond(_ request: MobileHTTPRequest) async throws -> MobileHTTPResponse {
        expire()
        if request.path == "/pair" { return try await pair(request) }
        let images = request.path == MobileHTTPRequest.imagePath
        guard images || ["/session", "/renew", "/logout", "/api"].contains(request.path) else { throw MobileHTTPError.missing }
        let (key, session, requestID) = try authenticated(request)
        // Never evict older IDs and reopen a replay window. Allow a full week
        // of snapshot + history polling every three seconds (403,200 calls).
        guard session.requests.count < 524_288 else {
            revoke(session.device.id)
            throw MobileHTTPError.limited
        }
        if request.path != "/api", !images {
            guard let fields = try? JSONDecoder().decode([String: String].self, from: request.body),
                  fields.isEmpty else { throw MobileHTTPError.invalid }
        }
        session.requests.insert(requestID)
        session.device.lastSeen = now()
        switch request.path {
        case "/logout":
            revoke(session.device.id)
            return .init(body: Data("{}".utf8), setCookie: Self.cookie("", seconds: 0))
        case "/renew":
            guard let token = request.token, request.headers["x-mobile-device"] == session.device.id.uuidString,
                  await session.control.canPair() else { throw MobileHTTPError.unauthorized }
            // The host check suspends. A revoke, stop or expiry may have won the race.
            expire()
            guard sessions[key] === session, !Task.isCancelled else { throw MobileHTTPError.unauthorized }
            session.device.expiresAt = now().addingTimeInterval(Double(session.device.duration.seconds))
            return grant(session, token: token)
        case "/session":
            return Self.info(session.device)
        default:
            let body = await session.control.handle(request.body, imageSubmission: images)
            expire()
            guard sessions[key] === session else { throw MobileHTTPError.unauthorized }
            guard body.count <= 256 * 1024 else { throw MobileHTTPError.tooLarge }
            return .init(body: body)
        }
    }
}

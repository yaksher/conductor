import CryptoKit
import Foundation

/// One process-wide budget, independent of source address, client and route.
/// The listener holds the app-family exclusive lock for its entire lifetime.
@MainActor
final class MobileTokenLimiter {
    static let shared = MobileTokenLimiter()
    let now: () -> ContinuousClock.Instant
    private var next: ContinuousClock.Instant?

    init(now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.now = now
    }

    func check() throws {
        if let next, now() < next { throw MobileHTTPError.limited }
    }

    func attempt() throws {
        let instant = now()
        if let next, instant < next { throw MobileHTTPError.limited }
        next = instant.advanced(by: .seconds(1))
    }
}

/// Cleartext exists only while constructing a grant. Store only SHA-256
/// fingerprints of the independent, opaque CryptoKit keys in the session.
struct MobileTokenGrant: Encodable {
    static let lifetime = 900
    let deviceID: UUID
    let token_type = "Bearer"
    let access_token = Self.random()
    let refresh_token = Self.random()
    let expires_in = lifetime
    let refresh_expires_in: Int

    private static func random() -> String {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
    }

    static func digest(_ token: String) -> SHA256.Digest {
        SHA256.hash(data: Data(token.utf8))
    }
}

/// Retain each spent refresh credential through its original deadline. The
/// global one-second gate bounds all devices together to at most one week of
/// live digests plus one hour awaiting collection, independent of API polls.
struct MobileSpentTokens {
    private var deadlines = [SHA256.Digest: ContinuousClock.Instant]()
    private var nextSweep: ContinuousClock.Instant?

    mutating func insert(_ digest: SHA256.Digest, expires: ContinuousClock.Instant, now: ContinuousClock.Instant) {
        if now >= (nextSweep ?? now) {
            deadlines = deadlines.filter { $0.value > now }
            nextSweep = now.advanced(by: .seconds(3600))
        }
        deadlines[digest] = expires
    }

    func contains(_ digest: SHA256.Digest) -> Bool { deadlines[digest] != nil }
}

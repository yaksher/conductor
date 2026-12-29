import CryptoKit
import Darwin
import Foundation
import Security

public enum DaemonRole: String, CaseIterable, Sendable {
    case host, management

    var executable: DaemonPeer { self == .host ? .host : .management }
}

public struct DaemonEmpty: Codable, Sendable {
    public init() {}
}

enum DaemonTransportError: LocalizedError {
    case unavailable, unsafeEndpoint, untrustedPeer, disconnected, frame, incompatible

    var errorDescription: String? {
        switch self {
        case .unavailable: "Couldn’t connect to the Conductor service. Check that the app includes both helpers."
        case .unsafeEndpoint: "Couldn’t secure the local Conductor socket."
        case .untrustedPeer: "Conductor could not verify the other process. Check for another running copy of the app."
        case .disconnected: "The Conductor service connection closed or timed out. Check the project before retrying."
        case .frame: "Invalid or oversized Conductor service message."
        case .incompatible: "The Conductor service version is incompatible with this app."
        }
    }
}

public enum DaemonRPC {
    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return try encoder.encode(value)
    }

    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try JSONDecoder().decode(type, from: data)
    }

    /// One request per connection. Only a missing listener *before writing*
    /// can be retried. A dropped reply never replays a user action.
    public static func call<Request: Encodable & Sendable, Reply: Decodable & Sendable>(
        _ role: DaemonRole, _ method: String, _ request: Request, as: Reply.Type = Reply.self
    ) async throws -> Reply {
        let payload = try encode(request)
        let endpoint = try DaemonEndpoint(role)
        let deadline = SuspendingClock.now.advanced(by: .seconds(5))
        while true {
            try Task.checkCancellation()
            let channel: DaemonChannel
            do { channel = try endpoint.connect() }
            catch DaemonTransportError.unavailable where SuspendingClock.now < deadline {
                try await Task.sleep(for: .milliseconds(80), clock: .suspending)
                continue
            }
            defer { channel.close() }
            let data = try await channel.request(method, payload, timeout: method == "provider.call" ? 240 : 180)
            return try decode(Reply.self, from: data)
        }
    }
}

struct DaemonIdentity: Sendable {
    let peer: DaemonPeer
    let audit: Data
    var family = ConductorInstallation.frontend

    static let caller = TaskLocal(wrappedValue: ConductorInstallation.frontend)
}

/// Both ends authenticate the kernel-provided identity before accepting bytes.
/// The audit token includes the PID generation. Checking only a PID or a name
/// would let an unrelated local process impersonate a client or a service.
enum DaemonPeer: String, Sendable {
    case app = "Conductor"
    case host = "ConductorHost"
    case management = "ConductorManagement"

    var url: URL { self == .app ? ConductorInstallation.appExecutable : ConductorInstallation.executable(rawValue) }

    // The signing identifier supplements the audit token, code validity and
    // exact sibling path checks. Never accept both app names in one install.
    static func resolve(name: String, identifier: String?, family: ConductorInstallation.Family?) -> Self? {
        let peer: Self
        if name == (family ?? .desktop).appName { peer = .app }
        else if name == Self.host.rawValue { peer = .host }
        else if name == Self.management.rawValue { peer = .management }
        else { return nil }
        if let family {
            let suffix = switch peer {
            case .app: ""
            case .host: ".host"
            case .management: ".management"
            }
            guard identifier == family.rawValue + suffix else { return nil }
        }
        return peer
    }

    private struct SigningInfo { let team: String? }

    // Team-signed distributions cannot be joined by an ad-hoc build. For
    // local ad-hoc builds the paired directory is the trust boundary.
    private static let signingInfo: SigningInfo? = {
        let flags = SecCSFlags(rawValue: 0)
        var own: SecCode?
        var code: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf(flags, &own) == errSecSuccess, let own,
              SecCodeCopyStaticCode(own, flags, &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess else { return nil }
        guard let values = info as? [String: Any] else { return nil }
        return SigningInfo(team: values[kSecCodeInfoTeamIdentifier as String] as? String)
    }()

    static func authenticate(_ fd: Int32, on role: DaemonRole, accepting: Bool) throws -> DaemonIdentity {
        var uid = uid_t(), gid = gid_t(), token = audit_token_t()
        var length = socklen_t(MemoryLayout.size(ofValue: token))
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid(),
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) == 0,
              length == MemoryLayout.size(ofValue: token) else { throw DaemonTransportError.untrustedPeer }

        let audit = withUnsafeBytes(of: &token) { Data($0) }
        let flags = SecCSFlags(rawValue: 0)
        let attributes = [kSecGuestAttributeAudit: audit] as CFDictionary
        var guest: SecCode?
        var code: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, flags, &guest) == errSecSuccess, let guest,
              SecCodeCheckValidity(guest, flags, nil) == errSecSuccess,
              SecCodeCopyStaticCode(guest, flags, &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let values = info as? [String: Any],
              let executable = values[kSecCodeInfoMainExecutable as String] as? URL else {
            throw DaemonTransportError.untrustedPeer
        }
        let identifier = values[kSecCodeInfoIdentifier as String] as? String
        if let peer = resolve(name: executable.lastPathComponent, identifier: identifier,
                              family: ConductorInstallation.family),
           executable.resolvingSymlinksInPath().path == peer.url.path {
            return DaemonIdentity(peer: peer, audit: audit)
        }
        let other = ConductorInstallation.frontend.other
        guard let pair = DaemonPair.current, let signingInfo,
              signingInfo.team == values[kSecCodeInfoTeamIdentifier as String] as? String,
              let peer = pair.resolve(executable, identifier: identifier, family: other),
              // Only the host spans editions. Never let a foreign app or
              // accessory control the other edition's management service.
              role == .host || peer == (accepting ? .host : .management),
              accepting || peer == role.executable else { throw DaemonTransportError.untrustedPeer }
        return DaemonIdentity(peer: peer, audit: audit, family: other)
    }

    func permits(_ method: String, on role: DaemonRole) -> Bool {
        switch (self, role) {
        case (.app, .host): method.hasPrefix("project.") || ["runtime.projects", "runtime.activity"].contains(method)
        case (.app, .management): method == "mobile.control"
        case (.host, .management): ["provider.call", "side.reply", "side.cancel"].contains(method)
        case (.management, .host): ["mobile.session", "side.read"].contains(method)
        default: false
        }
    }
}

struct DaemonEndpoint: Sendable {
    let role: DaemonRole
    let path: String

    let target: ConductorInstallation.Family

    init(_ role: DaemonRole, support: URL = .applicationSupportDirectory,
         target: ConductorInstallation.Family = ConductorInstallation.frontend) throws {
        self.target = target
        self.role = role
        let app = ConductorInstallation.appURL
        let family = ConductorInstallation.family
        // An unpackaged Metal executable has no authenticated helper family.
        // Do not let it probe the standard app's sockets or launch its peers.
        guard !ConductorInstallation.unbundledMetal, app == nil || family != nil else {
            throw DaemonTransportError.untrustedPeer
        }
        let directory: String
        if let pair = DaemonPair.current {
            directory = Self.pairedDirectory(pair, support: support, role: role, target: target)
        } else {
            guard target == ConductorInstallation.frontend else { throw DaemonTransportError.untrustedPeer }
            directory = Self.socketDirectory(support: support, metalApp: family == .metal ? app : nil)
        }
        guard mkdir(directory, 0o700) == 0 || errno == EEXIST else { throw DaemonTransportError.unsafeEndpoint }
        var st = stat()
        guard lstat(directory, &st) == 0, st.st_mode & S_IFMT == S_IFDIR,
              st.st_uid == geteuid(), st.st_mode & 0o777 == 0o700 else { throw DaemonTransportError.unsafeEndpoint }
        path = directory + "/" + role.rawValue + ".sock"
    }

    static func pairedDirectory(_ pair: DaemonPair, support: URL, role: DaemonRole,
                                target: ConductorInstallation.Family) -> String {
        let service = role == .host ? "host" : target.rawValue
        return hashedDirectory(support.standardizedFileURL.path + "\0paired-v1\0" + pair.root.path + "\0" + service)
    }

    // Preserve the existing desktop socket key. Each Metal install has its
    // own short namespace, including its menu lock. Project locks stay shared.
    static func socketDirectory(support: URL, metalApp: URL?) -> String {
        var seed = support.standardizedFileURL.path
        if let metalApp {
            seed += "\0\(ConductorInstallation.Family.metal.rawValue)\0" + metalApp.resolvingSymlinksInPath().path
        }
        return hashedDirectory(seed)
    }

    private static func hashedDirectory(_ seed: String) -> String {
        let hash = SHA256.hash(data: Data(seed.utf8))
        let key = hash.prefix(12).map { String(format: "%02x", $0) }.joined()
        return "/private/tmp/local.conductor.\(geteuid()).\(key)"
    }

    private func address(_ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) throws -> Int32 {
        var address = sockaddr_un()
        let length = MemoryLayout<sockaddr_un>.size
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(length)
        let bytes = path.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw DaemonTransportError.unsafeEndpoint }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            bytes.withUnsafeBytes { buffer.copyBytes(from: $0) }
        }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(length)) }
        }
    }

    static func configure(_ fd: Int32) throws {
        var one: Int32 = 1
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one))) == 0 else {
            throw DaemonTransportError.unsafeEndpoint
        }
    }

    func connect() throws -> DaemonChannel {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw DaemonTransportError.unavailable }
        do {
            try Self.configure(fd)
            guard try address({ Darwin.connect(fd, $0, $1) }) == 0 else {
                if errno == ENOENT || errno == ECONNREFUSED { throw DaemonTransportError.unavailable }
                throw DaemonTransportError.unsafeEndpoint
            }
            let identity = try DaemonPeer.authenticate(fd, on: role, accepting: false)
            guard identity.peer == role.executable, role == .host || identity.family == target else { throw DaemonTransportError.untrustedPeer }
            return DaemonChannel(fd)
        } catch {
            Darwin.close(fd)
            throw error
        }
    }

    func isOwned() throws -> Bool {
        let lock = Darwin.open(path + ".lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw DaemonTransportError.unsafeEndpoint }
        defer { Darwin.close(lock) }
        if flock(lock, LOCK_NB | LOCK_EX) == 0 { return false }
        guard errno == EWOULDBLOCK else { throw DaemonTransportError.unsafeEndpoint }
        return true
    }

    /// Never remove a socket until this process holds the exclusive service
    /// lock. Concurrent login and GUI launches can safely race for ownership.
    func listen() throws -> (listener: Int32, lock: Int32) {
        let lock = Darwin.open(path + ".lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw DaemonTransportError.unsafeEndpoint }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        do {
            guard flock(lock, LOCK_NB | LOCK_EX) == 0 else { throw DaemonTransportError.unavailable }
            try Self.configure(fd)
            var st = stat()
            if lstat(path, &st) == 0 {
                guard st.st_uid == geteuid(), st.st_mode & S_IFMT == S_IFSOCK, unlink(path) == 0 else {
                    throw DaemonTransportError.unsafeEndpoint
                }
            }
            guard try address({ Darwin.bind(fd, $0, $1) }) == 0, chmod(path, 0o600) == 0,
                  fcntl(fd, F_SETFL, O_NONBLOCK) == 0, Darwin.listen(fd, 256) == 0 else {
                throw DaemonTransportError.unsafeEndpoint
            }
            return (fd, lock)
        } catch {
            Darwin.close(fd)
            Darwin.close(lock)
            throw error
        }
    }
}

/// Framed, versioned streams with an independent deadline per exchange.
/// DispatchIO keeps long polls and lifetime leases off the Swift worker pool.
final class DaemonChannel: @unchecked Sendable {
    private let io: DispatchIO
    private let queue = DispatchQueue(label: "Conductor.daemon.channel")
    // Reject older helpers before they can execute a request using a CLI backend.
    private static let version: UInt32 = 0x43445402
    static let payloadLimit = 128 * 1024 * 1024

    init(_ fd: Int32) {
        io = DispatchIO(type: .stream, fileDescriptor: fd, queue: queue) { _ in Darwin.close(fd) }
    }

    deinit { close() }
    func close() { io.close(flags: .stop) }

    private final class Buffer: @unchecked Sendable {
        // Accessed only by one read handler, on its serial channel queue.
        var data = Data()
    }

    private func read(_ count: Int) async throws -> Data {
        guard count > 0 else { return Data() }
        let buffer = Buffer()
        return try await withCheckedThrowingContinuation { result in
            io.read(offset: 0, length: count, queue: queue) { done, chunk, error in
                if let chunk { buffer.data.append(contentsOf: chunk) }
                guard done else { return }
                if error == 0, buffer.data.count == count { result.resume(returning: buffer.data) }
                else { result.resume(throwing: DaemonTransportError.disconnected) }
            }
        }
    }

    static func parseHeader(_ data: Data) throws -> (tag: Int, payload: Int) {
        guard data.count == 12 else { throw DaemonTransportError.frame }
        let words = data.withUnsafeBytes { bytes in
            [0, 4, 8].map { Int(UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: $0, as: UInt32.self))) }
        }
        guard words[0] == version else { throw DaemonTransportError.incompatible }
        guard (1...128).contains(words[1]), words[2] <= payloadLimit else { throw DaemonTransportError.frame }
        return (words[1], words[2])
    }

    func receive() async throws -> (String, Data) {
        let lengths = try Self.parseHeader(await read(12))
        guard let tag = String(data: try await read(lengths.tag), encoding: .utf8) else {
            throw DaemonTransportError.frame
        }
        return (tag, try await read(lengths.payload))
    }

    func send(_ tag: String, _ payload: Data) async throws {
        guard (1...128).contains(tag.utf8.count), payload.count <= Self.payloadLimit else {
            throw DaemonTransportError.frame
        }
        let sizes = [Self.version, UInt32(tag.utf8.count), UInt32(payload.count)].map(\.bigEndian)
        var frame = sizes.withUnsafeBytes { DispatchData(bytes: $0) }
        frame.append(Data(tag.utf8).withUnsafeBytes { DispatchData(bytes: $0) })
        frame.append(payload.withUnsafeBytes { DispatchData(bytes: $0) })
        try await withCheckedThrowingContinuation { (result: CheckedContinuation<Void, Error>) in
            io.write(offset: 0, data: frame, queue: queue) { done, _, error in
                guard done else { return }
                if error == 0 { result.resume() }
                else { result.resume(throwing: DaemonTransportError.disconnected) }
            }
        }
    }

    func deadline(_ seconds: Int) -> Task<Void, Never> {
        Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds), clock: .suspending) } catch { return }
            self?.close()
        }
    }

    func request(_ method: String, _ payload: Data, timeout: Int) async throws -> Data {
        let timer = deadline(timeout)
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            do {
                try await send(method, payload)
                let (tag, reply) = try await receive()
                switch tag {
                case "ok": return reply
                case "error": throw ConductorError(String(decoding: reply, as: UTF8.self))
                default: throw DaemonTransportError.frame
                }
            } catch {
                try Task.checkCancellation()
                throw error
            }
        } onCancel: { self.close() }
    }

    // A lease remains open without heartbeat timers, including across sleep.
    // The kernel signals EOF immediately on process death or client detach.
    func waitForDisconnect() async {
        await withTaskCancellationHandler {
            _ = try? await read(1)
        } onCancel: { self.close() }
    }
}

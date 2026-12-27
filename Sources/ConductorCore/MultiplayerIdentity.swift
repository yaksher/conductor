import CryptoKit
import Darwin
import Foundation
import Network
import Security

/// The address (including the SSH destination) is always chosen locally. An
/// untrusted invite cannot cause an SSH login or select a network destination.
struct MultiplayerInvite: Sendable {
    let port: UInt16
    let pin: Data
    let secret: SymmetricKey

    init(port: UInt16, pin: Data) {
        self.port = port
        self.pin = pin
        secret = SymmetricKey(size: .bits256)
    }

    init(_ text: String) throws {
        guard text.utf8.count < 128 else { throw LinkError.invalidInvite }
        let fields = text.trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard fields.count == 4, fields[0] == "conductor1",
              let port = UInt16(fields[1]), port > 0,
              let pin = Data(base64Encoded: String(fields[2])), pin.count == 32,
              let key = Data(base64Encoded: String(fields[3])), key.count == 32 else {
            throw LinkError.invalidInvite
        }
        self.port = port
        self.pin = pin
        secret = SymmetricKey(data: key)
    }

    var encoded: String {
        let key = secret.withUnsafeBytes { Data($0).base64EncodedString() }
        return "conductor1.\(port).\(pin.base64EncodedString()).\(key)"
    }

    // Both proofs bind the fresh challenge to the pinned host and client
    // public key. Possessing the invite alone cannot impersonate another peer.
    func response(to challenge: Data, identity: Curve25519.Signing.PrivateKey) throws -> Data {
        let key = identity.publicKey.rawRepresentation
        let message = pin + challenge + key
        let proof = HMAC<SHA256>.authenticationCode(for: message, using: secret)
        return key + Data(proof) + (try identity.signature(for: message + Data(proof)))
    }

    func authenticate(_ response: Data, challenge: Data) throws -> String {
        let key = response.prefix(32)
        let message = pin + challenge + key
        guard response.count == 128,
              HMAC<SHA256>.isValidAuthenticationCode(response[32..<64], authenticating: message, using: secret),
              let signer = try? Curve25519.Signing.PublicKey(rawRepresentation: key),
              signer.isValidSignature(response.suffix(64), for: message + response[32..<64]) else {
            throw LinkError.authentication
        }
        return Data(SHA256.hash(data: key)).base64EncodedString()
    }
}

enum MultiplayerIdentity {
    static let directory = URL.applicationSupportDirectory.appending(path: "Conductor/Multiplayer", directoryHint: .isDirectory)

    static func client(in directory: URL) throws -> Curve25519.Signing.PrivateKey {
        let data = try load(in: directory, name: "client.key", generate: Curve25519.Signing.PrivateKey().rawRepresentation)
        return try Curve25519.Signing.PrivateKey(rawRepresentation: data)
    }

    static func server(in directory: URL) throws -> (NWParameters, Data) {
        let data = try load(in: directory, name: "server.key", generate: P256.Signing.PrivateKey().rawRepresentation)
        let key = try P256.Signing.PrivateKey(rawRepresentation: data)
        let point = key.publicKey.x963Representation
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeyClass: kSecAttrKeyClassPrivate]
        guard let privateKey = SecKeyCreateWithData((point + data) as CFData, attributes as CFDictionary, nil),
              let certificate = try certificate(for: key),
              let identity = SecIdentityCreate(nil, certificate, privateKey),
              let local = sec_identity_create(identity) else { throw LinkError.identity }
        let options = tls()
        sec_protocol_options_set_local_identity(options.securityProtocolOptions, local)
        return (NWParameters(tls: options), Data(SHA256.hash(data: point)))
    }

    static func pinned(to pin: Data) -> NWParameters {
        let options = tls()
        sec_protocol_options_set_verify_block(options.securityProtocolOptions, { _, trust, complete in
            let trust = sec_trust_copy_ref(trust).takeRetainedValue()
            guard SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
                  let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first,
                  let key = SecCertificateCopyKey(leaf),
                  let point = SecKeyCopyExternalRepresentation(key, nil) as Data? else { return complete(false) }
            complete(Data(SHA256.hash(data: point)) == pin)
        }, .global())
        return NWParameters(tls: options)
    }

    private static func tls() -> NWProtocolTLS.Options {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv13)
        sec_protocol_options_set_tls_resumption_enabled(tls.securityProtocolOptions, false)
        return tls
    }

    // Ad hoc builds cannot rely on a stable Keychain signing identity. Publish
    // a fully written, owner-only key atomically, including on concurrent launch.
    private static func load(in directory: URL, name: String, generate: @autoclosure () -> Data) throws -> Data {
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let path = directory.appending(path: name).path
        if !files.fileExists(atPath: path) {
            let temporary = directory.appending(path: UUID().uuidString).path
            let fd = open(temporary, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw LinkError.identity }
            defer { close(fd); unlink(temporary) }
            let bytes = generate()
            guard bytes.withUnsafeBytes({ write(fd, $0.baseAddress, $0.count) }) == bytes.count,
                  link(temporary, path) == 0 || errno == EEXIST else { throw LinkError.identity }
        }
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw LinkError.identity }
        defer { close(fd) }
        var info = stat()
        var bytes = [UInt8](repeating: 0, count: 32)
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o077 == 0,
              info.st_uid == getuid(), info.st_size == 32, read(fd, &bytes, 32) == 32 else { throw LinkError.identity }
        return Data(bytes)
    }

    // Security accepts an in-memory SecIdentity but has no public certificate
    // issuer API. Encode just the fixed X.509 v1 structure for this P-256 key.
    // Trust is exclusively the public key pin, independent of CA roots and DNS.
    private static func certificate(for key: P256.Signing.PrivateKey) throws -> SecCertificate? {
        func der(_ tag: UInt8, _ value: Data) -> Data {
            let n = value.count
            let length: [UInt8]
            switch n {
            case ..<128: length = [UInt8(n)]
            case ..<256: length = [0x81, UInt8(n)]
            default: length = [0x82, UInt8(n >> 8), UInt8(truncatingIfNeeded: n)]
            }
            return Data([tag] + length) + value
        }
        func sequence(_ data: Data) -> Data { der(0x30, data) }
        func bits(_ data: Data) -> Data { der(0x03, Data([0]) + data) }
        let algorithm = sequence(Data([0x06, 8, 0x2a, 0x86, 0x48, 0xce, 0x3d, 4, 3, 2])) // ecdsa-with-SHA256
        let name = sequence(der(0x31, sequence(Data([0x06, 3, 0x55, 4, 3]) + der(0x0c, Data("Conductor".utf8)))))
        let validity = sequence(der(0x17, Data("240101000000Z".utf8)) + der(0x18, Data("21000101000000Z".utf8)))
        let ec = sequence(Data([0x06, 7, 0x2a, 0x86, 0x48, 0xce, 0x3d, 2, 1, // id-ecPublicKey
                                0x06, 8, 0x2a, 0x86, 0x48, 0xce, 0x3d, 3, 1, 7])) // prime256v1
        let subjectKey = sequence(ec + bits(key.publicKey.x963Representation))
        let body = sequence(Data([2, 1, 1]) + algorithm + name + validity + name + subjectKey)
        let signature = try key.signature(for: body).derRepresentation
        return SecCertificateCreateWithData(nil, sequence(body + algorithm + bits(signature)) as CFData)
    }
}

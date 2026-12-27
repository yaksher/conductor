import CryptoKit
import Foundation
import Network

struct MultiplayerLink: Sendable {
    let peerID: String
    let frames: AsyncThrowingStream<Data, Error>
    let send: @Sendable (Data) async throws -> Void
    let close: @Sendable () -> Void
}

struct MultiplayerListener: Sendable {
    let invite: String
    let connections: AsyncThrowingStream<MultiplayerLink, Error>
    let close: @Sendable () -> Void
}

enum LinkError: LocalizedError {
    case invalidInvite, identity, authentication, frame, disconnected, timeout, listen, sshDestination, ssh

    var errorDescription: String? {
        switch self {
        case .invalidInvite: "Invalid multiplayer invite."
        case .identity: "Could not open the private multiplayer identity."
        case .authentication: "Multiplayer authentication failed. Check the host and invite."
        case .frame: "Invalid or oversized multiplayer frame."
        case .disconnected: "The multiplayer connection closed."
        case .timeout: "The multiplayer connection timed out."
        case .listen: "Could not start listening for multiplayer connections."
        case .sshDestination: "Enter an SSH hostname or user@hostname."
        case .ssh: "SSH tunnel failed. Check the saved host key and noninteractive SSH access."
        }
    }
}

enum MultiplayerTransport {
    static let maxFrame = 4 * 1024 * 1024
    static let maxConnections = 16

    static func host(port: UInt16, loopbackOnly: Bool = false,
                     identityDirectory: URL = MultiplayerIdentity.directory) async throws -> MultiplayerListener {
        try Task.checkCancellation()
        let (parameters, pin) = try MultiplayerIdentity.server(in: identityDirectory)
        if loopbackOnly {
            parameters.requiredInterfaceType = .loopback
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .init(rawValue: port)!)
        }
        let server = try LinkServer(parameters: parameters, port: port)
        return try await server.start(pin: pin)
    }

    static func join(invite text: String, host: String? = nil, sshDestination: String? = nil,
                     identityDirectory: URL = MultiplayerIdentity.directory) async throws -> MultiplayerLink {
        try Task.checkCancellation()
        let invite = try MultiplayerInvite(text)
        let tunnel: MultiplayerSSH?
        let endpoint: NWEndpoint
        if let sshDestination {
            guard host == nil else { throw LinkError.sshDestination }
            let ssh = try MultiplayerSSH(destination: sshDestination, port: invite.port)
            tunnel = ssh
            endpoint = try await ssh.endpoint()
        } else {
            tunnel = nil
            let host = host ?? "127.0.0.1"
            guard !host.isEmpty, host.utf8.count <= 255, !host.utf8.contains(0) else { throw LinkError.invalidInvite }
            endpoint = .hostPort(host: .init(host), port: .init(rawValue: invite.port)!)
        }
        return try await connect(invite: invite, to: endpoint, identityDirectory: identityDirectory, tunnel: tunnel)
    }

    static func connect(invite: MultiplayerInvite, to endpoint: NWEndpoint, identityDirectory: URL,
                        tunnel: MultiplayerSSH? = nil) async throws -> MultiplayerLink {
        let identity = try MultiplayerIdentity.client(in: identityDirectory)
        let connection = NWConnection(to: endpoint, using: MultiplayerIdentity.pinned(to: invite.pin))
        let channel = LinkChannel(connection, tunnel: tunnel)
        return try await channel.authenticate {
            let nonce = try await channel.read(32)
            try await channel.write(invite.response(to: nonce, identity: identity))
            guard try await channel.read(1) == Data([1]) else { throw LinkError.authentication }
            return invite.pin.base64EncodedString()
        }
    }
}

/// Listener state and admission (including incomplete handshakes) are confined
/// to the listener queue. An invalid client never terminates the host stream.
private final class LinkServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Conductor.multiplayer.listener")
    private let listener: NWListener
    private let connections = AsyncThrowingStream<MultiplayerLink, Error>.makeStream(
        bufferingPolicy: .bufferingOldest(MultiplayerTransport.maxConnections))
    private var invite: MultiplayerInvite?
    private var active: [ObjectIdentifier: NWConnection] = [:]
    private var closed = false

    init(parameters: NWParameters, port: UInt16) throws {
        listener = try NWListener(using: parameters, on: .init(rawValue: port)!)
    }

    func start(pin: Data) async throws -> MultiplayerListener {
        let (ready, signal) = AsyncThrowingStream<String, Error>.makeStream(bufferingPolicy: .bufferingOldest(1))
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                guard let port = self.listener.port, self.invite == nil else { return }
                let credential = MultiplayerInvite(port: port.rawValue, pin: pin)
                self.invite = credential
                signal.yield(credential.encoded)
                signal.finish()
            case .waiting, .failed, .cancelled:
                signal.finish(throwing: LinkError.listen)
                self.stop(LinkError.listen)
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return connection.cancel() }
            self.accept(connection)
        }
        connections.continuation.onTermination = { [weak self] _ in self?.close() }
        listener.start(queue: queue)
        do {
            var iterator = ready.makeAsyncIterator()
            guard let invite = try await iterator.next() else { throw CancellationError() }
            try Task.checkCancellation()
            return MultiplayerListener(invite: invite, connections: connections.stream, close: { self.close() })
        } catch {
            close()
            throw error
        }
    }

    private func accept(_ connection: NWConnection) {
        guard !closed, let invite, active.count < MultiplayerTransport.maxConnections else {
            return connection.cancel()
        }
        let id = ObjectIdentifier(connection)
        active[id] = connection
        let channel = LinkChannel(connection) { [weak self] in
            self?.queue.async { [weak self] in self?.active[id] = nil }
        }
        Task {
            do {
                let link = try await channel.authenticate {
                    let nonce = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
                    try await channel.write(nonce)
                    let response = try await channel.read(128)
                    let peer = try invite.authenticate(response, challenge: nonce)
                    try await channel.write(Data([1]))
                    return peer
                }
                guard case .enqueued = connections.continuation.yield(link) else { return link.close() }
            } catch {
                connection.forceCancel()
            }
        }
    }

    private func close() { queue.async { self.stop(nil) } }

    private func stop(_ error: Error?) {
        guard !closed else { return }
        closed = true
        listener.cancel()
        for connection in active.values { connection.forceCancel() }
        active.removeAll()
        connections.continuation.finish(throwing: error)
    }

    deinit {
        listener.cancel()
        for connection in active.values { connection.forceCancel() }
        connections.continuation.finish()
    }
}

private final class LinkChannel: Sendable {
    private let connection: NWConnection

    init(_ connection: NWConnection, tunnel: MultiplayerSSH? = nil, onClose: @escaping @Sendable () -> Void = {}) {
        self.connection = connection
        connection.stateUpdateHandler = { [weak connection, tunnel] state in
            // Keep the forward alive only until the connection closes.
            withExtendedLifetime(tunnel) {
                switch state {
                case .waiting, .failed: connection?.forceCancel()
                case .cancelled:
                    connection?.stateUpdateHandler = nil
                    onClose()
                default: break
                }
            }
        }
        connection.start(queue: DispatchQueue(label: "Conductor.multiplayer.link"))
    }

    deinit { connection.forceCancel() }

    func authenticate(_ handshake: @escaping @Sendable () async throws -> String) async throws -> MultiplayerLink {
        let peer = try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                try await Task.sleep(for: .seconds(12))
                throw LinkError.timeout
            }
            group.addTask {
                try await self.cancellable(handshake)
            }
            defer { group.cancelAll() }
            do {
                guard let value = try await group.next() else { throw CancellationError() }
                try Task.checkCancellation()
                return value
            } catch {
                connection.forceCancel()
                try Task.checkCancellation()
                if error as? LinkError == .timeout { throw LinkError.timeout }
                throw LinkError.authentication
            }
        }

        // Pull a frame only when the consumer is ready, so a fast peer is
        // backpressured by TCP rather than accumulating unbounded messages.
        let frames = AsyncThrowingStream<Data, Error>(unfolding: {
            try await self.cancellable {
                let header = try await self.read(4)
                let count = header.reduce(0) { ($0 << 8) | Int($1) }
                guard (1...MultiplayerTransport.maxFrame).contains(count) else { throw LinkError.frame }
                return try await self.read(count)
            }
        })
        return MultiplayerLink(peerID: peer, frames: frames, send: { data in
            guard (1...MultiplayerTransport.maxFrame).contains(data.count) else { throw LinkError.frame }
            var size = UInt32(data.count).bigEndian
            var frame = Data(bytes: &size, count: 4)
            frame.append(data)
            try await self.cancellable { try await self.write(frame) }
        }, close: { self.connection.forceCancel() })
    }

    private func cancellable<T>(_ operation: () async throws -> T) async throws -> T {
        try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                return try await operation()
            } catch {
                connection.forceCancel()
                try Task.checkCancellation()
                throw error
            }
        } onCancel: { connection.forceCancel() }
    }

    func write(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (result: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if error != nil { result.resume(throwing: LinkError.disconnected) }
                else { result.resume() }
            })
        }
    }

    func read(_ count: Int) async throws -> Data {
        var data = Data()
        while data.count < count {
            let remaining = count - data.count
            let chunk: Data = try await withCheckedThrowingContinuation { result in
                connection.receive(minimumIncompleteLength: remaining, maximumLength: remaining) { bytes, _, _, _ in
                    if let bytes, !bytes.isEmpty { result.resume(returning: bytes) }
                    else { result.resume(throwing: LinkError.disconnected) }
                }
            }
            data.append(chunk)
        }
        return data
    }
}

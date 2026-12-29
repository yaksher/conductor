import Foundation

/// Match the principal available from account/read without forwarding any
/// credentials, usage samples or other account state.
struct ProviderPrincipal: Codable, Equatable, Sendable {
    let userID: String?
    let email: String?
    let workspace: String?

    init(_ account: AccountSummary) {
        userID = account.userID
        email = account.email
        workspace = account.workspace
    }
}

/// One capability per host provider lifetime. A fresh host never inherits a
/// previous host's turns or gets to acknowledge its outstanding callbacks.
struct ProviderRequest: Codable, Sendable {
    let session: UUID
    let operation: Operation

    enum Operation: Codable, Sendable {
        case connect(ProviderPrincipal)
        case open(ThreadConfiguration)
        case start(String, DispatchMessage, String, ThreadConfiguration)
        case steer(String, String, DispatchMessage, String)
        case interrupt(String, String)
        case respond(JSONValue, JSONValue)
        case finish(ToolCall, String, Bool)
        case suspend(String)
        case release(String)
        case events
        case stop
    }
}

enum ProviderReply: Codable, Sendable {
    case ok
    case rejected(String)
    case unconfirmed
    case opened(ThreadSession)
    case started(String)
    case events([ProviderEvent])
}

actor ManagementProviders {
    private final class Channel {
        let provider: any InferenceProvider
        var relay: Task<Void, Never>?
        var closing: Task<Void, Never>?
        var lease: Task<Void, Never>?
        var lastPoll = SuspendingClock.now
        var pending: CheckedContinuation<ProviderReply, Error>?
        var deadline: Task<Void, Never>?
        var events = [ProviderEvent]()
        var bytes = 0
        var closed = false

        init(_ provider: any InferenceProvider) { self.provider = provider }

        func wake() {
            guard let pending else { return }
            self.pending = nil
            deadline?.cancel()
            deadline = nil
            pending.resume(returning: .events(events))
            events = []
            bytes = 0
        }
    }

    private let makeProvider: @Sendable () -> any InferenceProvider
    private var channels = [UUID: Channel]()
    private var stopping = false

    init(makeProvider: @escaping @Sendable () -> any InferenceProvider = {
        CodexProvider(transport: CodexTransport(validatingInitialAccount: true))
    }) {
        self.makeProvider = makeProvider
    }

    func call(_ request: ProviderRequest) async throws -> ProviderReply {
        let id = request.session
        guard !stopping else { throw CancellationError() }
        if case .stop = request.operation {
            await close(id)
            return .ok
        }
        if case .connect(let expected) = request.operation {
            guard channels[id] == nil else { throw ConductorError("Duplicate management connection.") }
            let channel = Channel(makeProvider())
            channels[id] = channel
            do {
                try await channel.provider.connect()
                guard let account = try await channel.provider.account(), ProviderPrincipal(account) == expected else {
                    throw ConductorError("The delegated provider is signed in to a different account. Reconnect Codex.")
                }
                guard channels[id] === channel, channel.closing == nil, !stopping else { throw CancellationError() }
            } catch {
                await close(id)
                throw error
            }
            channel.relay = Task { [weak self, stream = channel.provider.events] in
                for await event in stream {
                    guard !Task.isCancelled, let self else { return }
                    await self.enqueue(event, id: id)
                }
                if !Task.isCancelled { await self?.didDisconnect(id) }
            }
            // Host loss tears down the whole generation immediately. Also
            // reap a single abandoned stream while its host remains alive.
            channel.lease = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(20), clock: .suspending) }
                    catch { return }
                    guard let self, await self.alive(id) else { return }
                }
            }
            return .ok
        }
        guard let channel = channels[id], channel.closing == nil else { throw ConductorError("Management connection expired.") }
        let provider = channel.provider
        switch request.operation {
        case .connect, .stop: throw ConductorError("Invalid management request.")
        case .events:
            guard channel.pending == nil else { throw ConductorError("Another provider reader is already attached.") }
            channel.lastPoll = .now
            return try await withCheckedThrowingContinuation { continuation in
                channel.pending = continuation
                if !channel.events.isEmpty { channel.wake(); return }
                if channel.closed {
                    channel.pending = nil
                    continuation.resume(throwing: ConductorError("The delegated Codex connection closed."))
                    return
                }
                channel.deadline = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(10)) } catch { return }
                    await self?.wake(id)
                }
            }
        case .open(let config):
            try Self.check(config)
            return .opened(try await provider.open(config))
        case .start(let thread, let message, let prompt, let config):
            try Self.check(config)
            do { return .started(try await provider.start(thread: thread, message: message, prompt: prompt, config: config)) }
            catch { return try Self.rejection(error) }
        case .steer(let thread, let turn, let message, let prompt):
            do { try await provider.steer(thread: thread, turn: turn, message: message, prompt: prompt) }
            catch { return try Self.rejection(error) }
        case .interrupt(let thread, let turn): try await provider.interrupt(thread: thread, turn: turn)
        case .respond(let id, let result): try await provider.respond(id, result: result)
        case .finish(let call, let text, let success): try await provider.finish(call, text: text, success: success)
        case .suspend(let thread): await provider.suspend(thread: thread)
        case .release(let thread): await provider.release(thread: thread)
        }
        return .ok
    }

    private static func rejection(_ error: Error) throws -> ProviderReply {
        // A typed delivery failure concerns this mutation alone. The shared
        // management channel can still serve other threads.
        if error is UnconfirmedDelivery { return .unconfirmed }
        // Only a JSON-RPC error is evidence the provider rejected the turn.
        // A timeout, malformed reply or lost pipe may follow a successful write.
        guard case CodexTransportError.rpc = error else { throw error }
        return .rejected(error.localizedDescription)
    }

    private static func check(_ config: ThreadConfiguration) throws {
        guard config.agent.role != .conductor, config.agent.id != Agent.mainID else {
            throw ConductorError("The conductor runs on the project host.")
        }
    }

    private func alive(_ id: UUID) async -> Bool {
        guard let channel = channels[id] else { return false }
        if channel.lastPoll.duration(to: .now) < .seconds(45) { return true }
        await close(id)
        return false
    }

    private func wake(_ id: UUID) { channels[id]?.wake() }

    private func didDisconnect(_ id: UUID) {
        guard let channel = channels[id], !channel.closed else { return }
        enqueue(.disconnected("The delegated Codex connection closed."), id: id)
    }

    // Only one ordered reader per connection. Never drop an approval, tool
    // call or terminal event and silently continue from a partial stream.
    private func enqueue(_ event: ProviderEvent, id: UUID) {
        guard let channel = channels[id], !channel.closed else { return }
        if case .disconnected = event { channel.closed = true }
        if let count = try? DaemonRPC.encode(event).count,
           channel.events.count < 4096, channel.bytes + count <= 12 * 1024 * 1024 {
            channel.events.append(event)
            channel.bytes += count
        } else {
            channel.closed = true
            channel.events = [.disconnected("The delegated Codex event stream exceeded its limit.")]
            channel.relay?.cancel()
        }
        channel.wake()
    }

    private func close(_ id: UUID) async {
        guard let channel = channels[id] else { return }
        if let closing = channel.closing { await closing.value; return }
        let closing = Task { await channel.provider.stop() }
        channel.closing = closing
        channel.relay?.cancel()
        channel.lease?.cancel()
        channel.deadline?.cancel()
        channel.pending?.resume(throwing: CancellationError())
        channel.pending = nil
        await closing.value
        channels[id] = nil
    }

    func stop() async {
        stopping = true
        await withTaskGroup(of: Void.self) { group in
            for id in channels.keys { group.addTask { await self.close(id) } }
        }
    }
}

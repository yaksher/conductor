import Foundation

/// The engine sees one provider stream. The conductor and account endpoints
/// stay local. All other roles share a second app-server owned by management.
actor HostProviderRouter: InferenceProvider {
    typealias Invoke = @Sendable (ProviderRequest) async throws -> ProviderReply

    private enum Source: Equatable, Sendable {
        case host
        case management(UUID)

        // Both app-servers may issue request 1 concurrently. Preserve the JSON
        // type too, since 1 and "1" are distinct RPC identifiers.
        var prefix: String {
            switch self {
            case .host: "host/"
            case .management(let session): "management/\(session)/"
            }
        }

        func wrap(_ id: JSONValue) -> JSONValue { .string(prefix + id.compact) }

        func unwrap(_ id: JSONValue) -> JSONValue? {
            guard let text = id.string, text.hasPrefix(prefix),
                  let raw = try? JSONDecoder().decode(JSONValue.self, from: Data(text.dropFirst(prefix.count).utf8)),
                  raw.string != nil || raw.int != nil else { return nil }
            return raw
        }
    }

    private struct Owner {
        let source: Source
        let agent: String
    }

    private struct Remote {
        let id: UUID
        let connected: Task<Void, Error>
        var reader: Task<Void, Never>?
    }

    nonisolated let events: AsyncStream<ProviderEvent>
    private let sink: AsyncStream<ProviderEvent>.Continuation
    private let local: any InferenceProvider
    private let invoke: Invoke
    private var relay: Task<Void, Never>?
    private var remote: Remote?
    private var principal: ProviderPrincipal?
    private var retirement: (id: UUID, task: Task<Void, Error>)?
    private var threads = [String: Owner]()
    // Keep release routing while suppressing callbacks from parked coordinators.
    private var parked = [String: Owner]()
    private var stopped = false

    init(local: any InferenceProvider = CodexProvider(), invoke: @escaping Invoke = {
        try await DaemonRPC.call(.management, "provider.call", $0)
    }) {
        (events, sink) = AsyncStream.makeStream()
        self.local = local
        self.invoke = invoke
    }

    deinit {
        relay?.cancel()
        remote?.reader?.cancel()
        sink.finish()
    }

    func connect() async throws {
        try await local.connect()
        guard !stopped else { throw CancellationError() }
        relay = Task { [weak self, stream = local.events] in
            for await event in stream {
                guard !Task.isCancelled, let self else { return }
                await self.accept(event, from: .host)
            }
        }
    }

    func account() async throws -> AccountSummary? {
        let account = try await local.account()
        let next = account.map(ProviderPrincipal.init)
        if next != principal, let remote { disconnected(remote.id) }
        principal = next
        return account
    }
    func limits() async throws -> LimitReport { try await local.limits() }
    func dailyUsage() async throws -> [DailyTokens]? { try await local.dailyUsage() }
    func models() async throws -> [ModelOption] { try await local.models() }
    func login() async throws -> URL { try await local.login() }
    func cancelLogin() async throws { try await local.cancelLogin() }

    /// Start lazily and share the in-flight connection across concurrent opens.
    /// A closed connection can only be replaced on a fresh open. No mutation
    /// is replayed when its reply may have been lost.
    private func management() async throws -> UUID {
        if let retirement {
            do { try await retirement.task.value }
            catch {
                // Stop is idempotent. Fence the old process even if its first
                // acknowledgement was lost before opening a new connection.
                _ = try await invoke(.init(session: retirement.id, operation: .stop))
            }
            if self.retirement?.id == retirement.id { self.retirement = nil }
        }
        guard !stopped else { throw CancellationError() }
        guard let principal else { throw ConductorError("Reconnect your ChatGPT account before dispatching.") }
        if remote == nil {
            let id = UUID()
            let connected = Task { [invoke] in
                guard case .ok = try await invoke(.init(session: id, operation: .connect(principal))) else {
                    throw ConductorError("Invalid management handshake.")
                }
            }
            remote = Remote(id: id, connected: connected)
        }
        guard let session = remote else { throw CancellationError() }
        do { try await session.connected.value }
        catch {
            disconnected(session.id)
            throw error
        }
        guard remote?.id == session.id, !stopped else { throw CancellationError() }
        if remote?.reader == nil {
            remote?.reader = Task { [weak self, invoke, id = session.id] in
                do {
                    while !Task.isCancelled {
                        guard case .events(let batch) = try await invoke(.init(session: id, operation: .events)),
                              let self, !Task.isCancelled else { break }
                        for event in batch { await self.accept(event, from: .management(id)) }
                    }
                } catch { /* Lost provider events cannot be safely replayed. */ }
                if !Task.isCancelled { await self?.disconnected(id) }
            }
        }
        return session.id
    }

    private func disconnected(_ id: UUID) {
        guard remote?.id == id else { return }
        remote?.reader?.cancel()
        remote = nil
        // Let the engine fail just the affected runs and preserve the
        // conductor's ephemeral conversation and pending approvals.
        let affected = threads.compactMap { $0.value.source == .management(id) ? $0.key : nil }
        for thread in affected { threads[thread] = nil }
        parked = parked.filter { $0.value.source != .management(id) }
        if !affected.isEmpty { sink.yield(.unconfirmed(affected)) }
        retirement = (id, Task { [invoke] in
            _ = try await invoke(.init(session: id, operation: .stop))
        })
    }

    private func confirmed(_ id: UUID, _ operation: ProviderRequest.Operation) async throws -> ProviderReply {
        let result: ProviderReply
        do { result = try await call(id, operation) }
        catch {
            disconnected(id)
            throw UnconfirmedDelivery()
        }
        switch (operation, result) {
        case (_, .unconfirmed): throw UnconfirmedDelivery()
        case (_, .rejected(let message)): throw ConductorError(message)
        case (.start, .started), (.steer, .ok): return result
        default:
            disconnected(id)
            throw UnconfirmedDelivery()
        }
    }

    private func call(_ id: UUID, _ operation: ProviderRequest.Operation) async throws -> ProviderReply {
        guard remote?.id == id else { throw ConductorError("The delegated provider is no longer connected.") }
        let result = try await invoke(.init(session: id, operation: operation))
        guard remote?.id == id else { throw ConductorError("The delegated provider disconnected.") }
        return result
    }

    func open(_ config: ThreadConfiguration) async throws -> ThreadSession {
        guard !stopped else { throw CancellationError() }
        let session: ThreadSession
        let source: Source
        if config.agent.role == .conductor {
            guard config.agent.id == Agent.mainID else { throw ConductorError("Invalid conductor identity.") }
            source = .host
            session = try await local.open(config)
        } else {
            let id = try await management()
            source = .management(id)
            guard case .opened(let opened) = try await call(id, .open(config.forManagement)) else {
                throw ConductorError("Invalid delegated thread reply.")
            }
            session = opened
        }
        guard !stopped else { throw CancellationError() }
        if let existing = threads[session.id] ?? parked[session.id], existing.source != source || existing.agent != config.agent.id {
            throw ConductorError("The provider thread belongs to another agent.")
        }
        parked[session.id] = nil
        threads[session.id] = Owner(source: source, agent: config.agent.id)
        return session
    }

    private func source(_ thread: String) throws -> Source {
        guard let owner = threads[thread] else { throw ConductorError("The provider thread is no longer open.") }
        return owner.source
    }

    func start(thread: String, message: DispatchMessage, prompt: String, config: ThreadConfiguration) async throws -> String {
        guard threads[thread]?.agent == config.agent.id else { throw ConductorError("The provider thread changed.") }
        switch try source(thread) {
        case .host: return try await local.start(thread: thread, message: message, prompt: prompt, config: config)
        case .management(let id):
            guard case .started(let turn) = try await confirmed(id, .start(thread, message, prompt, config.forManagement)) else {
                throw ConductorError("Invalid delegated turn reply.")
            }
            return turn
        }
    }

    func steer(thread: String, turn: String, message: DispatchMessage, prompt: String) async throws {
        switch try source(thread) {
        case .host: try await local.steer(thread: thread, turn: turn, message: message, prompt: prompt)
        case .management(let id): _ = try await confirmed(id, .steer(thread, turn, message, prompt))
        }
    }

    func interrupt(thread: String, turn: String) async throws {
        switch try source(thread) {
        case .host: try await local.interrupt(thread: thread, turn: turn)
        case .management(let id): _ = try await call(id, .interrupt(thread, turn))
        }
    }

    func respond(_ request: JSONValue, result: JSONValue) async throws {
        if let raw = Source.host.unwrap(request) {
            try await local.respond(raw, result: result)
        } else if let id = remote?.id, let raw = Source.management(id).unwrap(request) {
            _ = try await call(id, .respond(raw, result))
        } else { throw ConductorError("The provider request expired.") }
    }

    func finish(_ tool: ToolCall, text: String, success: Bool) async throws {
        let source = try source(tool.threadID)
        guard let raw = source.unwrap(tool.id) else { throw ConductorError("The tool request expired.") }
        var original = tool
        original.id = raw
        switch source {
        case .host: try await local.finish(original, text: text, success: success)
        case .management(let id): _ = try await call(id, .finish(original, text, success))
        }
    }

    func suspend(thread: String) async {
        guard let owner = threads.removeValue(forKey: thread) else { return }
        parked[thread] = owner
        switch owner.source {
        case .host: await local.suspend(thread: thread)
        case .management(let id): _ = try? await call(id, .suspend(thread))
        }
    }

    func release(thread: String) async {
        guard let owner = threads.removeValue(forKey: thread) ?? parked.removeValue(forKey: thread) else { return }
        switch owner.source {
        case .host: await local.release(thread: thread)
        case .management(let id): _ = try? await call(id, .release(thread))
        }
    }

    private func accept(_ event: ProviderEvent, from source: Source) async {
        guard !stopped else { return }
        if case .management(let id) = source, remote?.id != id { return }
        switch event {
        case .unconfirmed(let ids):
            // A management endpoint cannot invalidate host-owned threads.
            guard source == .host else { return }
            let affected = ids.filter { threads[$0]?.source == .host }
            if !affected.isEmpty { sink.yield(.unconfirmed(affected)) }
            return
        case .disconnected:
            if case .management(let id) = source { disconnected(id); return }
        case .accountChanged, .loginEnded:
            principal = nil
            sink.yield(source == .host ? event : .accountChanged)
            if let remote { disconnected(remote.id) }
            return
        case .limits:
            guard source == .host else { return }
        case .threadClosed(let thread):
            if parked[thread]?.source == source { parked[thread] = nil }
            guard threads[thread]?.source == source else { return }
            threads[thread] = nil
        case .started(let thread, _), .rerouted(let thread, _, _), .ended(let thread, _, _),
             .item(let thread, _), .append(let thread, _, _, _, _), .usage(let thread, _, _):
            guard threads[thread]?.source == source else { return }
        case .approval(let request):
            let id = source.wrap(request.id)
            guard let thread = request.threadID, threads[thread]?.source == source,
                  let scoped = Approval(id: id, method: request.method, params: request.params, item: request.item) else {
                try? await respond(id, result: request.denial)
                return
            }
            sink.yield(.approval(scoped))
            return
        case .resolved(let id):
            sink.yield(.resolved(source.wrap(id)))
            return
        case .tool(var tool):
            guard threads[tool.threadID]?.source == source else {
                let error = "This thread is outside the provider's scope."
                switch source {
                case .host: try? await local.finish(tool, text: error, success: false)
                case .management(let id): _ = try? await call(id, .finish(tool, error, false))
                }
                return
            }
            tool.id = source.wrap(tool.id)
            sink.yield(.tool(tool))
            return
        }
        sink.yield(event)
    }

    func stop() async {
        guard !stopped else { return }
        stopped = true
        relay?.cancel()
        sink.finish()
        threads.removeAll()
        parked.removeAll()
        let session = remote
        remote = nil
        session?.reader?.cancel()
        async let localStop: Void = local.stop()
        if let session {
            _ = try? await invoke(.init(session: session.id, operation: .stop))
        }
        _ = try? await retirement?.task.value
        await localStop
    }
}

private extension ThreadConfiguration {
    /// Only the host needs unsent messages and active dispatch state.
    var forManagement: Self {
        var value = self
        value.agent.queue = []
        value.agent.run = nil
        return value
    }
}

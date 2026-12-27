import Foundation

/// One reader per hosted engine. Every view has an independent cursor and can
/// disappear without leaving a subscription or a pending mutation on the host.
actor HostProjectRPC {
    private let registry: HostRegistry
    private var feeds = [String: ProjectFeed]()

    init(registry: HostRegistry) { self.registry = registry }

    // Keep JSON work and slow requests (for example joining a multiplayer
    // session) off the actor that registers projects.
    nonisolated func handle(_ method: String, _ payload: Data) async throws -> Data {
        switch method {
        case "project.open":
            let request = try DaemonRPC.decode(ProjectOpen.self, from: payload)
            let root = request.root
            guard root.isFileURL, root.host?.isEmpty != false, root.path.hasPrefix("/"),
                  !root.path.utf8.contains(0) else { throw ConductorError("Choose a local project folder.") }
            let location = ProjectLocation(root: root)
            guard location.id == root.path else { throw ConductorError("The project folder changed. Open it again.") }
            let engine = try await registry.open(location, initialPrompts: request.initialPrompts ?? .defaults,
                                                initialMaxWorkers: request.initialMaxWorkers ?? ProjectSettings.defaultMaxWorkers,
                                                initialMaxCoordinators: request.initialMaxCoordinators ?? ProjectSettings.defaultMaxCoordinators,
                                                initialMaxSubagents: request.initialMaxSubagents ?? ProjectSettings.defaultMaxSubagents)
            let feed = await attach(engine)
            return try await DaemonRPC.encode(engine.attachment(generation: feed.generation))
        case "project.call":
            let call = try DaemonRPC.decode(ProjectCall.self, from: payload)
            let engine = try await registry.engine(call.projectID)
            _ = try await existingFeed(for: engine, generation: call.generation)
            return try await DaemonRPC.encode(call.request.execute(on: engine))
        case "project.events":
            let poll = try DaemonRPC.decode(ProjectPoll.self, from: payload)
            let engine = try await registry.engine(poll.projectID)
            let feed = try await existingFeed(for: engine, generation: poll.cursor.generation)
            if let batch = try await feed.replay.poll(after: poll.cursor) {
                return try DaemonRPC.encode(batch)
            }
            let fresh = await engine.attachment(generation: feed.generation)
            return try DaemonRPC.encode(ProjectUpdates(cursor: fresh.cursor, events: [.resync(fresh.snapshot)]))
        default: throw ConductorError("Unknown project operation.")
        }
    }

    private func attach(_ engine: ProjectEngine) -> ProjectFeed {
        if let feed = feeds[engine.location.id], feed.engine === engine { return feed }
        let feed = ProjectFeed(engine)
        feeds[engine.location.id] = feed
        return feed
    }

    private func existingFeed(for engine: ProjectEngine, generation: UUID) throws -> ProjectFeed {
        guard let feed = feeds[engine.location.id], feed.engine === engine, feed.generation == generation else {
            throw ConductorError("The project host changed. Reconnect before trying again.")
        }
        return feed
    }
}

// Desktop calls always enter through the local engine's scoped API. Sharing
// remains a separate desktop-only command outside the peer request type.
extension HumanChatRequest {
    func execute(on engine: ProjectEngine, scope: String) async throws -> HumanChatResponse {
        switch self {
        case .directory:
            return .directory(try await engine.humanChatDirectory(scope: scope))
        case let .messages(channel, before, limit):
            guard (1...50).contains(limit) else { throw ConductorError("Choose a chat page size between 1 and 50.") }
            return .messages(try await engine.humanChatMessages(scope: scope, channelID: channel,
                                                               before: before, limit: limit))
        case .create(let name):
            return .channel(try await engine.createHumanChatChannel(scope: scope, name: name))
        case let .send(channel, text, id):
            return .message(try await engine.sendHumanChatMessage(scope: scope, channelID: channel, text: text, id: id))
        }
    }
}

private extension ProjectEngine {
    func attachment(generation: UUID) -> ProjectAttachment {
        .init(snapshot: snapshot(), cursor: .init(generation: generation, sequence: eventSequence))
    }
}

private final class ProjectFeed: Sendable {
    let generation = UUID()
    let engine: ProjectEngine
    let replay = ProjectReplay()
    private let reader: Task<Void, Never>

    init(_ engine: ProjectEngine) {
        self.engine = engine
        reader = Task.detached { [events = engine.events, replay] in
            for await event in events {
                guard !Task.isCancelled else { break }
                await replay.append(event)
            }
            await replay.finish()
        }
    }

    deinit { reader.cancel() }
}

/// Hold a short sliding window, never the full project history. A client that
/// fell out of the window gets one new snapshot and reloads its visible pages.
actor ProjectReplay {
    private var sequence: Int64 = 0
    private var buffer: [(event: ProjectEvent, size: Int)] = []
    private var bytes = 0
    private var ended = false
    private var waiters = [UUID: (after: Int64, wake: CheckedContinuation<Void, Never>)]()

    func append(_ event: ProjectEvent) {
        sequence += 1
        // Bound replay by both bytes and count. Keep the newest event alone if
        // a large project snapshot is bigger than the normal replay budget.
        let size = (try? DaemonRPC.encode(event).count) ?? 0
        bytes += size
        buffer.append((event, size))
        while buffer.count > 1 && (buffer.count > 128 || bytes > 8 * 1024 * 1024) {
            bytes -= buffer.removeFirst().size
        }
        for (id, waiter) in waiters where waiter.after < sequence { wake(id) }
    }

    func finish() {
        ended = true
        for id in waiters.keys { wake(id) }
    }

    func poll(after cursor: ProjectCursor, timeout: Duration = .seconds(15)) async throws -> ProjectUpdates? {
        // The initial cursor may be ahead while the stream reader catches up
        // with events already reflected in the attachment's snapshot.
        if !ended && cursor.sequence >= sequence {
            let id = UUID()
            let timer = Task {
                do { try await Task.sleep(for: timeout); wake(id) } catch {}
            }
            defer { timer.cancel() }
            await withTaskCancellationHandler {
                await withCheckedContinuation { waiters[id] = (cursor.sequence, $0) }
            } onCancel: {
                Task { await self.wake(id) }
            }
        }
        try Task.checkCancellation()
        guard !ended else { throw ConductorError("The project host is closing.") }
        guard cursor.sequence >= sequence - Int64(buffer.count) else { return nil }
        let count = Int(max(0, sequence - cursor.sequence))
        let next = ProjectCursor(generation: cursor.generation, sequence: max(sequence, cursor.sequence))
        return ProjectUpdates(cursor: next, events: buffer.suffix(count).map(\.event))
    }

    private func wake(_ id: UUID) { waiters.removeValue(forKey: id)?.wake.resume() }
}

import Foundation

extension ProjectEngine {
    public func hostMultiplayer(name: String, port: UInt16 = 0, loopbackOnly: Bool = false) async throws {
        try writable()
        let name = try Self.machineName(name)
        guard multiplayer.status.mode == .solo, !multiplayer.hosting else {
            throw ConductorError("Leave the current session before hosting.")
        }
        multiplayer.hosting = true
        let generation = multiplayer.generation
        defer { if multiplayer.generation == generation { multiplayer.hosting = false } }
        let listener = try await MultiplayerTransport.host(port: port, loopbackOnly: loopbackOnly)
        guard !closing, multiplayer.generation == generation else { listener.close(); throw CancellationError() }
        try startHosting(listener, name: name)
    }

    func startHosting(_ listener: MultiplayerListener, name: String) throws {
        guard state.participation == nil, multiplayer.status.mode == .solo else {
            listener.close()
            throw ConductorError("Detach from the remote project before hosting.")
        }
        if state.hostedProject == nil {
            state.hostedProject = UUID().uuidString.lowercased()
            do { try journal.save(state) } catch { listener.close(); throw error }
        }
        multiplayer.listener = listener
        multiplayer.status.mode = .hosting
        multiplayer.status.invite = listener.invite
        multiplayer.status.name = name
        let generation = multiplayer.generation
        multiplayer.accept = Task { [weak self] in
            var reason = "The multiplayer listener closed."
            do {
                for try await link in listener.connections {
                    guard let self else { link.close(); return }
                    await self.accept(link, generation: generation)
                }
            } catch { reason = error.localizedDescription }
            await self?.listenerEnded(generation, reason)
        }
        publish()
    }

    private func listenerEnded(_ generation: UUID, _ reason: String) {
        guard multiplayer.generation == generation else { return }
        closeMultiplayer(reason)
        issue(reason)
        publish()
    }

    private func accept(_ link: MultiplayerLink, generation: UUID) {
        let machine = MultiplayerRuntime.machineID(link.peerID)
        guard multiplayer.generation == generation, multiplayer.status.mode == .hosting,
              multiplayer.channels[machine] == nil, multiplayer.channels.count < 16 else {
            link.close()
            return
        }
        attach(link, machine: machine)
    }

    public func joinMultiplayer(invite: String, name: String, host: String? = nil,
                                sshDestination: String? = nil) async throws {
        let generation = try prepareJoin(name: name)
        do {
            let attempt = Task { try await MultiplayerTransport.join(invite: invite, host: host, sshDestination: sshDestination) }
            multiplayer.connecting = attempt
            let link = try await attempt.value
            guard generation == multiplayer.generation else { link.close(); throw CancellationError() }
            multiplayer.connecting = nil
            try await join(link)
        } catch {
            if generation == multiplayer.generation {
                closeMultiplayer(error.localizedDescription)
                publish()
            }
            throw error
        }
    }

    @discardableResult func prepareJoin(name: String) throws -> UUID {
        try writable()
        let name = try Self.machineName(name)
        guard [.solo, .disconnected].contains(multiplayer.status.mode), !multiplayer.hosting,
              snapshot().activeCount == 0, state.remoteJobs?.isEmpty != false else {
            throw ConductorError("Stop active turns and finish hosted assignments before joining.")
        }
        multiplayer.status.mode = .joining
        multiplayer.status.name = name
        multiplayer.status.error = nil
        multiplayer.status.syncStatus = "Connecting…"
        publish()
        return multiplayer.generation
    }

    func join(_ link: MultiplayerLink) async throws {
        attach(link, machine: "host")
        try send(.hello(version: 1, name: multiplayer.status.name), to: "host")
        try await waitForJoin()
    }

    func waitForJoin() async throws {
        try await withCheckedThrowingContinuation { multiplayer.joining = $0 }
    }

    public func disconnectMultiplayer() async {
        closeMultiplayer()
        publish()
    }

    public func leaveMultiplayer() async {
        closeMultiplayer()
        if state.participation != nil {
            do {
                let localTickets = try ticketStore.load()
                var next = state
                next.participation = nil
                try journal.save(next)
                state = next
                tickets = localTickets
                ticketByID = Dictionary(uniqueKeysWithValues: tickets.map { ($0.id, $0) })
                multiplayer.status = .init()
                reconcileTicketQueues()
            } catch { issue(error.localizedDescription) }
        }
        publish()
        pump()
    }

    func closeMultiplayer(_ reason: String? = nil) {
        let previous = multiplayer
        multiplayer = .init()
        humanChatRevision = 0
        try? journal.cache([MultiplayerAgent](), as: "agents")
        multiplayer.status.error = reason
        previous.connecting?.cancel()
        previous.accept?.cancel()
        previous.listener?.close()
        for channel in previous.channels.values { channel.close() }
        previous.joining?.resume(throwing: ConductorError(reason ?? "The connection closed."))
        if let session = state.participation {
            multiplayer.status.mode = .disconnected
            multiplayer.status.name = session.name
            multiplayer.status.machineID = session.machineID
            multiplayer.status.isRemote = true
            if !closing {
                // In-progress work needs local review. Do not silently rerun an
                // uncertain turn on reconnect or wake the local conductor.
                for agent in state.agents.values where agent.multiplayerSession == session.key && agent.run != nil {
                    state.agents[agent.id]?.pausedByButton = nil
                    state.agents[agent.id]?.paused = true
                    requestInterrupt(agent.id)
                }
                checkpoint()
            }
        }
    }

    static func machineName(_ name: String) throws -> String {
        let text = name.trimmed
        guard !text.isEmpty, text.utf8.count <= 100, text.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw ConductorError("Enter a single-line machine name up to 100 bytes.")
        }
        return text
    }

    func mayRun(_ agent: Agent) -> Bool {
        switch multiplayer.status.mode {
        case .solo, .hosting: return agent.multiplayerSession == nil
        case .joining, .disconnected: return false
        case .joined:
            guard let key = state.participation?.key, agent.multiplayerSession == key else { return false }
            return Self.remoteRole(agent.role) || (agent.role == .subagent && !agent.isConductorHelper)
        }
    }

    static func remoteRole(_ role: AgentRole) -> Bool { role == .worker }

    var isClient: Bool { state.participation != nil || multiplayer.status.mode == .joining }

    private func attach(_ link: MultiplayerLink, machine: String) {
        let (stream, pipe) = AsyncStream<MultiplayerFrame>.makeStream(bufferingPolicy: .bufferingOldest(128))
        let channel = MultiplayerChannel(link, outgoing: pipe)
        let id = channel.id
        multiplayer.channels[machine] = channel
        channel.writer = Task.detached { [weak self] in
            do {
                let encoder = JSONEncoder()
                for await frame in stream {
                    try Task.checkCancellation()
                    try await link.send(encoder.encode(frame.packet))
                    if let data = frame.data {
                        for index in stride(from: 0, to: data.count, by: 512 * 1024) {
                            try Task.checkCancellation()
                            try await link.send(data.subdata(in: index..<min(index + 512 * 1024, data.count)))
                        }
                        await self?.sent(data.count, to: machine, link: id)
                    }
                }
            } catch { await self?.linkEnded(machine, id, error.localizedDescription) }
        }
        channel.reader = Task { [weak self] in
            var reason = "The multiplayer connection closed."
            do {
                for try await data in link.frames {
                    guard !Task.isCancelled, let self else { return }
                    try await self.receive(data, from: machine, link: id)
                }
            } catch { reason = error.localizedDescription }
            await self?.linkEnded(machine, id, reason)
        }
        armJoinTimeout(for: machine)
    }

    func armJoinTimeout(for machine: String) {
        guard let channel = multiplayer.channels[machine] else { return }
        let id = channel.id
        channel.timeout?.cancel()
        channel.timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(90)) } catch { return }
            await self?.linkEnded(machine, id, "Timed out synchronizing the project.")
        }
    }

    private func sent(_ count: Int, to machine: String, link: UUID) {
        if let channel = multiplayer.channels[machine], channel.id == link { channel.transferBytes -= count }
    }

    func linkEnded(_ machine: String, _ id: UUID, _ reason: String) {
        guard let channel = multiplayer.channels[machine], channel.id == id else { return }
        if machine == "host" {
            closeMultiplayer(reason)
        } else {
            multiplayer.channels.removeValue(forKey: machine)?.close()
            if let index = multiplayer.status.peers.firstIndex(where: { $0.id == machine }) {
                multiplayer.status.peers[index].connected = false
            }
            multiplayer.status.error = reason
        }
        publish()
    }

    func send(_ packet: MultiplayerPacket, data: Data? = nil, to machine: String) throws {
        guard let channel = multiplayer.channels[machine] else { throw ConductorError("Machine is disconnected.") }
        channel.transferBytes += data?.count ?? 0
        guard channel.transferBytes <= 128 * 1024 * 1024,
              case .enqueued = channel.outgoing.yield(.init(packet: packet, data: data)) else {
            let error = ConductorError("The multiplayer send queue is full. Reconnect to resynchronize.")
            linkEnded(machine, channel.id, error.message)
            throw error
        }
    }

    func request(_ operation: MultiplayerRequest, from machine: String) async throws -> String {
        guard let channel = multiplayer.channels[machine], channel.requests.count < 64 else {
            throw ConductorError("The machine is disconnected or busy.")
        }
        let id = UUID()
        let link = channel.id
        let deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(120)) } catch { return }
            await self?.linkEnded(machine, link, "Multiplayer request timed out. Check the project before retrying.")
        }
        defer { deadline.cancel() }
        return try await withCheckedThrowingContinuation { continuation in
            do {
                try send(.request(id, operation), to: machine)
                channel.requests[id] = continuation
            } catch { continuation.resume(throwing: error) }
        }
    }
}

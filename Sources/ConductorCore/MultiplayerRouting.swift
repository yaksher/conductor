import Foundation

extension ProjectEngine {
    var localPresence: MultiplayerDirectory {
        let status = multiplayer.status
        let peer = MultiplayerPeer(id: status.machineID, name: status.name, connected: true,
                                   capacity: state.settings.maxWorkers, active: state.liveWorkers, supportsHumanChat: true)
        let agents = state.orderedAgents.filter { !$0.retired && mayRun($0) }.map {
            MultiplayerAgent($0, machine: status.machineID, workspace: state.workspace(for: $0))
        }
        return MultiplayerDirectory(peers: [peer], agents: agents)
    }

    private var sharedDirectory: MultiplayerDirectory {
        var directory = localPresence
        directory.peers += multiplayer.status.peers
        directory.agents += multiplayer.status.agents
        return directory
    }

    func broadcast(_ packet: MultiplayerPacket) {
        guard multiplayer.status.mode == .hosting else { return }
        for (machine, channel) in multiplayer.channels where channel.caughtUp {
            try? send(packet, to: machine)
        }
    }

    func publishMultiplayer() {
        switch multiplayer.status.mode {
        case .hosting:
            let directory = sharedDirectory
            if directory != multiplayer.lastDirectory {
                multiplayer.lastDirectory = directory
                try? journal.cache(multiplayer.status.agents, as: "agents")
                broadcast(.directory(directory))
            }
            if tickets != multiplayer.lastTickets {
                multiplayer.lastTickets = tickets
                broadcast(.tickets(tickets))
            }
        case .joined:
            let directory = localPresence
            if directory != multiplayer.lastDirectory {
                multiplayer.lastDirectory = directory
                try? send(.presence(directory.peers[0], directory.agents), to: "host")
            }
        default: break
        }
    }

    func receive(_ data: Data, from machine: String, link: UUID) async throws {
        try writable()
        guard let channel = multiplayer.channels[machine], channel.id == link else { throw CancellationError() }
        if var incoming = channel.receiving {
            channel.receiving = nil
            guard !data.isEmpty, data.count <= min(512 * 1024, incoming.count - incoming.data.count) else {
                throw ConductorError("Invalid Git transfer length.")
            }
            incoming.data.append(data)
            if incoming.data.count == incoming.count {
                try await importGit(.init(commit: incoming.commit, data: incoming.data), workspace: incoming.workspace,
                                    machine: machine, link: link)
            } else { channel.receiving = incoming }
            return
        }
        let packet = try JSONDecoder().decode(MultiplayerPacket.self, from: data)
        let hosting = multiplayer.status.mode == .hosting
        let invalid = ConductorError("Unexpected multiplayer message. Check that both apps use the same version.")
        switch packet {
        case let .hello(version, name) where hosting:
            guard version == 1, channel.name == nil, let project = state.hostedProject else { throw invalid }
            channel.name = try Self.machineName(name)
            channel.timeout?.cancel()
            try send(.welcome(version: 1, machine: machine, project: project, name: multiplayer.status.name,
                              settings: SharedProjectSettings(state.settings)), to: machine)
        case let .welcome(version, id, project, name, settings) where !hosting:
            guard version == 1, channel.name == nil, multiplayer.status.mode == .joining,
                  id.hasPrefix("m-"), id.count == 26, id.dropFirst(2).allSatisfy(\.isHexDigit),
                  UUID(uuidString: project) != nil else { throw invalid }
            channel.name = try Self.machineName(name)
            let session = Participation(host: channel.link.peerID, project: project, machineID: id, name: multiplayer.status.name)
            if let current = state.participation, current.key != session.key {
                throw ConductorError("This invite belongs to another project. Detach before switching hosts.")
            }
            let offer = SettingsOffer(participation: session, hostName: name, local: SharedProjectSettings(state.settings),
                                      incoming: settings)
            if state.multiplayerChoices?[session.key] != nil {
                try acceptOffer(offer, choice: nil)
            } else {
                channel.timeout?.cancel()
                multiplayer.offer = offer
                multiplayer.status.syncStatus = "Review project settings"
                multiplayer.status.settingsReview = offer.review
                multiplayer.joining?.resume()
                multiplayer.joining = nil
                publish()
            }
        case let .history(cursor) where hosting:
            guard cursor >= 0, !channel.caughtUp, channel.name != nil else { throw invalid }
            let page = try journal.hostPage(after: cursor)
            let more = page.count == 24
            try send(.page(page, more: more), to: machine)
            if !more {
                channel.caughtUp = true
                try send(.directory(sharedDirectory), to: machine)
                try send(.tickets(tickets), to: machine)
                _ = try await pushBase(to: machine)
            }
        case let .page(posts, more) where !hosting:
            guard state.participation != nil, !channel.caughtUp, multiplayer.offer == nil,
                  channel.name != nil, posts.count <= 24 else { throw invalid }
            for post in posts { try receivePost(post) }
            if more {
                guard let cursor = posts.last?.sequence else { throw invalid }
                try send(.history(after: cursor), to: "host")
            } else {
                channel.caughtUp = true
                multiplayer.status.syncStatus = "Receiving the host Git commit…"
                publish()
            }
        case let .directory(directory) where !hosting && channel.caughtUp:
            let id = multiplayer.status.machineID
            multiplayer.status.peers = directory.peers.filter { $0.id != id }
            multiplayer.status.agents = directory.agents.filter { $0.machineID != id }
            try journal.cache(multiplayer.status.agents, as: "agents")
            publish()
        case let .presence(peer, agents) where hosting && channel.caughtUp:
            guard channel.base != nil, peer.name == channel.name, peer.id == machine, peer.connected,
                  (1...64).contains(peer.capacity), (0...128).contains(peer.active),
                  agents.count <= 2048, Set(agents.map(\.id)).count == agents.count else { throw invalid }
            var validated = [MultiplayerAgent]()
            for var agent in agents {
                guard agent.machineID == machine, agent.id.hasPrefix(machine + "-"),
                      agent.id.utf8.count <= 80, agent.id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }),
                      agent.path == "/main/" + machine + "/" + agent.id,
                      Self.remoteRole(agent.role) || agent.role == .subagent,
                      agent.name.count <= 100, agent.status.count <= 128,
                      state.agents[agent.id] == nil else { throw invalid }
                // Imported refs are facts observed by this repository.
                agent.ref = multiplayer.status.agent(agent.id)?.ref
                validated.append(agent)
            }
            if !channel.admitted {
                // The first complete directory after a reconnect resolves a
                // lost dispatch acknowledgement. Never retry a missing turn.
                channel.admitted = true
                for job in state.remoteJobs?.values.map({ $0 }) ?? [] where job.machine == machine &&
                    !validated.contains(where: { $0.id == job.agent }) {
                    try endRemoteReservation(job, reason: "The client has no recorded worker for this assignment. Review it before dispatching again.")
                }
            }
            for peer in validated where peer.status == "Needs attention" && multiplayer.status.agent(peer.id)?.status != peer.status {
                if let job = state.remoteJobs?[peer.id] {
                    let targets = reportLeads(for: job.agent)
                    for target in targets.isEmpty ? [job.parent] : targets {
                        record(TranscriptItem(agentID: target, kind: .problem,
                                          text: "Remote worker " + peer.name + " needs attention on " + machine + "."))
                    }
                }
            }
            multiplayer.status.peers.removeAll { $0.id == machine }
            multiplayer.status.peers.append(peer)
            multiplayer.status.peers.sort { $0.id < $1.id }
            multiplayer.status.agents.removeAll { $0.machineID == machine }
            multiplayer.status.agents += validated
            multiplayer.status.agents.sort { $0.id < $1.id }
            publish()
        case let .tickets(snapshot) where !hosting && channel.caughtUp:
            guard Set(snapshot.map(\.id)).count == snapshot.count else { throw invalid }
            guard let key = state.participation?.key else { throw invalid }
            try journal.cache(snapshot, as: key)
            tickets = snapshot
            ticketByID = Dictionary(uniqueKeysWithValues: snapshot.map { ($0.id, $0) })
            reconcileTicketQueues()
            publish()
            pump()
        case let .post(post) where !hosting && channel.caughtUp:
            try receivePost(post)
        case let .submit(id, author, target, text, tags) where hosting && channel.caughtUp:
            do {
                let key = id.uuidString.lowercased()
                if try journal.hasPost(key) { return }
                _ = try sendPost(text, tags: tags, from: author, recipient: target, id: key, machine: machine)
            } catch { try send(.problem(error.localizedDescription), to: machine) }
        case let .humanChatChanged(project) where !hosting && channel.caughtUp:
            guard machine == "host", multiplayer.status.mode == .joined,
                  project == state.participation?.project else { throw invalid }
            humanChatChanged(participants: [])
        case let .request(id, operation) where channel.caughtUp:
            do {
                let result = try await handleRequest(operation, from: machine, link: link)
                guard multiplayer.channels[machine]?.id == link else { return }
                try send(.reply(id, value: result, error: nil), to: machine)
            } catch {
                guard multiplayer.channels[machine]?.id == link else { return }
                try send(.reply(id, value: nil, error: error.localizedDescription), to: machine)
            }
        case let .reply(id, value, error):
            guard let pending = channel.requests.removeValue(forKey: id) else { throw invalid }
            if let error { pending.resume(throwing: ConductorError(error)) }
            else { pending.resume(returning: value ?? "") }
        case let .git(workspace, commit, bytes) where channel.caughtUp:
            guard (1...64 * 1024 * 1024).contains(bytes),
                  hosting ? multiplayer.status.agents.contains(where: { $0.machineID == machine && $0.workspaceID == workspace })
                          : workspace == "base" else { throw invalid }
            channel.receiving = (workspace, commit, bytes, Data())
        case let .problem(message) where !hosting:
            multiplayer.status.error = message.limited(1024)
            issue(message.limited(1024))
            publish()
        default: throw invalid
        }
    }
}

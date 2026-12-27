import Foundation

public struct HumanChatStatus: Codable, Hashable, Sendable {
    public let scope: String
    public let revision: Int64
    public let machineID: String
    public let isHost: Bool
    public let canSend: Bool
}

public struct HumanChatDirectory: Codable, Hashable, Sendable {
    public let channels: [HumanChatChannel]
    public let people: [HumanChatPerson]
}

public struct HumanChatChannel: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let participantIDs: [String]
    public internal(set) var allowsAgents: Bool
    public internal(set) var lastSequence: Int64 = 0
    public var isDirect: Bool { !participantIDs.isEmpty }
}

public struct HumanChatPerson: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let connected: Bool
}

public struct HumanChatMessage: Codable, Hashable, Sendable, Identifiable {
    public let id: UUID
    public let channelID: String
    public let senderID: String
    public let senderName: String
    public let text: String
    public let date: Date
    public internal(set) var sequence: Int64 = 0
}

// No sender, participant list, or sharing controls cross the peer boundary.
enum HumanChatRequest: Codable, Sendable {
    case directory
    case messages(channelID: String, before: Int64, limit: Int)
    case create(name: String)
    case send(channelID: String, text: String, id: UUID)
}

enum HumanChatResponse: Codable, Sendable {
    case directory(HumanChatDirectory)
    case messages([HumanChatMessage])
    case channel(HumanChatChannel)
    case message(HumanChatMessage)
}

extension ProjectEngine {
    var humanChatStatus: HumanChatStatus? {
        let status = multiplayer.status
        guard status.mode == .hosting || status.mode == .joined else { return nil }
        let host = status.mode == .hosting
        guard host || status.peers.contains(where: { $0.id == "host" && $0.supportsHumanChat == true }) else { return nil }
        guard let key = host ? state.hostedProject : state.participation?.key else { return nil }
        return HumanChatStatus(scope: key + ":" + multiplayer.generation.uuidString, revision: humanChatRevision,
                               machineID: status.machineID, isHost: host, canSend: !closing && storageFailure == nil)
    }

    public func humanChatDirectory(scope: String) async throws -> HumanChatDirectory {
        guard case let .directory(value) = try await humanChat(.directory, scope: scope) else { throw chatUnavailable }
        return value
    }

    public func humanChatMessages(scope: String, channelID: String, before: Int64 = .max,
                                  limit: Int = 50) async throws -> [HumanChatMessage] {
        let request = HumanChatRequest.messages(channelID: channelID, before: before, limit: limit)
        guard case let .messages(value) = try await humanChat(request, scope: scope) else { throw chatUnavailable }
        return value
    }

    public func createHumanChatChannel(scope: String, name: String) async throws -> HumanChatChannel {
        guard case let .channel(value) = try await humanChat(.create(name: name), scope: scope) else { throw chatUnavailable }
        return value
    }

    public func sendHumanChatMessage(scope: String, channelID: String, text: String,
                                     id: UUID = UUID()) async throws -> HumanChatMessage {
        let request = HumanChatRequest.send(channelID: channelID, text: text, id: id)
        guard case let .message(value) = try await humanChat(request, scope: scope) else { throw chatUnavailable }
        return value
    }

    private var chatUnavailable: ConductorError { ConductorError("This chat is unavailable. Reopen the multiplayer chat.") }

    private func humanChat(_ request: HumanChatRequest, scope: String) async throws -> HumanChatResponse {
        try writable()
        guard let status = humanChatStatus, status.scope == scope else { throw chatUnavailable }
        if status.isHost { return try processHumanChat(request, machine: "host") }
        guard let session = state.participation, let link = multiplayer.channels["host"]?.id else { throw chatUnavailable }
        let operation = MultiplayerRequest.humanChat(project: session.project, request: request)
        guard try JSONEncoder().encode(MultiplayerPacket.request(UUID(), operation)).count <= MultiplayerTransport.maxFrame
        else { throw LinkError.frame }
        let reply = try await self.request(operation, from: "host")
        // A reply may have been dequeued just before a disconnect or project switch.
        guard humanChatStatus?.scope == scope, multiplayer.channels["host"]?.id == link else { throw chatUnavailable }
        return try JSONDecoder().decode(HumanChatResponse.self, from: Data(reply.utf8))
    }

    func hostHumanChat(_ request: HumanChatRequest, from machine: String, link: UUID) throws -> HumanChatResponse {
        guard humanChatStatus?.isHost == true, machine != "host",
              let connection = multiplayer.channels[machine], connection.id == link, connection.admitted,
              machine == MultiplayerRuntime.machineID(connection.link.peerID),
              multiplayer.status.peers.contains(where: { $0.id == machine && $0.connected && $0.name == connection.name })
        else { throw chatUnavailable }
        return try processHumanChat(request, machine: machine)
    }

    private func chatDirectory(for machine: String) throws -> HumanChatDirectory {
        var people = [HumanChatPerson(id: "host", name: multiplayer.status.name, connected: true)]
        people += multiplayer.status.peers.map { HumanChatPerson(id: $0.id, name: $0.name, connected: $0.connected) }
        let known = Set(people.map(\.id))
        people += try journal.humanContacts(for: machine).filter { !known.contains($0.id) }
        return try HumanChatDirectory(channels: journal.humanChannels(for: machine, people: people), people: people)
    }

    private func processHumanChat(_ request: HumanChatRequest, machine: String) throws -> HumanChatResponse {
        try writable()
        let directory = try chatDirectory(for: machine)
        func channel(_ id: String) throws -> HumanChatChannel {
            guard let value = directory.channels.first(where: { $0.id == id }) else { throw chatUnavailable }
            return value
        }
        switch request {
        case .directory: return .directory(directory)
        case let .messages(id, before, limit):
            return .messages(try journal.humanMessages(channel(id).id, before: before, limit: limit))
        case .create(let name):
            let label = name.trimmed.lowercased()
            guard !label.isEmpty, label.utf8.count <= 40,
                  label.allSatisfy({ $0.isLetter || $0.isNumber || "-_".contains($0) }) else {
                throw ConductorError("Use up to 40 bytes of letters, numbers, dashes or underscores.")
            }
            let channels = directory.channels.filter { !$0.isDirect }
            if let existing = channels.first(where: { $0.name == label }) { return .channel(existing) }
            guard channels.count < 256 else { throw ConductorError("The project has reached its channel limit.") }
            let created = HumanChatChannel(id: UUID().uuidString, name: label, participantIDs: [], allowsAgents: false)
            try journal.createHumanChannel(created)
            humanChatChanged(participants: [])
            return .channel(created)
        case let .send(id, text, uuid):
            let target = try channel(id)
            guard text.utf8.count <= 16_384, !text.trimmed.isEmpty else {
                throw ConductorError("Enter a message up to 16 KiB.")
            }
            guard let author = directory.people.first(where: { $0.id == machine }) else { throw chatUnavailable }
            let draft = HumanChatMessage(id: uuid, channelID: id, senderID: machine, senderName: author.name,
                                         text: text, date: Date())
            let contacts = directory.people.filter { target.participantIDs.contains($0.id) }
            let (message, inserted, posts) = try journal.transaction {
                let (saved, inserted) = try journal.saveHumanMessage(draft, contacts: contacts)
                let posts = try inserted && target.allowsAgents ? journal.publishHumanHistory(id) : []
                return (saved, inserted, posts)
            }
            if inserted {
                announcePublications(posts)
                humanChatChanged(participants: target.participantIDs)
            }
            return .message(message)
        }
    }

    public func setHumanChatSharing(scope: String, channelID: String, enabled: Bool,
                                    confirmed: Bool) throws -> HumanChatChannel {
        try writable()
        guard let status = humanChatStatus, status.scope == scope, status.isHost,
              var channel = try chatDirectory(for: "host").channels.first(where: { $0.id == channelID }),
              !channel.isDirect else { throw chatUnavailable }
        guard !enabled || confirmed else { throw ConductorError("Confirm sharing channel history and future messages.") }
        guard channel.allowsAgents != enabled else { return channel }
        let posts = try journal.transaction {
            try journal.shareHumanChannel(channelID, enabled: enabled)
            return try enabled ? journal.publishHumanHistory(channelID) : []
        }
        channel.allowsAgents = enabled
        announcePublications(posts)
        humanChatChanged(participants: [])
        return channel
    }

    private func announcePublications(_ posts: [BoardPost]) {
        for post in posts {
            emit(.post(post))
            broadcast(.post(post))
        }
    }

    func humanChatChanged(participants: [String]) {
        // Only invalidate. Content and unread cursors always come from a fresh
        // authenticated page or directory request, including after reconnect.
        if multiplayer.status.mode == .hosting, let project = state.hostedProject {
            for peer in multiplayer.status.peers where peer.connected && peer.supportsHumanChat == true &&
                (participants.isEmpty || participants.contains(peer.id)) {
                guard multiplayer.channels[peer.id]?.admitted == true else { continue }
                try? send(.humanChatChanged(project: project), to: peer.id)
            }
        }
        if participants.isEmpty || participants.contains(multiplayer.status.machineID) {
            humanChatRevision += 1
            emit(.snapshot(snapshot()))
        }
    }
}

extension HumanChatResponse {
    // Multiplayer replies are strings nested in JSON. Escaped text can expand
    // beyond the frame budget even with the 50-message journal limit. Keep
    // the newest suffix so the first sequence remains the next page cursor.
    func wireValue() throws -> String {
        let encoder = JSONEncoder()
        var page = self
        while true {
            let value = String(decoding: try encoder.encode(page), as: UTF8.self)
            let packet = MultiplayerPacket.reply(UUID(), value: value, error: nil)
            if try encoder.encode(packet).count <= MultiplayerTransport.maxFrame { return value }
            guard case .messages(let rows) = page, rows.count > 1 else { throw LinkError.frame }
            page = .messages(Array(rows.suffix(rows.count / 2)))
        }
    }
}

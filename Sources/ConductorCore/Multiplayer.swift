import CryptoKit
import Foundation

public enum MultiplayerMode: String, Codable, Hashable, Sendable {
    case solo, hosting, joining, joined, disconnected
}

public struct MultiplayerStatus: Codable, Hashable, Sendable {
    public internal(set) var mode: MultiplayerMode = .solo
    public internal(set) var machineID = "host"
    public internal(set) var name = ""
    public internal(set) var isRemote = false
    public internal(set) var settingsReview: MultiplayerSettingsReview?
    /// A bearer credential for sharing out of band. Never journal it or include it in tools.
    public internal(set) var invite: String?
    public internal(set) var peers: [MultiplayerPeer] = []
    public internal(set) var agents: [MultiplayerAgent] = []
    public internal(set) var error: String?
    public internal(set) var syncStatus = ""
    public internal(set) var base: String?
    public init() {}

    func agent(_ reference: String) -> MultiplayerAgent? {
        agents.first { $0.id == reference || $0.path == reference }
    }
}

public struct MultiplayerPeer: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let name: String
    public internal(set) var connected: Bool
    public let capacity: Int
    public let active: Int
    // Older peers can still exchange board and Git updates.
    var supportsHumanChat: Bool?
}

/// The wire directory intentionally excludes prompts, queues, local paths, thread
/// IDs, credentials, permissions, and provider account information.
public struct MultiplayerAgent: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let name: String
    public let path: String
    public let machineID: String
    public let role: AgentRole
    public let status: String
    public let workspaceID: String?
    public let branch: String?
    public let ticketID: String?
    public internal(set) var ref: String?
    let model: String?

    init(_ agent: Agent, machine: String, workspace: Workspace?) {
        id = agent.id
        name = agent.name
        path = agent.path
        machineID = machine
        role = agent.role
        status = agent.status
        workspaceID = workspace?.id
        branch = workspace?.git.branch
        ticketID = agent.assignment?.ticketID ?? agent.queue.first?.ticketID
        model = agent.actualModel ?? agent.model.model
    }

    var agent: Agent {
        var result = Agent(id: id, name: name, path: path, role: role, workspaceID: workspaceID)
        result.actualModel = model
        return result
    }

    var json: JSONValue {
        var value = MessageAuthor(agent, machine: machineID).json
        value["status"] = .string(status)
        value["ticket"] = ticketID.map(JSONValue.string) ?? .null
        value["branch"] = branch.map(JSONValue.string) ?? .null
        value["ref"] = ref.map(JSONValue.string) ?? .null
        return value
    }
}

struct Participation: Codable, Sendable {
    let host: String
    let project: String
    let machineID: String
    let name: String
    var key: String { host + ":" + project + ":" + machineID }
}

/// Jobs are issued by the host. Never accept a result's self-reported recipient,
/// parent, model choice, or ticket. An outstanding job survives link loss.
struct MultiplayerJob: Codable, Hashable, Sendable {
    var id = UUID()
    let machine: String
    let agent: String
    let ticket: String?
    let parent: String
    let role: AgentRole
    let parentAssignment: String?
}

struct MultiplayerResult: Codable, Sendable {
    let job: MultiplayerJob
    let summary: String
    let success: Bool
}

struct MultiplayerDirectory: Codable, Equatable, Sendable {
    var peers: [MultiplayerPeer]
    var agents: [MultiplayerAgent]
}

enum MultiplayerRequest: Codable, Sendable {
    // Host -> client
    case dispatch(MultiplayerJob, name: String, prompt: String, base: String)
    case sync
    case control(agent: String, action: String)
    // Client -> host
    case humanChat(project: String, request: HumanChatRequest)
    case tasks(agent: String, args: JSONValue)
    case begin(job: UUID)
    case result(MultiplayerResult)
}

enum MultiplayerPacket: Codable, Sendable {
    case hello(version: Int, name: String)
    case welcome(version: Int, machine: String, project: String, name: String, settings: SharedProjectSettings)
    case presence(MultiplayerPeer, [MultiplayerAgent])
    case directory(MultiplayerDirectory)
    case tickets([Ticket])
    case history(after: Int64)
    case page([BoardPost], more: Bool)
    case post(BoardPost)
    case submit(id: UUID, author: String?, recipient: String?, text: String, tags: [String])
    case request(UUID, MultiplayerRequest)
    case reply(UUID, value: String?, error: String?)
    case git(workspace: String, commit: String, bytes: Int)
    case humanChatChanged(project: String)
    case problem(String)
}

struct MultiplayerFrame: Sendable {
    let packet: MultiplayerPacket
    var data: Data?
}

/// Only the owner ProjectEngine mutates a channel. A single writer drains
/// bounded queues in order, including each bundle's contiguous raw frames.
final class MultiplayerChannel {
    let link: MultiplayerLink
    let id = UUID()
    let outgoing: AsyncStream<MultiplayerFrame>.Continuation
    var writer: Task<Void, Never>?
    var reader: Task<Void, Never>?
    var timeout: Task<Void, Never>?
    var requests: [UUID: CheckedContinuation<String, Error>] = [:]
    var name: String?
    var caughtUp = false
    var admitted = false
    var workspaceTips = [String: String]()
    var base: String?
    var sendingBase = false
    var transferBytes = 0
    var receiving: (workspace: String, commit: String, count: Int, data: Data)?

    init(_ link: MultiplayerLink, outgoing: AsyncStream<MultiplayerFrame>.Continuation) {
        self.link = link
        self.outgoing = outgoing
    }

    func close() {
        link.close()
        outgoing.finish()
        writer?.cancel()
        reader?.cancel()
        timeout?.cancel()
        for pending in requests.values {
            pending.resume(throwing: ConductorError("Disconnected. Check the shared state before retrying."))
        }
        requests.removeAll()
    }

    deinit { close() }
}

struct MultiplayerRuntime {
    var status = MultiplayerStatus()
    var listener: MultiplayerListener?
    var accept: Task<Void, Never>?
    var connecting: Task<MultiplayerLink, Error>?
    var channels: [String: MultiplayerChannel] = [:]
    var generation = UUID()
    var lastDirectory: MultiplayerDirectory?
    var lastTickets: [Ticket]?
    var uploads = Set<UUID>()
    var joining: CheckedContinuation<Void, Error>?
    var hosting = false
    var offer: SettingsOffer?

    static func machineID(_ key: String) -> String {
        "m-" + SHA256.hash(data: Data(key.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }
}

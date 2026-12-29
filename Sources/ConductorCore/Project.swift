import Foundation
import CryptoKit

public struct ConductorError: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    func limited(_ limit: Int) -> String {
        utf8.count <= limit ? self : String(decoding: utf8.prefix(limit), as: UTF8.self) + "\n…"
    }
    var slug: String {
        let name = lowercased().split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.joined(separator: "-")
        return String(name.prefix(36))
    }
}

func uniqueID(_ prefix: String) -> String {
    prefix + "-" + UUID().uuidString.prefix(12).lowercased()
}

public struct ProjectLocation: Hashable, Sendable {
    public let root: URL
    public let storage: URL
    public var worktrees: URL { storage.appendingPathComponent("worktrees", isDirectory: true) }
    public var name: String { root.lastPathComponent }
    public var id: String { root.path }

    public init(root: URL, storage: URL? = nil) {
        self.root = root.standardizedFileURL.resolvingSymlinksInPath()
        let key = SHA256.hash(data: Data(self.root.path.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        self.storage = storage ?? URL.applicationSupportDirectory
            .appending(path: "Conductor/Projects/\(key)", directoryHint: .isDirectory)
    }
}

public enum AgentRole: String, Codable, CaseIterable, Sendable {
    case conductor, coordinator, worker, subagent
    public var isCoordinator: Bool { self == .conductor || self == .coordinator }
    public var title: String { rawValue.capitalized }
    public var canSpawnSubagents: Bool { self == .conductor || self == .worker }
}

public enum Sandbox: String, CaseIterable, Codable, Sendable {
    case readOnly = "read-only", workspace = "workspace-write", full = "danger-full-access"
    public var title: String {
        switch self {
        case .readOnly: "Read only"
        case .workspace: "Workspace write"
        case .full: "Full access"
        }
    }
}

public enum ApprovalMode: String, Codable, CaseIterable, Sendable {
    case ask, autoReview, never, granular
    public var title: String {
        switch self {
        case .ask: "Ask me"
        case .autoReview: "Auto-review"
        case .never: "Never ask"
        case .granular: "Custom"
        }
    }
}

public struct PermissionSettings: Codable, Hashable, Sendable {
    public var sandbox: Sandbox = .workspace
    public var mode: ApprovalMode = .ask
    public var sandboxApproval = true
    public var rules = true
    public var skills = true
    public var requestPermissions = true
    public var mcpElicitations = true
    public var autoReviewCustom = false
    public init() {}
    public func sandbox(for role: AgentRole) -> Sandbox {
        role.isCoordinator ? .readOnly : sandbox
    }
    public func sandbox(for agent: Agent) -> Sandbox {
        agent.isConductorHelper ? .readOnly : sandbox(for: agent.role)
    }
}

public struct ModelSelection: Hashable, Codable, Sendable {
    public var model: String?
    public var effort: String?
    /// nil follows the provider default, including for projects saved before Fast mode.
    public var fastMode: Bool?
    public init(model: String? = nil, effort: String? = nil, fastMode: Bool? = nil) {
        self.fastMode = fastMode
        self.model = model
        self.effort = effort
    }
}

public struct ModelOption: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var efforts: [String]
    public var defaultEffort: String?
    public var supportsFast: Bool?
    public var isDefault: Bool
    public init(id: String, name: String, efforts: [String], defaultEffort: String? = nil, isDefault: Bool = false,
                supportsFast: Bool? = nil) {
        self.supportsFast = supportsFast
        self.id = id
        self.name = name
        self.efforts = efforts
        self.defaultEffort = defaultEffort
        self.isDefault = isDefault
    }
}

public struct ProjectSettings: Codable, Hashable, Sendable {
    public static let workerLimitRange = 1...64
    public static let defaultMaxWorkers = 4
    public static let defaultMaxCoordinators = 4
    public static let defaultMaxSubagents = 4
    public var workerStopRecipient: String?
    public var maxWorkers = Self.defaultMaxWorkers
    public var maxCoordinators = Self.defaultMaxCoordinators
    public var maxSubagents = Self.defaultMaxSubagents
    /// A missing ID follows the automatic policy, including for new provider models.
    public var modelOverrides: [String: Bool] = [:]
    public var defaultWorker = ModelSelection()
    public var defaultSubagent = ModelSelection()
    public var permissions = PermissionSettings()
    public var prompts = PromptLibrary.defaults
    public var instructions = ""
    public var memory = ""
    public var sharedFiles: [String] = []
    public init() {}

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        workerStopRecipient = try values.decodeIfPresent(String.self, forKey: .workerStopRecipient)
        maxWorkers = try values.decode(Int.self, forKey: .maxWorkers)
        maxCoordinators = try values.decodeIfPresent(Int.self, forKey: .maxCoordinators) ?? Self.defaultMaxCoordinators
        modelOverrides = try values.decodeIfPresent([String: Bool].self, forKey: .modelOverrides) ?? [:]
        maxSubagents = try values.decodeIfPresent(Int.self, forKey: .maxSubagents) ?? Self.defaultMaxSubagents
        defaultWorker = try values.decode(ModelSelection.self, forKey: .defaultWorker)
        defaultSubagent = try values.decodeIfPresent(ModelSelection.self, forKey: .defaultSubagent) ?? .init()
        permissions = try values.decode(PermissionSettings.self, forKey: .permissions)
        instructions = try values.decode(String.self, forKey: .instructions)
        memory = try values.decode(String.self, forKey: .memory)
        sharedFiles = try values.decode([String].self, forKey: .sharedFiles)
        // Projects created before role prompts retain their standing instructions.
        prompts = try values.decodeIfPresent(PromptLibrary.self, forKey: .prompts) ?? .defaults
        try validateLimits()
        try prompts.validate(standingInstructions: instructions)
    }

    func validateLimits() throws {
        guard Self.workerLimitRange.contains(maxWorkers) else {
            throw ConductorError("Choose 1 to 64 slots for workers.")
        }
        guard Self.workerLimitRange.contains(maxCoordinators) else {
            throw ConductorError("Choose 1 to 64 slots for coordinators.")
        }
        guard Self.workerLimitRange.contains(maxSubagents) else {
            throw ConductorError("Choose 1 to 64 slots for subagents.")
        }
    }
}

public struct Workspace: Identifiable, Codable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var git: GitWorkspace
    public var createdAt = Date()
}

/// Captured by the dispatcher at send time. Delayed messages and historical
/// results keep the original identity even if a thread's model changes.
public struct MessageAuthor: Hashable, Codable, Sendable {
    public let id: String
    public let name: String
    public let path: String
    public let role: String
    public let workspace: String?
    public let model: String?

    public let machineID: String?

    init(_ agent: Agent?, machine: String? = nil) {
        machineID = machine
        id = agent?.id ?? "user"
        name = agent?.name ?? "User"
        path = agent?.path ?? (machine.map { "/user/" + $0 } ?? "/user")
        role = agent?.role.rawValue ?? "user"
        workspace = agent.map { $0.workspaceID ?? "root" }
        model = agent?.actualModel ?? agent?.model.model
    }

    var json: JSONValue {
        var record: JSONValue = ["id": .string(id), "name": .string(name),
                                 "role": .string(role), "path": .string(path)]
        if let machineID { record["machine"] = .string(machineID) }
        if let workspace { record["workspace"] = .string(workspace) }
        if let model { record["model"] = .string(model) }
        return record
    }
}

public struct DispatchMessage: Identifiable, Hashable, Codable, Sendable {
    public enum Origin: String, Codable, Sendable { case user, assignment, direct, result, schedule, continuation, capacity, conductor, reportContext }
    public let id: String
    public let origin: Origin
    var continuedUserTurn: Bool?
    var reportThrough: Int64?

    /// Only dispatcher-supplied provenance can make a turn user-facing.
    public var isForUser: Bool {
        switch origin {
        case .user, .schedule: true
        case .direct: from == nil
        case .continuation: continuedUserTurn ?? (from == nil)
        case .assignment, .result, .capacity, .conductor, .reportContext: false
        }
    }

    public var text: String
    public var files: [URL]
    public internal(set) var reply: ReplyReference?
    public var from: String?
    public internal(set) var author: MessageAuthor?
    public internal(set) var tags: [String]?
    public var ticketID: String?
    var parentAssignmentID: String?
    public var shouldSteer: Bool
    public let createdAt: Date

    init(_ text: String, origin: Origin, from: String? = nil, ticketID: String? = nil,
         files: [URL] = [], steer: Bool = false) {
        id = UUID().uuidString.lowercased()
        self.origin = origin
        self.text = text
        self.from = from
        self.ticketID = ticketID
        shouldSteer = steer
        self.files = files
        createdAt = Date()
    }
}

/// An assignment may span several provider turns. Its sender can be a
/// different coordinator from the one that originally created the thread.
struct ActiveAssignment: Hashable, Codable, Sendable {
    let id: String
    let sender: String
    let parentAssignmentID: String?
    let ticketID: String?

    init?(_ message: DispatchMessage) {
        guard message.origin == .assignment, let from = message.from else { return nil }
        id = message.id
        sender = from
        parentAssignmentID = message.parentAssignmentID
        ticketID = message.ticketID
    }
}

/// A run is a single unit of scheduled work, independent of the durable thread.
public struct Run: Codable, Hashable, Sendable {
    public var id = UUID().uuidString.lowercased()
    public internal(set) var message: DispatchMessage
    public var turnID: String?
    public var startedAt = Date()
    public var interrupting = false
    var discardOnInterrupt = false
    var interruptSent = false
    public var steering: DispatchMessage?
    var userSteered: Bool?
    var deferredReports: Bool?
    var startingReportThrough: Int64?
    public var isForUser: Bool { message.isForUser || userSteered == true }
    public var tokenCount: Int?
}

public struct Agent: Identifiable, Hashable, Codable, Sendable {
    public static let mainID = "main"
    // Codex persists the dynamic tools registered at thread creation.
    static let currentToolset = 8
    var multiplayerSession: String?
    var multiplayerJob: MultiplayerJob?
    public var id: String
    public var name: String
    public var path: String
    public let role: AgentRole
    public var parentID: String?
    public var workspaceID: String?
    public var model = ModelSelection()
    // Resolved selection at thread/start, independent of turn-level reroutes.
    var sessionModel: String?
    public var threadID: String? {
        didSet { if threadID != oldValue { deliveredContext = nil; sessionModel = nil } }
    }
    var deliveredContext: DeliveredContext?
    public internal(set) var toolsetVersion: Int?
    var contextStartSequence: Int64?
    var confirmedUserInputs: [String]?
    public var actualModel: String?
    public var createdAt = Date()
    public var lastActivity = Date()
    public var queue: [DispatchMessage] = []
    public var run: Run?
    var assignment: ActiveAssignment?
    public var waitingForResults: Bool { assignment != nil && run == nil && !paused && !retired }
    // Unlike an explicit pause, this never blocks newly runnable work.
    public enum CoordinatorPause: String, Codable, Sendable { case idle, waiting, blocked }
    public internal(set) var automaticPause: CoordinatorPause?
    var pausedByButton: Bool?
    public var paused = false
    public var retired = false
    public var failure: String?
    public var lastTokenCount: Int?
    public var hasUnread = false
    public var isConductorHelper: Bool { role == .subagent && parentID == Agent.mainID }
    public var canMessageUser: Bool { role != .subagent || isConductorHelper }
    var latestReport: Int64?
    var deliveredReport: Int64?
    // A user may quote a later report before earlier pages reach the model.
    var quotedReports: Set<Int64>?
    public var hasOlderTools: Bool { threadID != nil && !retired && toolsetVersion != Self.currentToolset }
    public var canStartFreshSession: Bool {
        !retired && role != .subagent && threadID != nil && run == nil && assignment == nil && queue.isEmpty
    }

    public var status: String {
        if let run { return run.interrupting ? "Stopping" : (run.turnID == nil ? "Starting" : "Working") }
        if failure != nil { return "Needs attention" }
        if retired { return "Finished" }
        if paused { return "Paused" }
        if let automaticPause {
            switch automaticPause {
            case .idle: return "Auto-paused"
            case .waiting: return "Auto-paused · Waiting for results"
            case .blocked: return "Auto-paused · Waiting for a ready ticket"
            }
        }
        if waitingForResults { return "Waiting for results" }
        if !queue.isEmpty { return "Queued" }
        return "Idle"
    }

    static var main: Agent {
        Agent(id: mainID, name: "Conductor", path: "/main", role: .conductor)
    }
}

public struct ProjectSchedule: Identifiable, Hashable, Codable, Sendable {
    public var id = UUID().uuidString.lowercased()
    public var title: String
    public var prompt: String
    public var agentID: String
    public var nextRun: Date
    public var intervalMinutes: Int?
    public var enabled = true
    public init(title: String, prompt: String, agentID: String = Agent.mainID, nextRun: Date, intervalMinutes: Int? = nil) {
        self.title = title
        self.prompt = prompt
        self.agentID = agentID
        self.nextRun = nextRun
        self.intervalMinutes = intervalMinutes
    }
}

public struct ProjectState: Codable, Sendable {
    public internal(set) var agents: [String: Agent] = [Agent.mainID: .main]
    public internal(set) var workspaces: [Workspace] = []
    public internal(set) var settings = ProjectSettings()
    public internal(set) var paused = false
    public internal(set) var schedules: [ProjectSchedule] = []
    // Project-local and independent of user settings edits and multiplayer offers.
    public internal(set) var widgets: [ProjectWidget]?
    var usageReminders: [Int]?
    var reportRouting: ReportRouting?
    // Deliberately optional for journals written before multiplayer.
    var hostedProject: String?
    var participation: Participation?
    var multiplayerChoices: [String: MultiplayerSettingsChoice]?
    var boardCursors: [String: Int64]?
    var remoteJobs: [String: MultiplayerJob]?
    var pendingResults: [MultiplayerResult]?

    public init() {}
    public func isCurrentMember(_ agent: Agent) -> Bool {
        agent.multiplayerSession == participation?.key
    }
    public var conductor: Agent { agents[Agent.mainID] ?? .main }
    public func workspace(for agent: Agent) -> Workspace? { workspaces.first { $0.id == agent.workspaceID } }
    public func agent(_ reference: String) -> Agent? {
        agents[reference] ?? agents.values.first { $0.path == reference }
    }
    public var orderedAgents: [Agent] { agents.values.sorted { $0.createdAt < $1.createdAt } }
    public var activeCount: Int { agents.values.filter { $0.run != nil }.count }
    public var liveWorkers: Int {
        agents.values.count { $0.run != nil && $0.role == .worker }
    }
    public var liveCoordinators: Int {
        agents.values.count { $0.run != nil && $0.role == .coordinator }
    }
    public var liveSubagents: Int { agents.values.count { $0.run != nil && $0.role == .subagent } }
    public var queueCount: Int { agents.values.reduce(0) { $0 + $1.queue.count } }
}

public struct TranscriptItem: Identifiable, Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case user, assistant, update, command, changes, tool, plan, notice, problem, direct, assignment, review, result, report
    }
    public var id: String
    public var agentID: String
    public var turnID: String?
    public var kind: Kind
    public enum Audience: String, Codable, Sendable { case user, coordination, conductor }
    public internal(set) var audience: Audience?
    public var isConductorMessage: Bool { audience == .conductor }

    /// Legacy finals predate turn attribution. Preserve them, along with
    /// explicit reports, requests and failures. Keep Journal.forUser in sync.
    public var isForUser: Bool {
        if let audience { return audience == .user }
        switch kind {
        case .user, .assistant, .report, .problem: return true
        case .direct: return author?.id == "user"
        case .assignment: return linkedAgent == nil && author == nil
        default: return false
        }
    }

    public var text: String
    public var detail: String?
    public var timestamp: Date
    public var streaming: Bool
    public var sequence: Int64 = 0
    public var failed = false
    public var linkedAgent: String?
    public internal(set) var author: MessageAuthor?
    public internal(set) var tags: [String]?
    public var producingModel: String?
    public var files: [URL] = []
    public internal(set) var reply: ReplyReference?

    public init(id: String = UUID().uuidString.lowercased(), agentID: String, turnID: String? = nil, kind: Kind,
                text: String, detail: String? = nil, timestamp: Date = Date(), streaming: Bool = false) {
        self.id = id
        self.agentID = agentID
        self.turnID = turnID
        self.kind = kind
        self.text = text
        self.detail = detail
        self.timestamp = timestamp
        self.streaming = streaming
    }
}

public struct BoardPost: Identifiable, Codable, Hashable, Sendable {
    public var id: String = UUID().uuidString.lowercased()
    public var timestamp = Date()
    public var sender: String
    public internal(set) var author: MessageAuthor?
    public var recipient: String?
    public var tags: [String]
    public var text: String
    public var sequence: Int64 = 0

    public init(sender: String, recipient: String? = nil, tags: [String] = [], text: String) {
        self.sender = sender
        self.recipient = recipient
        self.tags = tags
        self.text = text
    }
}

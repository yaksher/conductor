import Foundation

/// One JSON object per authenticated request. IDs identify retries within one
/// pairing. Revisions and approval IDs come from the last visible snapshot.
public struct MobileRequest: Codable, Sendable {
    public enum Action: String, Codable, Sendable {
        case snapshot, history, board, send, steer, pause, resume, stop, approve, decline
    }
    public enum Audience: String, Codable, Sendable { case forYou, fullStream }
    public let id: String
    public let action: Action
    public var agentID: String?
    public var revision: String?
    public var text: String?
    public var replyingTo: String?
    public var images: [String]?
    public var approvalID: String?
    public var before: String?
    public var audience: Audience?
}

public struct MobileResponse: Codable, Sendable {
    public let id: String
    public var ok = true
    public var error: String?
    public var snapshot: MobileSnapshot?
    public var history: [MobileMessage]?
    public var board: [MobilePost]?
    public var before: String?
}

public struct MobileSnapshot: Codable, Sendable {
    public let project: String
    public let ready: Bool
    public let paused: Bool
    public let threads: [MobileThread]
    public let tickets: [MobileTicket]
    public let approvals: [MobileApproval]
    public let truncated: Bool
}

public struct MobileThread: Codable, Sendable {
    public let id, name, role, status, revision: String
    public let paused, running: Bool
    public let queued: Int
    public var actions: [MobileRequest.Action]
}

public struct MobileTicket: Codable, Sendable {
    public let id, title, status: String
    public let assignee: String?
}

public struct MobileApproval: Codable, Sendable {
    public let id, agentID, command: String
    public let cwd, reason: String?
}

public struct MobileMessage: Codable, Sendable {
    public let id, kind, text: String
    public let timestamp: Double
    public let streaming, truncated: Bool
    /// Journal sequence remains the feed ID. Only eligible rows have a local reply target.
    public var itemID: String?
    public var reply: MobileReply?
}

public struct MobileReply: Codable, Sendable {
    public let itemID, authorName, excerpt: String
    /// Exclusive history cursor pointing just past the source, even across long gaps.
    public let before: String
}

public struct MobilePost: Codable, Sendable {
    public let id, sender: String
    public let recipient: String?
    public let tags: [String]
    public let text: String
    public let timestamp: Double
    public let truncated: Bool
}

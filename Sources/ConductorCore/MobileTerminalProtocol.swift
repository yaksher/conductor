import Foundation

/// Start without an ID. Serialize later operations using the last response's
/// sessionID, sequence and offset. Never replay an unacknowledged write.
public struct MobileTerminalRequest: Codable, Sendable, Equatable {
    public enum Action: String, Codable, Sendable {
        case start, poll, input, resize, close
    }

    public let action: Action
    public let sessionID: UUID?
    public let sequence: Int
    public let offset: Int
    public let input: Data?
    public let columns: Int?
    public let rows: Int?

    public init(action: Action, sessionID: UUID? = nil, sequence: Int = 0, offset: Int = 0,
                input: Data? = nil, columns: Int? = nil, rows: Int? = nil) {
        self.action = action
        self.sessionID = sessionID
        self.sequence = sequence
        self.offset = offset
        self.input = input
        self.columns = columns
        self.rows = rows
    }
}

public struct MobileTerminalResponse: Codable, Sendable, Equatable {
    public let sessionID: UUID?
    public let sequence: Int
    public let offset: Int
    public let output: Data
    public let closed: Bool
    public let truncated: Bool
    public let error: String?

    public init(sessionID: UUID? = nil, sequence: Int = 0, offset: Int = 0, output: Data = Data(),
                closed: Bool = false, truncated: Bool = false, error: String? = nil) {
        self.sessionID = sessionID
        self.sequence = sequence
        self.offset = offset
        self.output = output
        self.closed = closed
        self.truncated = truncated
        self.error = error
    }
}

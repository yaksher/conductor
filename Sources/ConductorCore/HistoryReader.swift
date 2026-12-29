import Foundation

/// The experimental viewer may inspect a project already owned by the desktop
/// host. Never acquire the writer lock, recover turns or start scheduled work.
package actor HistoryReader {
    private let journal: ProjectJournal
    package init(_ location: ProjectLocation) throws {
        journal = try ProjectJournal(storage: location.storage, readOnly: true)
    }
    package func state() throws -> ProjectState { try journal.load() }
    package func history(_ id: String, before: Int64, filtered: Bool) throws -> [TranscriptItem] {
        try journal.history(id, before: before, limit: 100, forUserOnly: filtered)
    }
    package func search(_ query: String, agent: String, filtered: Bool) throws -> [TranscriptItem] {
        try journal.search(query, agentID: agent, forUserOnly: filtered)
    }
}

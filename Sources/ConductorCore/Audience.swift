import Foundation

extension Agent {
    private var reportFloor: Int64 { max(contextStartSequence ?? 0, deliveredReport ?? 0) }

    var hasPendingReports: Bool {
        role == .conductor && (latestReport ?? 0) > reportFloor && run?.deferredReports != true
    }

    /// The journal is the outbox. Never enqueue these as runnable work. A
    /// rejected steer leaves the same reports available for the next start.
    func reportContext(in journal: ProjectJournal) throws -> DispatchMessage? {
        guard hasPendingReports else { return nil }
        var parts = [String]()
        var through: Int64?
        var bytes = 0
        for row in try journal.peerReports(after: reportFloor) {
            let line = "Sender (from Conductor): " + (row.author?.json.compact ?? row.detail ?? "Peer") + "\n" + row.text
            if bytes > 0 && bytes + line.utf8.count > 32_768 { break }
            parts.append(line)
            bytes += line.utf8.count
            through = row.sequence
        }
        guard let through else { return nil }
        var message = DispatchMessage(parts.joined(separator: "\n\n"), origin: .reportContext, steer: true)
        message.reportThrough = through
        return message
    }

    mutating func confirmStart(_ turn: String) {
        run?.turnID = turn
        if let through = run?.startingReportThrough { deliveredReport = through }
    }
}

extension ProjectEngine {
    func nextSteer(for agent: Agent) -> DispatchMessage? {
        if let message = agent.queue.first(where: \.shouldSteer) { return message }
        do { return try agent.reportContext(in: journal) }
        catch { failStorage(error); return nil }
    }
}

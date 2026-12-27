import Foundation

extension Agent {
    private var reportFloor: Int64 { max(contextStartSequence ?? 0, deliveredReport ?? 0) }

    var hasPendingReports: Bool {
        role == .conductor && (latestReport ?? 0) > reportFloor && run?.deferredReports != true
    }

    /// The journal is the outbox. Never enqueue these as runnable work. A
    /// rejected steer leaves the same reports available for the next start.
    func reportContext(in journal: ProjectJournal, excluding quotedID: String? = nil) throws -> DispatchMessage? {
        guard hasPendingReports else { return nil }
        var parts = [String]()
        var through: Int64?
        var bytes = 0
        for row in try journal.peerReports(after: reportFloor) {
            if row.id == quotedID || quotedReports?.contains(row.sequence) == true {
                through = row.sequence
                continue
            }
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
        confirmReports(through: run?.startingReportThrough, reply: run?.message.reply)
    }

    mutating func confirmReports(through: Int64?, reply: ReplyReference?) {
        guard role == .conductor else { return }
        if let through { deliveredReport = through }
        if let sequence = reply?.peerReportSequence, sequence > reportFloor, sequence <= (latestReport ?? 0) {
            if quotedReports == nil { quotedReports = [] }
            quotedReports?.insert(sequence)
        }
        if let quotedReports {
            let pending = quotedReports.filter { $0 > reportFloor }
            self.quotedReports = pending.isEmpty ? nil : pending
        }
    }
}

extension ProjectEngine {
    func nextSteer(for agent: Agent) -> DispatchMessage? {
        if let message = agent.queue.first(where: \.shouldSteer) { return message }
        do {
            var current = agent
            while let reports = try current.reportContext(in: journal) {
                guard reports.text.isEmpty else { return reports }
                // A page consisting entirely of previously acknowledged quotes
                // needs no empty provider steer.
                current.confirmReports(through: reports.reportThrough, reply: nil)
                state.agents[agent.id] = current
            }
            if current.deliveredReport != agent.deliveredReport { checkpoint() }
            return nil
        } catch { failStorage(error); return nil }
    }
}

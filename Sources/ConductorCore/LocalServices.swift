import Darwin
import Foundation

extension ProjectEngine {
    /// A user-facing report is a transcript entry, never a board post,
    /// approval response, or model turn. Attribution comes from the caller.
    func messageUser(_ text: String, from sender: Agent, turn: String) throws {
        guard sender.canMessageUser, sender.run?.turnID == turn, !text.trimmed.isEmpty,
              text.utf8.count <= 128 * 1024 else {
            throw ConductorError("Send a non-empty user message of up to 128 KiB from an authorized active turn.")
        }
        var row = TranscriptItem(agentID: Agent.mainID, turnID: turn, kind: .report, text: text, detail: sender.path)
        row.audience = .user
        row.linkedAgent = sender.id
        row.author = MessageAuthor(sender)
        row.producingModel = sender.actualModel ?? sender.model.model
        let original = state.conductor
        state.agents[Agent.mainID]?.hasUnread = true
        state.agents[Agent.mainID]?.lastActivity = row.timestamp
        do {
            let saved = try journal.transaction {
                let saved = try journal.put(row)
                if sender.id != Agent.mainID { state.agents[Agent.mainID]?.latestReport = saved.sequence }
                try journal.save(state)
                return saved
            }
            lastReports[sender.id] = text.trimmed
            output.yield(.items([saved]))
            publish()
            pump()
        } catch {
            state.agents[Agent.mainID] = original
            failStorage(error)
            throw error
        }
    }

    func startLocalServices() {
        let fd = Darwin.open(mailbox.directory.path, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW)
        if fd >= 0 {
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename],
                                                                   queue: .global(qos: .utility))
            source.setCancelHandler { close(fd) }
            source.setEventHandler { [weak self] in
                Task { await self?.consumeShell() }
            }
            source.resume()
            mailboxSource = source
        }
        clock?.cancel()
        clock = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tick()
                do { try await Task.sleep(for: .seconds(10)) } catch { break }
            }
        }
    }

    func consumeShell() {
        do {
            for entry in try mailbox.receive() {
                do {
                    guard let sender = state.agents[entry.agentID], !sender.retired else { continue }
                    _ = try sendPost(entry.text, tags: entry.tags, from: sender.id, recipient: entry.recipient,
                                     id: entry.id.uuidString.lowercased())
                } catch {
                    record(TranscriptItem(agentID: entry.agentID, kind: .problem, text: error.localizedDescription))
                }
            }
        } catch { issue(error.localizedDescription) }
    }

    func tick(now: Date = Date()) {
        guard !closing else { return }
        consumeShell()
        guard !state.paused, connection == .ready, storageFailure == nil else { return }
        for var schedule in state.schedules where schedule.enabled && schedule.nextRun <= now {
            guard let index = state.schedules.firstIndex(where: { $0.id == schedule.id }) else { continue }
            if let interval = schedule.intervalMinutes, interval > 0 {
                // Coalesce missed runs when the Mac wakes. Keep the original cadence.
                let step = Double(interval) * 60
                let missed = floor(now.timeIntervalSince(schedule.nextRun) / step) + 1
                schedule.nextRun.addTimeInterval(missed * step)
            } else { schedule.enabled = false }
            state.schedules[index] = schedule
            let agent = state.agents[schedule.agentID]
            if agent?.retired == false {
                let text = "\(schedule.title)\n\n\(schedule.prompt)"
                if agent?.queue.contains(where: { $0.origin == .schedule && $0.text == text }) == true {
                    checkpoint()
                    continue
                }
                do { try enqueue(DispatchMessage(text, origin: .schedule), to: schedule.agentID) }
                catch { issue(error.localizedDescription) }
            } else {
                state.schedules[index].enabled = false
                checkpoint()
            }
        }
    }

    @discardableResult public func post(_ text: String, tags: [String] = [], recipient: String? = nil) throws -> BoardPost {
        try sendPost(text, tags: tags, from: nil, recipient: recipient)
    }

    func sendPost(_ text: String, tags: [String], from: String?, recipient: String?,
                  id: String = UUID().uuidString.lowercased()) throws -> BoardPost {
        try writable()
        guard !text.trimmed.isEmpty, text.utf8.count <= 32_768 else {
            throw ConductorError("Enter a message up to 32 KiB.")
        }
        let labels = tags.map { $0.trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "#")) }
        guard labels.count <= 16, labels.allSatisfy({ tag in
            !tag.isEmpty && tag.utf8.count <= 40 && tag.allSatisfy { $0.isLetter || $0.isNumber || "-_./".contains($0) }
        }) else { throw ConductorError("Use up to 16 short tags made of letters, digits, dashes, dots, slashes or underscores.") }
        let sender = from.flatMap { state.agents[$0] }
        if from != nil && sender == nil { throw ConductorError("Unknown message sender.") }
        let target = recipient.flatMap { state.agent($0) }
        if recipient != nil && (target == nil || target?.retired == true) {
            throw ConductorError("Select an active recipient.")
        }
        if let target, sender?.id == target.id { throw ConductorError("Choose an agent other than yourself.") }
        var post = BoardPost(sender: sender?.path ?? "/user", recipient: target?.path, tags: labels, text: text.trimmed)
        post.author = MessageAuthor(sender)
        post.id = id
        if let target {
            let message = DispatchMessage(post.text, origin: .direct, from: from, steer: target.run != nil)
            return try enqueue(message, to: target.id, post: post) ?? post
        } else {
            let saved = try journal.post(post)
            output.yield(.post(saved))
            return saved
        }
    }
}

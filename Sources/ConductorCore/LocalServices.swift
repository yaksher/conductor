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
        try postUserReport(text, from: sender, turn: turn)
    }

    func postUserReport(_ text: String, from sender: Agent, turn: String) throws {
        guard !text.trimmed.isEmpty, text.utf8.count <= 128 * 1024 else { throw ConductorError("Invalid message.") }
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
            if sender.run?.turnID == turn { lastReports[sender.id] = text.trimmed }
            emit(.items([saved]))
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
            var ticks = 0
            while !Task.isCancelled {
                await self?.tick()
                if ticks % 6 == 0 { await self?.cleanCompletedWorkspaces() }
                ticks += 1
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
        guard !isClient, !state.paused, connection == .ready, storageFailure == nil else { return }
        if state.usageReminders?.isEmpty == false, account?.loadingLimits == false,
           lastLimitRead.map({ now.timeIntervalSince($0) >= 300 }) ?? true {
            Task { [weak self] in await self?.refreshUsage(now: now) }
        }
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
                  id: String = UUID().uuidString.lowercased(), machine: String? = nil) throws -> BoardPost {
        try writable()
        guard !text.trimmed.isEmpty, text.utf8.count <= 32_768 else {
            throw ConductorError("Enter a message up to 32 KiB.")
        }
        let labels = tags.map { $0.trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "#")) }
        guard labels.count <= 16, labels.allSatisfy({ tag in
            !tag.isEmpty && tag.utf8.count <= 40 && tag.allSatisfy { $0.isLetter || $0.isNumber || "-_./".contains($0) }
        }) else { throw ConductorError("Use up to 16 short tags made of letters, digits, dashes, dots, slashes or underscores.") }
        let sender: Agent?
        if let machine {
            guard multiplayer.status.mode == .hosting else { throw ConductorError("Only hosts route peer posts.") }
            sender = from.flatMap { multiplayer.status.agent($0) }.flatMap { $0.machineID == machine ? $0.agent : nil }
        } else {
            sender = from.flatMap { state.agents[$0] }.flatMap { mayRun($0) ? $0 : nil }
        }
        if from != nil && sender == nil { throw ConductorError("Unknown message sender.") }
        let local = recipient.flatMap { state.agent($0) }.flatMap { mayRun($0) && !$0.retired ? $0 : nil }
        let remote = recipient.flatMap { multiplayer.status.agent($0) }
        let target = local ?? remote?.agent
        if recipient != nil && target == nil { throw ConductorError("Select an active recipient.") }
        if let remote, !multiplayer.status.peers.contains(where: { $0.id == remote.machineID && $0.connected }) {
            throw ConductorError("The recipient is disconnected.")
        }
        if let target, sender?.id == target.id { throw ConductorError("Choose an agent other than yourself.") }
        let identity = machine ?? (multiplayer.status.mode == .solo ? nil : multiplayer.status.machineID)
        let author = MessageAuthor(sender, machine: identity)
        var post = BoardPost(sender: author.path, recipient: target?.path, tags: labels, text: text.trimmed)
        post.author = author
        post.id = id
        if isClient {
            guard multiplayer.status.mode == .joined, let uuid = UUID(uuidString: id) else {
                throw ConductorError("Reconnect before posting to the shared board.")
            }
            // The host's echo is the only write and direct delivery on a client.
            try send(.submit(id: uuid, author: sender?.id, recipient: target?.id, text: post.text, tags: labels), to: "host")
            return post
        }
        let saved = try deliverPost(post, to: local)
        broadcast(.post(saved))
        return saved
    }

    private func deliverPost(_ post: BoardPost, to target: Agent?) throws -> BoardPost {
        if let target {
            var message = DispatchMessage(post.text, origin: .direct,
                                          from: post.author?.role == "user" ? nil : post.author?.id,
                                          steer: target.run != nil)
            message.author = post.author
            return try enqueue(message, to: target.id, post: post) ?? post
        }
        let saved = try journal.transaction {
            let saved = try journal.post(post, session: state.participation?.key)
            if state.participation != nil { try journal.save(state) }
            return saved
        }
        emit(.post(saved))
        return saved
    }

    func receivePost(_ post: BoardPost) throws {
        guard let key = state.participation?.key, post.sequence > (state.boardCursors?[key] ?? 0),
              UUID(uuidString: post.id) != nil, post.text.utf8.count <= 32_768 else { return }
        var cursors = state.boardCursors ?? [:]
        cursors[key] = post.sequence
        let previous = state.boardCursors
        state.boardCursors = cursors
        do {
            if try journal.hasPost(post.id) { try journal.save(state); return }
            let target = post.recipient.flatMap { state.agent($0) }.flatMap {
                $0.multiplayerSession == key && !$0.retired ? $0 : nil
            }
            _ = try deliverPost(post, to: target)
        } catch {
            state.boardCursors = previous
            throw error
        }
    }
}

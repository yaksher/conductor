import Foundation

extension ProjectEngine {
    /// Provider events are consumed in order. RPC calls that can wait for the
    /// server are scheduled separately, leaving approval/turn events unblocked.
    func handle(_ event: ProviderEvent, from client: any InferenceProvider) async {
        guard provider === client, !closing else { return }
        switch event {
        case .disconnected(let reason):
            await disconnect(reason)
        case .accountChanged, .loginEnded:
            accountGeneration += 1
            account = nil
            for task in sideChatTasks.values { task.cancel() }
            publish()
            if case .loginEnded(let error) = event, let error {
                connection = .signedOut
                publish()
                issue(error)
            }
            Task { [weak self] in
                do { try await self?.refreshAccount() }
                catch { await self?.issue(error.localizedDescription) }
            }
        case .limits(let windows):
            await updateLimits(windows)
        case .unconfirmed(let threads):
            for thread in threads {
                guard let id = threadMap[thread] else { continue }
                forgetEphemeralSession(id)
                pauseUnconfirmed(id)
            }
        case .threadClosed(let thread):
            guard let id = threadMap[thread] else { return }
            forgetEphemeralSession(id)
            if state.agents[id]?.run != nil {
                failRun(id, error: "Codex closed this thread while a turn was running.")
            } else {
                publish()
            }
        case .started(let thread, let turn):
            guard let id = active(thread, turn), let run = state.agents[id]?.run, run.turnID == nil else { return }
            confirmStart(id, turn: turn)
            guard checkpoint() else { return }
            if run.interrupting || state.paused || state.agents[id]?.paused == true { requestInterrupt(id) }
            else { pump() }
        case .ended(let thread, let turn, let outcome):
            guard let id = active(thread, turn) else { return }
            confirmStart(id, turn: turn)
            finish(id, outcome)
        case .usage(let thread, let turn, let tokens):
            if let id = active(thread, turn) { state.agents[id]?.run?.tokenCount = tokens }
        case .rerouted(let thread, let turn, let model):
            if let id = active(thread, turn) {
                state.agents[id]?.actualModel = model
                checkpoint()
            }
        case .item(let thread, var item):
            guard let id = active(thread, item.turnID) else { return }
            item.agentID = id
            if item.kind == .assistant { item.producingModel = state.agents[id]?.actualModel }
            if !item.streaming, item.kind == .assistant, !item.text.isEmpty {
                turnAnswers[id] = item.text
            }
            record(item)
        case .append(let thread, let turn, let key, let kind, let text):
            guard let id = active(thread, turn) else { return }
            append(text, agentID: id, turn: turn, itemID: key, kind: kind)
        case .approval(let request):
            guard let thread = request.threadID, let id = active(thread, request.turnID),
                  state.agents[id]?.run?.interrupting == false else {
                try? await client.respond(request.id, result: request.denial)
                return
            }
            if !approvals.contains(where: { $0.id == request.id }) {
                approvals.append(PendingApproval(agentID: id, request: request))
                publish()
            }
        case .resolved(let id):
            approvals.removeAll { $0.id == id }
            publish()
        case .tool(let call):
            let id = active(call.threadID, call.turnID)
            Task { [weak self] in
                guard let self else { return }
                do {
                    guard let id else { throw ConductorError("The tool call is outside its active turn.") }
                    let result = try await self.perform(call, agentID: id)
                    try await client.finish(call, text: result, success: true)
                } catch {
                    try? await client.finish(call, text: error.localizedDescription, success: false)
                }
            }
        }
    }

    func active(_ thread: String, _ turn: String?) -> String? {
        guard let id = threadMap[thread], let agent = state.agents[id], agent.threadID == thread,
              let run = agent.run else { return nil }
        if let current = run.turnID {
            guard turn == nil || turn == current else { return nil }
        } else {
            guard starting[run.id] != nil, let turn, completedTurns[id]?.contains(turn) != true else { return nil }
        }
        return id
    }

    public func respond(_ id: JSONValue, result: JSONValue, lifetimeID: UUID? = nil) async throws {
        guard let provider, let pending = approvals.first(where: { $0.id == id }),
              lifetimeID == nil || lifetimeID == pending.lifetimeID,
              !responsesInFlight.contains(id) else { return }
        responsesInFlight.insert(id)
        if let chat = sideChats.first(where: { $0.approvalID == pending.lifetimeID }) {
            cancelSideChat(chat.id)
        }
        defer { responsesInFlight.remove(id) }
        try await provider.respond(pending.request.id, result: result)
        approvals.removeAll { $0.lifetimeID == pending.lifetimeID }
        publish()
    }

    func streamKey(_ agentID: String, _ item: String) -> String { "\(agentID)/\(item)" }

    func record(_ value: TranscriptItem, linked: String? = nil) {
        var item = value
        let key = streamKey(item.agentID, item.id)
        if let linked { item.linkedAgent = linked }
        if let previous = streams[key] {
            item.timestamp = previous.timestamp
            if item.text.isEmpty { item.text = previous.text }
            if item.detail?.isEmpty != false { item.detail = previous.detail }
        }
        if item.kind == .assistant, let run = state.agents[item.agentID]?.run {
            let duplicate = !item.streaming && lastReports[item.agentID] == item.text.trimmed
            item.audience = run.isForUser && !duplicate ? .user : .coordination
            if !item.streaming && !run.isForUser && run.steering?.isForUser == true {
                pendingUserAnswers[item.agentID] = item
            }
        } else if item.audience == nil {
            item.audience = item.isForUser ? .user : .coordination
        }
        do {
            let saved = try journal.put(item)
            if saved.streaming { streams[key] = saved }
            else { streams.removeValue(forKey: key) }
            changed.remove(key)
            emit(.items([saved]))
        } catch { failStorage(error) }
    }

    private func append(_ delta: String, agentID: String, turn: String, itemID: String, kind: TranscriptItem.Kind) {
        let key = streamKey(agentID, itemID)
        if streams[key] == nil {
            record(TranscriptItem(id: itemID, agentID: agentID, turnID: turn, kind: kind, text: "", streaming: true))
        }
        if kind == .changes || kind == .command {
            if streams[key]?.detail == nil { streams[key]?.detail = "" }
            if (streams[key]?.detail?.utf8.count ?? 0) < 128 * 1024 { streams[key]?.detail?.append(delta) }
        } else {
            streams[key]?.text.append(delta)
        }
        changed.insert(key)
        if streamFlush == nil {
            streamFlush = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(32))
                await self?.flushStreams()
            }
        }
    }

    func flushStreams() {
        streamFlush = nil
        let updated = changed.compactMap { streams[$0] }
        changed.removeAll(keepingCapacity: true)
        if !updated.isEmpty { emit(.items(updated)) }
    }

    func finishStreams(_ agentID: String, turn: String?) {
        for var row in streams.values where row.agentID == agentID && (turn == nil || row.turnID == turn) {
            row.streaming = false
            if row.kind == .assistant, !row.text.isEmpty {
                row.producingModel = state.agents[agentID]?.actualModel
                turnAnswers[agentID] = row.text
            }
            record(row)
        }
    }
}

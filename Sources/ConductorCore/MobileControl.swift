import CryptoKit
import Foundation

/// Pairing is synchronous and can precede the first phone request. Rotate the
/// capability on scope transitions even if no phone polls during the change.
final class MobileAccess: @unchecked Sendable {
    private let lock = NSLock()
    private struct Scope: Equatable {
        let ready: Bool
        let generation: UUID
        let mode: MultiplayerMode
        let participation: String?
        let accountGeneration: Int
    }
    private var scope: Scope?
    private var token: UUID?

    var current: UUID? { lock.withLock { token } }

    func update(ready: Bool, generation: UUID, mode: MultiplayerMode, participation: String?, accountGeneration: Int) {
        guard mode != .joining, mode != .disconnected else { invalidate(); return }
        set(Scope(ready: ready, generation: generation, mode: mode, participation: participation,
                  accountGeneration: accountGeneration))
    }

    private func set(_ next: Scope?) {
        lock.withLock {
            guard scope != next else { return }
            scope = next
            token = next == nil ? nil : UUID()
        }
    }

    func invalidate() { set(nil) }
}

extension ProjectEngine {
    public nonisolated var mobileScopeID: UUID? { mobileAccess.current }

    var mobileReady: Bool { connection == .ready && provider != nil && storageFailure == nil && !closing }

    func refreshMobileAccess() {
        guard !closing, connection != .ready || account != nil else {
            mobileAccess.invalidate()
            return
        }
        mobileAccess.update(ready: connection == .ready, generation: multiplayer.generation,
                            mode: multiplayer.status.mode, participation: state.participation?.key,
                            accountGeneration: accountGeneration)
    }

    private func mobileIncludes(_ agent: Agent) -> Bool { mayRun(agent) }
}

/// Per-device authority. The transport authenticates first and invalidates on
/// logout, expiry or revocation. All mutable fields are protected by lock.
public final class MobileControlSession: @unchecked Sendable {
    private let engine: ProjectEngine
    private let scope: UUID?
    fileprivate let allowApprovals: Bool
    private let lock = NSLock()
    private var operations = [MobileOperationGrant.Key: MobileOperationGrant]()
    private var revoked = false
    private var replySources = [MobileReplySource]()
    private var revisions = [String: MobileRevision]()
    private struct Receipt {
        let digest: SHA256.Digest
        var response: MobileResponse?
    }
    private var receipts = [String: Receipt]()

    public init(engine: ProjectEngine, allowApprovals: Bool = false) {
        self.engine = engine
        self.scope = engine.mobileAccess.current
        self.allowApprovals = allowApprovals
    }

    public func invalidate() {
        lock.withLock {
            revoked = true
            operations.removeAll()
            revisions.removeAll()
            replySources.removeAll()
            receipts.removeAll()
        }
    }

    var valid: Bool {
        lock.withLock { !revoked && scope != nil && scope == engine.mobileAccess.current }
    }

    public func handle(_ data: Data, imageSubmission: Bool = false) async -> Data {
        guard data.count <= (imageSubmission ? MobileImageDecoder.bodyLimit : 16 * 1024),
              let body = try? JSONDecoder().decode(MobileRequestBody.self, from: data),
              body.request.valid(body.keys), imageSubmission == (body.request.images != nil) else {
            return MobileResponse.failure("", "Invalid request.").encoded
        }
        let request = body.request
        let closed = MobileResponse.failure(request.id, "Session closed. Pair again.")
        guard valid, !Task.isCancelled else { return closed.encoded }
        let mutation = ![.snapshot, .history, .board, .queue, .ticket].contains(request.action)
        if mutation {
            let digest = SHA256.hash(data: data)
            let previous: MobileResponse? = lock.withLock {
                if let receipt = receipts[request.id] {
                    guard receipt.digest == digest else { return .failure(request.id, "Request ID already used.") }
                    return receipt.response ?? .failure(request.id, "Request in progress.")
                }
                // Never evict a live session's replay protection to make room.
                guard receipts.count < 4096 else { return .failure(request.id, "Request limit reached. Pair again.") }
                receipts[request.id] = Receipt(digest: digest)
                return nil
            }
            if let previous { return valid ? previous.encoded : closed.encoded }
        }
        let response: MobileResponse
        do {
            let images: [MobileImage]
            if let urls = request.images {
                guard let id = request.agentID, lock.withLock({ revisions[id]?.token == request.revision }) else {
                    throw MobileImageError.invalid
                }
                images = try await MobileImageDecoder.shared.decode(urls)
            } else { images = [] }
            response = try await engine.mobile(request, session: self, images: images)
        } catch MobileImageError.invalid {
            response = .failure(request.id, "Check the images and current chat, then try again.")
        } catch MobileImageError.full {
            response = .failure(request.id, "Phone image storage is full or unavailable. Check the Mac.")
        } catch {
            // Provider and storage errors may include local paths or credentials.
            response = .failure(request.id, "Could not complete the request. Check the Mac.")
        }
        if mutation { lock.withLock { receipts[request.id]?.response = response } }
        let encoded = response.encoded
        return valid && !Task.isCancelled ? encoded : closed.encoded
    }

    func displayed(_ id: String) -> Bool {
        lock.withLock { revisions[id] != nil }
    }

    func grant(_ key: MobileOperationGrant.Key, _ value: MobileOperationGrant.Value) -> String? {
        lock.withLock {
            guard !revoked else { return nil }
            if let prior = operations[key], prior.expires > .now, prior.value == value { return prior.token }
            if operations.count >= 32, operations[key] == nil,
               let oldest = operations.filter({ $0.key != .project }).min(by: { $0.value.expires < $1.value.expires }) {
                operations[oldest.key] = nil
            }
            let next = MobileOperationGrant(value: value)
            operations[key] = next
            return next.token
        }
    }

    func operation(_ key: MobileOperationGrant.Key) -> MobileOperationGrant.Value? {
        lock.withLock { operations[key]?.value }
    }

    func consumeOperation(_ request: MobileRequest, _ key: MobileOperationGrant.Key,
                          matching value: MobileOperationGrant.Value) -> MobileOperationGrant.Value? {
        lock.withLock {
            guard !revoked, scope != nil, scope == engine.mobileAccess.current, !Task.isCancelled,
                  let prior = operations[key], prior.expires > .now, prior.token == request.revision,
                  prior.value == value else { return nil }
            return operations.removeValue(forKey: key)?.value
        }
    }

    fileprivate func issue(_ next: [String: MobileRevision]) -> [String: MobileRevision] {
        lock.withLock {
            guard !revoked else { return [:] }
            revisions = next.mapValues { value in
                if let prior = revisions[value.state.id], prior.matches(value.state) { return prior }
                return value
            }
            return revisions
        }
    }

    // Only grant targets returned to this device. Switching the main feed
    // invalidates its previous targets, including off-page Full Stream rows.
    fileprivate func remember(_ sources: [MobileReplySource], in id: String, forUserOnly: Bool) {
        let ids = Set(sources.map(\.itemID))
        lock.withLock {
            guard !revoked else { return }
            replySources.removeAll { $0.agentID == id && ($0.forUserOnly != forUserOnly || ids.contains($0.itemID)) }
            replySources.append(contentsOf: sources)
            if replySources.count > 256 { replySources.removeFirst(replySources.count - 256) }
        }
    }

    fileprivate func seen(_ itemID: String, in id: String) -> MobileReplySource? {
        lock.withLock { replySources.first { $0.agentID == id && $0.itemID == itemID } }
    }

    /// Linearization point for a mutation. The engine checks current authority
    /// and consumes the displayed revision before yielding to the provider.
    fileprivate func consume(_ request: MobileRequest, state: MobileRevision.State) -> Bool {
        lock.withLock {
            guard !revoked, scope != nil, scope == engine.mobileAccess.current, !Task.isCancelled,
                  let prior = revisions[state.id], prior.token == request.revision,
                  prior.matches(state), state.actions.contains(request.action) else { return false }
            if let approvalID = request.approvalID, !prior.state.approvals.contains(approvalID) { return false }
            revisions[state.id] = nil
            return true
        }
    }
}

private struct MobileReplySource: Equatable {
    let agentID, itemID: String
    let sequence: Int64
    let kind: TranscriptItem.Kind
    let digest: SHA256.Digest
    let forUserOnly: Bool

    init(_ item: TranscriptItem, forUserOnly: Bool) {
        agentID = item.agentID
        itemID = item.id
        sequence = item.sequence
        kind = item.kind
        digest = SHA256.hash(data: Data(item.text.utf8))
        self.forUserOnly = forUserOnly
    }

    static func validID(_ id: String) -> Bool {
        (1...256).contains(id.utf8.count) && !id.trimmed.isEmpty && !id.utf8.contains(0)
    }
}

private struct MobileRevision {
    struct State: Equatable {
        let id: String
        let thread, run, turn: String?
        let lastActivity: Date
        let queued: Int
        let actions: [MobileRequest.Action]
        let approvals: [String]
        let model: ModelSelection
        let models: [ModelOption]
    }
    let state: State
    let token = UUID().uuidString
    let expires = ContinuousClock.now.advanced(by: .seconds(120))

    func matches(_ current: State) -> Bool { expires > .now && state == current }
}

/// Codable normally ignores unrecognized keys and treats null as absent.
private struct MobileRequestBody: Decodable {
    private struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    let request: MobileRequest
    let keys: Set<String>

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        let fields = container.allKeys
        guard fields.count <= 10, try !fields.contains(where: { try container.decodeNil(forKey: $0) }) else {
            throw MobileHTTPError.invalid
        }
        if let key = fields.first(where: { $0.stringValue == "images" }) {
            let array = try container.nestedUnkeyedContainer(forKey: key)
            guard let count = array.count, (1...MobileImageDecoder.countLimit).contains(count) else {
                throw MobileHTTPError.invalid
            }
        }
        keys = Set(fields.map(\.stringValue))
        request = try MobileRequest(from: decoder)
    }
}

private extension MobileRequest {
    func valid(_ keys: Set<String>) -> Bool {
        guard (1...64).contains(id.utf8.count),
              id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                  (97...122).contains($0) || $0 == 45 || $0 == 95 }),
              (agentID?.utf8.count ?? 0) <= 128 else { return false }
        var expected: Set<String>
        switch action {
        case .snapshot: expected = []
        case .history, .board:
            if let before {
                guard let n = Int64(before), n > 0, String(n) == before else { return false }
            }
            var fields: Set<String> = action == .history ? ["agentID"] : []
            if before != nil { fields.insert("before") }
            if audience != nil {
                guard action == .history, agentID == Agent.mainID else { return false }
                fields.insert("audience")
            }
            expected = fields
        case .send, .steer:
            guard let text, text.utf8.count <= 8192, !text.utf8.contains(0),
                  let revision, revision.utf8.count == 36, agentID != nil else { return false }
            if let images {
                guard (1...MobileImageDecoder.countLimit).contains(images.count) else { return false }
                expected = ["agentID", "revision", "text", "images"]
            } else {
                guard !text.trimmed.isEmpty else { return false }
                expected = ["agentID", "revision", "text"]
            }
            if let replyingTo {
                guard MobileReplySource.validID(replyingTo) else { return false }
                expected.insert("replyingTo")
            }
        case .pause, .resume, .stop: expected = ["agentID", "revision"]
        case .approve, .decline: expected = ["agentID", "revision", "approvalID"]
        default: return validOperation(keys)
        }
        return keys == expected.union(["id", "action"])
    }
}

private extension MobileResponse {
    static func failure(_ id: String, _ error: String) -> Self { Self(id: id, ok: false, error: error) }

    var encoded: Data {
        if let data = try? JSONEncoder().encode(self), data.count <= 256 * 1024 { return data }
        return Data(#"{"id":"","ok":false,"error":"Response unavailable."}"#.utf8)
    }
}

private extension ProjectEngine {
    func mobile(_ request: MobileRequest, session: MobileControlSession, images: [MobileImage]) async throws -> MobileResponse {
        refreshMobileAccess()
        guard !closing, session.valid, !Task.isCancelled else { return .failure(request.id, "Session closed.") }
        let cursor = request.before.flatMap(Int64.init) ?? .max
        let pageSize = 24
        switch request.action {
        case .snapshot:
            return MobileResponse(id: request.id, snapshot: mobileSnapshot(session))
        case .board:
            let rows = try posts(before: cursor, limit: pageSize + 1)
            let page = rows.suffix(pageSize)
            return MobileResponse(id: request.id, board: page.map(MobilePost.init),
                                  before: rows.count > pageSize ? page.first.map { String($0.sequence) } : nil)
        case .ticket, .queue, .editQueued, .removeQueued, .pauseProject, .resumeProject, .post, .dm,
             .createTicket, .editTicket, .dispatch:
            return try await mobileOperation(request, session: session)
        default: break
        }
        guard let id = request.agentID, let agent = state.agents[id], mobileIncludes(agent) else {
            return .failure(request.id, "Thread unavailable.")
        }
        if request.action == .history {
            let forUserOnly = id == Agent.mainID && request.audience != .fullStream
            // Read a bounded number of extra pages when tool activity would
            // otherwise leave the most recent conversation page empty.
            var messages = [MobileMessage]()
            var sources = [String: MobileReplySource]()
            var before: Int64? = cursor
            for _ in 0..<4 {
                guard let end = before else { break }
                let rows = try history(id, before: end, limit: pageSize + 1, forUserOnly: forUserOnly)
                let page = rows.suffix(pageSize)
                let visible = page.compactMap { item -> MobileMessage? in
                    guard var message = MobileMessage(item, forUserOnly: forUserOnly) else { return nil }
                    if let target = message.itemID {
                        sources[target] = MobileReplySource(item, forUserOnly: forUserOnly)
                    }
                    if let reply = item.reply, MobileReplySource.validID(reply.itemID),
                       let source = try? replySource(reply.itemID, in: id),
                       source.sequence < item.sequence, source.id == reply.itemID,
                       MobileMessage(source, forUserOnly: forUserOnly)?.itemID != nil,
                       ReplyReference(source, in: agent) == reply {
                        message.reply = MobileReply(itemID: reply.itemID, authorName: reply.authorName,
                                                    excerpt: reply.excerpt.limited(512), before: String(source.sequence + 1))
                    }
                    return message
                }
                messages.insert(contentsOf: visible, at: 0)
                before = rows.count > pageSize ? page.first?.sequence : nil
                if messages.count >= pageSize {
                    if messages.count > pageSize {
                        messages.removeFirst(messages.count - pageSize)
                        before = messages.first.flatMap { Int64($0.id) }
                    }
                    break
                }
            }
            session.remember(messages.compactMap { $0.itemID.flatMap { sources[$0] } }, in: id, forUserOnly: forUserOnly)
            return MobileResponse(id: request.id, history: messages, before: before.map(String.init))
        }
        if let target = request.replyingTo {
            guard let seen = session.seen(target, in: id),
                  let source = try? replySource(target, in: id),
                  MobileMessage(source, forUserOnly: seen.forUserOnly)?.itemID == target,
                  MobileReplySource(source, forUserOnly: seen.forUserOnly) == seen else {
                return .failure(request.id, "Original message unavailable. Select it again or cancel the reply.")
            }
        }
        let pending = mobileApprovals(session)
        let revision = mobileRevision(agent, pending, mobileModels)
        guard session.consume(request, state: revision.state) else {
            return .failure(request.id, "Thread changed or action unavailable. Refresh and try again.")
        }
        switch request.action {
        case .send, .steer:
            guard let text = request.text else { return .failure(request.id, "Missing message.") }
            try MobileImage.submit(images, in: location.storage) { files in
                try submit(text, to: id, files: files, steer: request.action == .steer, replyingTo: request.replyingTo)
            }
        case .selectModel:
            guard mobileModels.contains(where: { $0.id == request.model }) else {
                return .failure(request.id, "Model unavailable.")
            }
            try selectModel(request.mobileSelection, for: id)
        case .pause: try control(id, .pause)
        case .resume: try control(id, .resume)
        case .stop: try control(id, .stop)
        case .approve, .decline:
            guard let approval = approvals.first(where: {
                $0.agentID == id && $0.lifetimeID.uuidString == request.approvalID
            }) else { return .failure(request.id, "Approval expired.") }
            let result: JSONValue = request.action == .approve ? ["decision": "accept"] : ["decision": "decline"]
            try await respond(approval.id, result: result, lifetimeID: approval.lifetimeID)
        default: return .failure(request.id, "Invalid action.")
        }
        try writable()
        return MobileResponse(id: request.id)
    }

    func mobileRevision(_ agent: Agent, _ pending: [MobileApproval], _ models: [ModelOption]) -> MobileRevision {
        let ids = pending.filter { $0.agentID == agent.id }.map(\.id)
        var actions = [MobileRequest.Action]()
        if mobileCanControl(agent) {
            if !models.isEmpty { actions.append(.selectModel) }
            if agent.queue.contains(where: { $0.origin == .user }) { actions += [.editQueued, .removeQueued] }
            if agent.paused || agent.failure != nil {
                actions.append(.resume)
            } else {
                actions += [.send, .pause]
                if agent.run != nil { actions.append(.stop) }
                if agent.run?.turnID != nil, agent.run?.steering == nil, pendingEnds[agent.id] == nil {
                    actions.append(.steer)
                }
                if !ids.isEmpty { actions += [.approve, .decline] }
            }
        }
        return MobileRevision(state: .init(id: agent.id, thread: agent.threadID, run: agent.run?.id,
                                            turn: agent.run?.turnID, lastActivity: agent.lastActivity,
                                            queued: agent.queue.count, actions: actions, approvals: ids,
                                            model: agent.model, models: models))
    }

    func mobileSnapshot(_ session: MobileControlSession, limit: Int = 96) -> MobileSnapshot {
        var pending = mobileApprovals(session)
        let awaiting = Set(pending.map(\.agentID))
        func rank(_ agent: Agent) -> Int {
            if agent.id == Agent.mainID { return 0 }
            if awaiting.contains(agent.id) { return 1 }
            if agent.run != nil { return 2 }
            return agent.retired ? 4 : 3
        }
        let agents = state.agents.values.filter(mobileIncludes).sorted {
            let a = rank($0), b = rank($1)
            return a == b ? $0.lastActivity > $1.lastActivity : a < b
        }
        let visible = agents.prefix(limit)
        let visibleIDs = Set(visible.map(\.id))
        pending.removeAll { !visibleIDs.contains($0.agentID) }
        let models = mobileModels
        let revisions = session.issue(Dictionary(uniqueKeysWithValues: visible.map { ($0.id, mobileRevision($0, pending, models)) }))
        let threads = visible.compactMap { agent -> MobileThread? in
            guard let revision = revisions[agent.id] else { return nil }
            return MobileThread(id: agent.id, name: agent.name.limited(160), role: agent.role.rawValue,
                                status: agent.status, revision: revision.token, paused: agent.paused,
                                running: agent.run != nil, queued: agent.queue.count, actions: revision.state.actions,
                                model: agent.model.model, effort: agent.model.effort, fastMode: agent.model.fastMode)
        }
        let selected = tickets.sorted { $0.updatedAt > $1.updatedAt }.prefix(limit)
        let tasks = selected.map {
            MobileTicket(id: $0.id, title: $0.title.limited(256), status: $0.status.rawValue,
                         assignee: $0.assignee?.limited(128))
        }
        let grant = mobileProjectGrant(agents: visibleIDs, tickets: Dictionary(uniqueKeysWithValues: selected.map { ($0.id, $0.updatedAt) }))
        let result = MobileSnapshot(project: location.name.limited(160), ready: mobileReady, paused: state.paused,
                              threads: threads, tickets: tasks, approvals: pending,
                              truncated: agents.count > threads.count || tickets.count > tasks.count ||
                                  (session.allowApprovals && approvals.count > pending.count) ||
                                  models.count < catalog.enabled.count || (account?.windows.count ?? 0) > 12,
                              revision: session.grant(.project, grant), actions: mobileProjectActions,
                              models: models.map { MobileModel(id: $0.id, name: $0.name.limited(128), efforts: $0.efforts,
                                                               defaultEffort: $0.defaultEffort, supportsFast: $0.supportsFast == true) },
                              capacity: mobileCapacity, usage: mobileUsage)
        // Size the actual escaped JSON. Reissue only the grants that remain
        // visible, preserving complete approval commands and the envelope.
        if limit > 1, (try? JSONEncoder().encode(result).count) ?? Int.max > 255 * 1024 {
            return mobileSnapshot(session, limit: limit / 2)
        }
        return result
    }

    /// Only fully displayable, current command requests offering both exact
    /// decisions are eligible. Other reviews stay on the Mac.
    func mobileApprovals(_ session: MobileControlSession) -> [MobileApproval] {
        guard session.allowApprovals, mobileReady, !state.paused else { return [] }
        var result = [MobileApproval]()
        for approval in approvals {
            let request = approval.request
            guard request.kind == .command, let agent = state.agents[approval.agentID], mobileIncludes(agent),
                  !agent.retired, !agent.paused, agent.failure == nil, let run = agent.run, !run.interrupting,
                  let turn = run.turnID, request.turnID == turn, let thread = request.threadID,
                  agent.threadID == thread, active(thread, turn) == agent.id, pendingEnds[agent.id] == nil,
                  !responsesInFlight.contains(approval.id),
                  let review = MobileApproval(approval) else { continue }
            result.append(review)
            if result.count == 6 { break }
        }
        return result
    }
}

private extension MobileApproval {
    init?(_ pending: PendingApproval) {
        let request = pending.request
        let params = request.params
        if params["availableDecisions"] != .null {
            guard let offered = params["availableDecisions"].array,
                  offered.contains("accept"), offered.contains("decline") else { return nil }
        }
        guard params["kind"] == .null || params["kind"] == "command",
              params["networkApprovalContext"] == .null, params["additionalPermissions"] == .null,
              params["environmentId"] == .null, params["grantRoot"] == .null,
              let command = request.command, command.utf8.count <= 4096 else { return nil }
        let cwd = params["cwd"].string ?? request.item["cwd"].string
        let reason = params["reason"].string
        guard (cwd?.utf8.count ?? 0) <= 512, (reason?.utf8.count ?? 0) <= 1024,
              [command, cwd, reason].compactMap({ $0 }).allSatisfy({ text in
                  text.unicodeScalars.allSatisfy {
                      $0 == "\n" || $0 == "\t" || !CharacterSet.controlCharacters.contains($0)
                  }
              }) else { return nil }
        let options = request.options
        guard options.contains(where: { $0.effect == .once && $0.response == ["decision": "accept"] }),
              options.contains(where: { $0.effect == .decline && $0.response == ["decision": "decline"] })
        else { return nil }
        self.init(id: pending.lifetimeID.uuidString, agentID: pending.agentID, command: command, cwd: cwd, reason: reason)
    }
}

private extension MobileMessage {
    init?(_ item: TranscriptItem, forUserOnly: Bool) {
        guard !forUserOnly || item.isForUser else { return nil }
        switch item.kind {
        case .user, .assistant, .update, .plan, .direct, .assignment, .result, .report: break
        default: return nil
        }
        let text = item.kind == .user && item.text.isEmpty && !item.files.isEmpty ? "Attachment sent" : item.text
        self.init(id: String(item.sequence), kind: item.kind.rawValue, text: text.limited(4096),
                  timestamp: item.timestamp.timeIntervalSince1970, streaming: item.streaming,
                  truncated: item.text.utf8.count > 4096)
        if item.canReply, MobileReplySource.validID(item.id) { itemID = item.id }
    }
}

private extension MobilePost {
    init(_ post: BoardPost) {
        self.init(id: String(post.sequence), sender: post.sender.limited(128), recipient: post.recipient?.limited(128),
                  tags: post.tags.prefix(6).map { $0.limited(48) }, text: post.text.limited(3584),
                  timestamp: post.timestamp.timeIntervalSince1970, truncated: post.text.utf8.count > 3584)
    }
}

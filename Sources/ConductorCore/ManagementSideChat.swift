import Foundation

private struct SideReplyRequest: Codable, Sendable {
    let token: UUID
    let chat: SideChat
    let projectRoot: URL?
}

private enum SideReply: Codable, Sendable {
    case answer(String)
    case idleDecision(String)
    case failure(SideChatFailure)
}

private struct SideRead: Codable, Sendable {
    let token: UUID
    var tool: String?
    var arguments: JSONValue = .null
}

/// The local endpoint lets a fixture exercise both directions with the same
/// encoded payloads and no live sockets, credentials or project data.
struct SideChatEndpoint: Sendable {
    let role: DaemonRole
    var local: DaemonService.Handler?

    func call<Request: Encodable & Sendable, Reply: Decodable & Sendable>(
        _ method: String, _ request: Request, as: Reply.Type = Reply.self
    ) async throws -> Reply {
        if let local {
            let data = try await local(method, DaemonRPC.encode(request))
            return try DaemonRPC.decode(Reply.self, from: data)
        }
        return try await DaemonRPC.call(role, method, request)
    }
}

/// Only send the project root for grouping, never a worker checkout or a transcript selector to the helper. The grant
/// references the original engine-side read closure for one running reply.
actor HostSideChat {
    static let shared = HostSideChat()
    private var grants = [UUID: SideAccess]()

    func reply(_ chat: SideChat, via management: SideChatEndpoint = .init(role: .management)) async throws -> String {
        try Task.checkCancellation()
        guard let access = chat.access else { throw SideChatFailure.isolation }
        let token = UUID()
        grants[token] = access
        defer { grants[token] = nil }

        // Await the terminal reply even during cancellation. The engine must
        // not reuse this subagent slot before the dedicated server has exited.
        let pending = Task {
            try await management.call("side.reply", SideReplyRequest(token: token, chat: chat, projectRoot: chat.projectRoot), as: SideReply.self)
        }
        return try await withTaskCancellationHandler {
            switch try await pending.value {
            case .answer(let answer) where chat.idleReview != true: return answer
            case .idleDecision(let reason) where chat.idleReview == true: return reason
            case .answer, .idleDecision: throw SideChatFailure.isolation
            case .failure(let error): throw error
            }
        } onCancel: {
            Task { await self.cancel(token, via: management) }
        }
    }

    private func cancel(_ token: UUID, via management: SideChatEndpoint) async {
        grants[token] = nil
        _ = try? await management.call("side.cancel", token, as: DaemonEmpty.self)
    }

    func handle(_ payload: Data) async throws -> Data {
        let request = try DaemonRPC.decode(SideRead.self, from: payload)
        guard let access = grants[request.token] else { throw SideChatFailure.isolation }
        guard let tool = request.tool else { return try DaemonRPC.encode(DaemonEmpty()) }
        let text = try await access.read(tool, request.arguments)
        guard grants[request.token] === access else { throw SideChatFailure.isolation }
        return try DaemonRPC.encode(text)
    }
}

actor ManagementSideChats {
    private var running = [UUID: Task<SideReply, Never>]()
    private var stopping = false
    private let host: SideChatEndpoint
    private let answer: @Sendable (SideChat) async throws -> String

    init(host: SideChatEndpoint = .init(role: .host),
         answer: @escaping @Sendable (SideChat) async throws -> String = { try await CodexProvider.sideChatReply($0) }) {
        self.host = host
        self.answer = answer
    }

    func handle(_ method: String, _ payload: Data) async throws -> Data {
        if method == "side.cancel" {
            let token = try DaemonRPC.decode(UUID.self, from: payload)
            running[token]?.cancel()
            return try DaemonRPC.encode(DaemonEmpty())
        }
        let request = try DaemonRPC.decode(SideReplyRequest.self, from: payload)
        let token = request.token
        guard !stopping, running[token] == nil else { throw SideChatFailure.isolation }
        let task = Task<SideReply, Never> { [host, answer] in
            do {
                // Cancellation can arrive before this RPC. Check the grant
                // after registering the task but before starting a process.
                _ = try await host.call("side.read", SideRead(token: token), as: DaemonEmpty.self)
                try Task.checkCancellation()
                var chat = request.chat
                chat.projectRoot = request.projectRoot
                chat.access = SideAccess { tool, arguments in
                    try await host.call("side.read", SideRead(token: token, tool: tool, arguments: arguments))
                }
                let text = try await answer(chat)
                return chat.idleReview == true ? .idleDecision(text) : .answer(text)
            } catch { return .failure((error as? SideChatFailure) ?? .management) }
        }
        running[token] = task
        defer { running[token] = nil }
        return try await DaemonRPC.encode(task.value)
    }

    func stop() async {
        stopping = true
        let tasks = Array(running.values)
        for task in tasks { task.cancel() }
        for task in tasks { _ = await task.value }
    }
}

import Foundation

private struct SideReplyRequest: Codable, Sendable {
    let token: UUID
    let chat: SideChat
}

private enum SideReply: Codable, Sendable {
    case answer(String)
    case failure(SideChatFailure)
}

private struct SideRead: Codable, Sendable {
    let token: UUID
    var tool: String?
    var arguments: JSONValue = .null
}

/// Never send a checkout or a transcript selector to the helper. The grant
/// references the original engine-side read closure for one running reply.
actor HostSideChat {
    static let shared = HostSideChat()
    private var grants = [UUID: SideAccess]()

    func reply(_ chat: SideChat) async throws -> String {
        try Task.checkCancellation()
        guard let access = chat.access else { throw SideChatFailure.isolation }
        let token = UUID()
        grants[token] = access
        defer { grants[token] = nil }

        // Await the terminal reply even during cancellation. The engine must
        // not reuse this subagent slot before the dedicated server has exited.
        let pending = Task {
            try await DaemonRPC.call(.management, "side.reply", SideReplyRequest(token: token, chat: chat), as: SideReply.self)
        }
        return try await withTaskCancellationHandler {
            switch try await pending.value {
            case .answer(let answer): return answer
            case .failure(let error): throw error
            }
        } onCancel: {
            Task { await self.cancel(token) }
        }
    }

    private func cancel(_ token: UUID) async {
        grants[token] = nil
        _ = try? await DaemonRPC.call(.management, "side.cancel", token, as: DaemonEmpty.self)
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

    func handle(_ method: String, _ payload: Data) async throws -> Data {
        if method == "side.cancel" {
            let token = try DaemonRPC.decode(UUID.self, from: payload)
            running[token]?.cancel()
            return try DaemonRPC.encode(DaemonEmpty())
        }
        let request = try DaemonRPC.decode(SideReplyRequest.self, from: payload)
        let token = request.token
        guard !stopping, running[token] == nil else { throw SideChatFailure.isolation }
        let task = Task<SideReply, Never> {
            do {
                // Cancellation can arrive before this RPC. Check the grant
                // after registering the task but before starting a process.
                _ = try await DaemonRPC.call(.host, "side.read", SideRead(token: token), as: DaemonEmpty.self)
                try Task.checkCancellation()
                var chat = request.chat
                chat.access = SideAccess { tool, arguments in
                    try await DaemonRPC.call(.host, "side.read", SideRead(token: token, tool: tool, arguments: arguments))
                }
                return .answer(try await CodexProvider.sideChatReply(chat))
            } catch { return .failure((error as? SideChatFailure) ?? .noAnswer) }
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

import Foundation

/// Session-only UI state. Deliberately absent from ProjectState, agent messages
/// and the project journal. The parent is fixed when the chat opens.
public struct SideChat: Codable, Identifiable, Equatable, Sendable {
    public static let maxContextBytes = 32 * 1024
    public static let maxMessageBytes = 16 * 1024

    public struct Message: Codable, Identifiable, Equatable, Sendable {
        public private(set) var id = UUID()
        public let isUser: Bool
        public let text: String
    }

    public private(set) var id = UUID()
    public let title: String
    public let context: String
    public let approvalID: UUID?
    public internal(set) var messages = [Message]()
    public internal(set) var model: ModelSelection
    public internal(set) var parentID = Agent.mainID
    public internal(set) var parentName = "Conductor"
    var forUserOnly = true
    var projectRoot: URL?
    var workspaceID: String?
    var checkout: SideAccess.Checkout?
    var override: ModelSelection?
    public var usesProjectDefault: Bool { override == nil }
    var idleReview: Bool?
    var access: SideAccess?
    public internal(set) var isRunning = false
    public internal(set) var error: String?

    // A client receives the conversation, never the capability or checkout
    // identity used by the engine to authorize reads during a reply.
    private enum CodingKeys: String, CodingKey {
        case idleReview, id, title, context, approvalID, messages, model, parentID, parentName, override, isRunning, error
    }
}

extension Approval {
    public var canAskAboutCommand: Bool {
        (kind == .command || kind == .legacyCommand) && params["networkApprovalContext"] == .null &&
            params["kind"] != "writeStdin" && hasReviewContext
    }

    var commandContext: String? {
        guard canAskAboutCommand, let command else { return nil }
        var context: JSONValue = ["command": .string(command)]
        if let reason = params["reason"].string, !reason.isEmpty { context["reason"] = .string(reason) }
        if let cwd = params["cwd"].string ?? item["cwd"].string { context["cwd"] = .string(cwd) }
        return context.pretty
    }
}

extension ProjectEngine {
    public func openSideChat(title: String, context: String = "", parentID: String = Agent.mainID,
                             forUserOnly: Bool = true) throws -> UUID {
        let id = try createChat(title: title, context: context, parentID: parentID, approvalID: nil, forUserOnly: forUserOnly)
        publish()
        return id
    }

    private func createChat(title: String, context: String, parentID: String, approvalID: UUID?,
                            forUserOnly: Bool, selection: ModelSelection? = nil) throws -> UUID {
        guard !closing else { throw CancellationError() }
        guard context.utf8.count <= SideChat.maxContextBytes else {
            throw ConductorError("This context exceeds the 32 KiB side chat limit.")
        }
        guard let parent = state.agents[parentID], mayRun(parent), !parent.retired else {
            throw ConductorError("The attached conversation is unavailable.")
        }
        var chat = SideChat(title: title.trimmed.isEmpty ? "Side chat" : title, context: context,
                            approvalID: approvalID, model: try sideChatModel(selection))
        chat.override = selection == .init() ? nil : selection
        chat.parentID = parentID
        chat.forUserOnly = parentID == Agent.mainID && forUserOnly
        chat.parentName = parent.name
        chat.workspaceID = parent.workspaceID
        guard let root = sideRoot(chat) else { throw ConductorError("The attached checkout is unavailable.") }
        chat.checkout = root
        sideChats.append(chat)
        return chat.id
    }

    public func askAboutCommand(_ approval: PendingApproval, selection: ModelSelection? = nil,
                                forUserOnly: Bool = true) throws -> UUID {
        guard approvals.contains(approval), !responsesInFlight.contains(approval.id),
              let context = approval.request.commandContext else { throw CancellationError() }
        if let chat = sideChats.first(where: { $0.approvalID == approval.lifetimeID }) { return chat.id }
        let id = try createChat(title: "Command review", context: context, parentID: approval.agentID,
                                approvalID: approval.lifetimeID, forUserOnly: forUserOnly, selection: selection)
        try sendSideChat(id, text: """
            What is this command for? Explain the steps, important flags, side effects and risks in plain language. \
            Distinguish the stated reason from what the command actually does, and flag anything uncertain.
            """)
        return id
    }

    public func selectSideChatModel(_ id: UUID, selection: ModelSelection?) throws {
        let index = try availableChat(id)
        sideChats[index].model = try sideChatModel(selection)
        sideChats[index].override = selection == .init() ? nil : selection
        publish()
    }

    public func sendSideChat(_ id: UUID, text: String) throws {
        let index = try availableChat(id)
        guard !text.trimmed.isEmpty, text.utf8.count <= SideChat.maxMessageBytes else {
            throw ConductorError("Enter a question of up to 16 KiB.")
        }
        sideChats[index].messages.append(.init(isUser: true, text: text))
        startSideChatReply(at: index)
    }

    public func retrySideChat(_ id: UUID) throws {
        let index = try availableChat(id)
        guard sideChats[index].error != nil else { return }
        startSideChatReply(at: index)
    }

    private func availableChat(_ id: UUID) throws -> Int {
        guard !closing, let index = sideChats.firstIndex(where: { $0.id == id }) else { throw CancellationError() }
        if let link = sideChats[index].approvalID {
            guard let pending = approvals.first(where: { $0.lifetimeID == link }),
                  !responsesInFlight.contains(pending.id) else { throw CancellationError() }
        }
        guard !sideChats[index].isRunning else { throw ConductorError("A reply is already in progress.") }
        return index
    }

    private func startSideChatReply(at index: Int) {
        defer { publish() }
        guard connection == .ready else {
            sideChats[index].error = "Connect to ChatGPT, then retry."
            return
        }
        guard !state.paused else {
            sideChats[index].error = "Resume the project, then retry."
            return
        }
        guard sideRoot(sideChats[index]) != nil else {
            sideChats[index].error = "The attached chat or its worktree is unavailable."
            return
        }
        do {
            sideChats[index].model = try sideChatModel(sideChats[index].override)
        } catch {
            sideChats[index].error = "Select an enabled side chat model, then retry."
            return
        }
        let token = UUID()
        guard reserveSubagentSlot(token) else {
            sideChats[index].error = "All subagents are busy. Try again when a slot opens."
            return
        }
        sideWorkspaceUsers[token] = sideChats[index].workspaceID
        sideChats[index].isRunning = true
        sideChats[index].error = nil
        var input = sideChats[index]
        input.projectRoot = location.root
        input.access = SideAccess(engine: self, id: input.id, token: token)
        let chat = input
        sideChatTasks[chat.id] = Task { [weak self, sideChatReply] in
            let result: Result<String, Error>
            do {
                try Task.checkCancellation()
                result = .success(try await sideChatReply(chat))
            } catch { result = .failure(error) }
            await self?.finishSideChatReply(chat.id, token: token, result: result)
        }
    }

    private func finishSideChatReply(_ id: UUID, token: UUID, result: Result<String, Error>) {
        sideChatTasks.removeValue(forKey: id)
        sideWorkspaceUsers.removeValue(forKey: token)
        defer { releaseSubagentSlot(token) }
        guard let index = sideChats.firstIndex(where: { $0.id == id }) else { return }
        sideChats[index].isRunning = false
        if Task.isCancelled {
            sideChats[index].error = "Reply stopped."
        } else {
            switch result {
            case .success(let answer): sideChats[index].messages.append(.init(isUser: false, text: answer))
            case .failure(let error):
                // RPC errors can echo input or configuration. Display only local diagnostics.
                sideChats[index].error = (error as? SideChatFailure)?.message ?? "Couldn’t get a reply from Codex."
            }
        }
    }

    public func cancelSideChat(_ id: UUID) { sideChatTasks[id]?.cancel() }

    public func closeSideChat(_ id: UUID) {
        cancelSideChat(id)
        sideChats.removeAll { $0.id == id }
        publish()
    }

    func discardResolvedChats() {
        for chat in sideChats {
            if let link = chat.approvalID, !approvals.contains(where: { $0.lifetimeID == link }) {
                cancelSideChat(chat.id)
                sideChats.removeAll { $0.id == chat.id }
            }
        }
    }

    // The picker for an idle chat shows the next reply's model. Keep an
    // in-flight selection fixed, even if the project default changes.
    func sideChatSnapshot() -> [SideChat] {
        guard !sideChats.isEmpty, let selection = try? sideChatModel() else { return sideChats }
        var chats = sideChats
        for i in chats.indices where !chats[i].isRunning && chats[i].usesProjectDefault && chats[i].model != selection {
            chats[i].model = selection
        }
        return chats
    }

    private func sideChatModel(_ request: ModelSelection? = nil) throws -> ModelSelection {
        try catalog.resolved(state.settings.launchSelection(request ?? .init(), for: .subagent, catalog: catalog))
    }
}

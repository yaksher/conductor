import Foundation

public enum Connection: Codable, Equatable, Sendable {
    case offline, connecting, signedOut, signingIn, ready, failed(String)
}

public struct AccountSummary: Codable, Equatable, Sendable {
    public var email: String?
    public var plan: String?
    public var workspace: String?
    public var windows: [UsageWindow] = []
    public var loadingLimits = false
    public var limitsUpdated: Date?
    public var limitsFailed = false
    public var tokens: TokenHistory = .idle
    var userID: String?
    var accountID: String?
    var tokensChecked: Date?

    public init(email: String? = nil, plan: String? = nil, workspace: String? = nil) {
        self.email = email
        self.plan = plan
        self.workspace = workspace
    }
}

struct ThreadConfiguration: Codable, Sendable {
    var agent: Agent
    var directory: URL
    var instructions: String
    var permissions: PermissionSettings
    var tools: [ToolDefinition]
    var environment: [String: String]
    var systemPrompt: String? = nil
    var projectRoot: URL? = nil
}

struct ThreadSession: Codable, Sendable, Equatable {
    var id: String
    var model: String?
}

struct ToolDefinition: Codable, Sendable {
    let name: String
    let description: String
    let schema: JSONValue
}

struct ToolCall: Codable, Sendable {
    var id: JSONValue
    var threadID: String
    var turnID: String
    var name: String
    var arguments: JSONValue
}

enum TurnOutcome: Codable, Equatable, Sendable { case success, interrupted, failure(String) }

/// Transport failure after dispatch is different from an explicit rejection.
struct UnconfirmedDelivery: LocalizedError {
    var errorDescription: String? {
        "The request ended before delivery could be confirmed. Check the thread and worktree before resuming. The input will not be resent."
    }
}

enum ProviderEvent: Codable, Sendable {
    case accountChanged
    case loginEnded(error: String?)
    case limits([AccountSummary.UsageWindow])
    case threadClosed(String)
    case unconfirmed([String])
    case started(thread: String, turn: String)
    case rerouted(thread: String, turn: String, model: String)
    case ended(thread: String, turn: String, outcome: TurnOutcome)
    case item(thread: String, item: TranscriptItem)
    case append(thread: String, turn: String, id: String, kind: TranscriptItem.Kind, text: String)
    case usage(thread: String, turn: String, tokens: Int)
    case approval(Approval)
    case resolved(JSONValue)
    case tool(ToolCall)
    case disconnected(String)
}

/// The dispatcher knows how to run and steer an agent, but never owns credentials
/// or interprets a provider's raw notification stream.
protocol InferenceProvider: Actor {
    nonisolated var events: AsyncStream<ProviderEvent> { get }
    func connect() async throws
    func account() async throws -> AccountSummary?
    func limits() async throws -> LimitReport
    func dailyUsage() async throws -> [DailyTokens]?
    func models() async throws -> [ModelOption]
    func login() async throws -> URL
    func cancelLogin() async throws
    func open(_ config: ThreadConfiguration) async throws -> ThreadSession
    func start(thread: String, message: DispatchMessage, prompt: String, config: ThreadConfiguration) async throws -> String
    func steer(thread: String, turn: String, message: DispatchMessage, prompt: String) async throws
    func interrupt(thread: String, turn: String) async throws
    func respond(_ request: JSONValue, result: JSONValue) async throws
    func finish(_ call: ToolCall, text: String, success: Bool) async throws
    /// Drop the live subscription, keeping the same durable conversation for the next open.
    func suspend(thread: String) async
    func release(thread: String) async
    func stop() async
}

extension PermissionSettings {
    var approvalPolicy: JSONValue {
        switch mode {
        case .ask, .autoReview: "on-request"
        case .never: "never"
        case .granular:
            ["granular": [
                "sandbox_approval": .bool(sandboxApproval), "rules": .bool(rules), "skill_approval": .bool(skills),
                "request_permissions": .bool(requestPermissions), "mcp_elicitations": .bool(mcpElicitations)
            ]]
        }
    }
    var reviewer: JSONValue { mode == .autoReview || (mode == .granular && autoReviewCustom) ? "auto_review" : "user" }
}

actor CodexProvider: InferenceProvider {
    nonisolated let events: AsyncStream<ProviderEvent>
    private let sink: AsyncStream<ProviderEvent>.Continuation
    private let transport: CodexTransport
    private var relay: Task<Void, Never>?
    private var loginID: String?
    private var decoder = CodexEventDecoder()
    private var loaded: [String: (agentID: String, session: ThreadSession)] = [:]
    private var installedPrompts: [String: String] = [:]

    private var observedTurns = [String: String]()
    private var retiredThreads = Set<String>()
    private var retirements = [String: Task<Bool, Never>]()
    private let deliveryTimeout: TimeInterval
    private let roleBase: @Sendable (String?, AgentRole) -> String?

    init(transport: CodexTransport = CodexTransport(), deliveryTimeout: TimeInterval = 60,
         roleBase: @escaping @Sendable (String?, AgentRole) -> String? = {
             ConductorPromptCatalog.base(model: $0, role: $1)
         }) {
        self.roleBase = roleBase
        self.deliveryTimeout = deliveryTimeout
        (events, sink) = AsyncStream.makeStream()
        self.transport = transport
    }

    deinit {
        relay?.cancel()
        sink.finish()
    }

    func connect() async throws {
        try await transport.start()
        relay = Task { [weak self, stream = transport.events] in
            for await event in stream {
                guard let self, !Task.isCancelled else { break }
                await self.accept(event)
            }
        }
    }

    private func accept(_ event: RPCEvent) async {
        switch event {
        case .request(let id, let method, let params):
            if let thread = params["threadId"].string ?? params["conversationId"].string, retiredThreads.contains(thread) {
                try? await transport.reject(id: id, message: "This thread has been retired.")
                return
            }
            if let request = decoder.request(id, method, params) {
                sink.yield(request)
            } else {
                try? await transport.reject(id: id, message: "Unsupported Conductor request: \(method)")
            }
        case .notification(let method, let params):
            if let thread = params["threadId"].string, retiredThreads.contains(thread) { return }
            if let event = decoder.notification(method, params) {
                if case .started(let thread, let turn) = event { observedTurns[thread] = turn }
                if case .ended(let thread, let turn, _) = event, observedTurns[thread] == turn { observedTurns[thread] = nil }
                if case .threadClosed(let thread) = event { observedTurns[thread] = nil }
                if case .threadClosed(let id) = event, loaded.removeValue(forKey: id) != nil {
                    installedPrompts.removeValue(forKey: id)
                }
                if case .loginEnded = event { loginID = nil }
                sink.yield(event)
            }
        case .disconnected(let reason):
            let ambiguous = await transport.ambiguousDeliveries
            if !ambiguous.isEmpty { sink.yield(.unconfirmed(Array(ambiguous))) }
            sink.yield(.disconnected(reason))
            sink.finish()
        }
    }

    func account() async throws -> AccountSummary? {
        let result = try await transport.call("account/read", params: ["refreshToken": false])
        let account = result["account"]
        guard account["type"] == "chatgpt" else { return nil }
        var summary = AccountSummary(email: account["email"].string, plan: account["planType"].string,
                                     workspace: account["workspaceName"].string)
        summary.userID = result["userId"].string
        return summary
    }

    private func requireChatGPT() async throws {
        guard try await account() != nil else {
            throw ConductorError("Sign in with ChatGPT to continue. Conductor does not run turns with an API key.")
        }
    }

    func limits() async throws -> LimitReport {
        let response = try await transport.call("account/rateLimits/read", params: ["excludeResetCreditDetails": true], timeout: 15)
        return CodexEventDecoder.limits(response)
    }

    func dailyUsage() async throws -> [DailyTokens]? {
        let response = try await transport.call("account/usage/read", params: [:], timeout: 15)
        return CodexEventDecoder.dailyTokens(response)
    }

    static func supportsFast(_ value: JSONValue) -> Bool {
        if let tiers = value["serviceTiers"].array, !tiers.isEmpty {
            return tiers.contains { $0["id"].string == "priority" }
        }
        return value["additionalSpeedTiers"].array?.contains(.string("fast")) == true
    }

    func models() async throws -> [ModelOption] {
        var params: JSONValue = ["modelProvider": "openai", "includeHidden": false]
        var options: [ModelOption] = []
        var seen = Set<String>()
        repeat {
            let result = try await transport.call("model/list", params: params)
            for value in result["data"].array ?? [] {
                guard let id = value["model"].string ?? value["id"].string, seen.insert(id).inserted else { continue }
                let efforts = value["supportedReasoningEfforts"].array?.compactMap { $0["reasoningEffort"].string }
                options.append(ModelOption(id: id, name: value["displayName"].string ?? id,
                                           efforts: efforts ?? [], defaultEffort: value["defaultReasoningEffort"].string,
                                           isDefault: value["isDefault"].bool ?? false,
                                           supportsFast: Self.supportsFast(value)))
            }
            guard let cursor = result["nextCursor"].string, !cursor.isEmpty, params["cursor"] != .string(cursor) else { break }
            params["cursor"] = .string(cursor)
        } while options.count < 1_000
        return options
    }

    func login() async throws -> URL {
        let result = try await transport.call("account/login/start", params: ["type": "chatgpt"])
        guard result["type"] == "chatgpt", let id = result["loginId"].string,
              let address = result["authUrl"].string, let url = URL(string: address),
              url.scheme == "https", let host = url.host?.lowercased(),
              ["auth.openai.com", "auth0.openai.com", "chatgpt.com"].contains(host) else {
            throw ConductorError("Codex did not return a recognized ChatGPT sign-in URL.")
        }
        loginID = id
        return url
    }

    func cancelLogin() async throws {
        guard let loginID else { return }
        _ = try await transport.call("account/login/cancel", params: ["loginId": .string(loginID)])
        self.loginID = nil
    }

    // A thread override wins over instruction files and inline instructions.
    // Stock personality is the section we intentionally replace.
    private static func allowsRoleBase(_ config: JSONValue) -> Bool {
        func uncustomized(_ value: JSONValue) -> Bool {
            value.object != nil && ["model_instructions_file", "instructions", "base_instructions"]
                .allSatisfy { value[$0] == .null }
        }
        guard uncustomized(config) else { return false }
        if config["profile"] == .null { return true }
        guard let name = config["profile"].string else { return false }
        return uncustomized(config["profiles"][name])
    }

    static func openParams(_ config: ThreadConfiguration, embedded: Bool = false,
                           base: String? = nil, effectiveConfig: JSONValue = .null) -> JSONValue {
        let agent = config.agent
        let settings = config.permissions
        var params: JSONValue = [
            "modelProvider": "openai",
            "cwd": .string(config.directory.path),
            "approvalPolicy": settings.approvalPolicy,
            "approvalsReviewer": settings.reviewer,
            "sandbox": .string(settings.sandbox(for: agent).rawValue),
            "developerInstructions": .string([config.instructions, config.systemPrompt]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n")),
            "config": [
                "agents": ["enabled": false],
                "features": ["multi_agent_v2": false],
                "shell_environment_policy": ["set": .object(config.environment.mapValues(JSONValue.string))]
            ]
        ]
        if embedded, settings.sandbox(for: agent) == .workspace {
            params["runtimeWorkspaceRoots"] = [.string(physicalRoot(config.directory.path) ?? config.directory.path)]
            // Legacy workspace-write config can also grant paths independently of runtime roots.
            params["config"]["sandbox_workspace_write"] = ["writable_roots": []]
        }
        if let base, allowsRoleBase(effectiveConfig) {
            params["baseInstructions"] = .string(base)
        }
        if let model = agent.model.model { params["model"] = .string(model) }
        params["ephemeral"] = true
        params["dynamicTools"] = .array(config.tools.map {
            ["type": "function", "name": .string($0.name), "description": .string($0.description),
             "inputSchema": $0.schema, "deferLoading": false]
        })
        return params
    }

    // Foundation may map /private/tmp and /private/var back to their symlinks.
    private static func physicalRoot(_ path: String) -> String? {
        guard path.hasPrefix("/"), !path.utf8.contains(0), let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(validatingUTF8: resolved)
    }

    static func confirmsWorkspace(_ response: JSONValue, expected: String) -> Bool {
        guard let root = physicalRoot(expected) else { return false }
        func matches(_ value: JSONValue) -> Bool {
            guard let path = value.string.flatMap(physicalRoot) else { return false }
            return path.utf8.elementsEqual(root.utf8)
        }
        guard matches(response["cwd"]), let roots = response["runtimeWorkspaceRoots"].array,
              roots.count == 1, matches(roots[0]) else { return false }
        // Implicit temp grants are flags, not additional workspace roots.
        let policy = response["sandbox"]
        switch policy["type"] {
        case "readOnly": return true
        case "workspaceWrite": return policy["writableRoots"].array?.allSatisfy(matches) == true
        default: return false
        }
    }

    func open(_ config: ThreadConfiguration) async throws -> ThreadSession {
        let agent = config.agent
        if let retirement = retirements[agent.id] {
            guard await retirement.value else {
                throw ConductorError("Codex could not confirm the previous thread stopped. Reconnect before resuming.")
            }
            retirements[agent.id] = nil
        }
        if let id = agent.threadID, let existing = loaded[id] {
            guard existing.agentID == agent.id else { throw ConductorError("Codex thread belongs to another agent.") }
            return existing.session
        }
        try await requireChatGPT()
        let base = roleBase(agent.model.model, agent.role)
        var effective: JSONValue = .null
        if base != nil {
            effective = (try? await transport.call("config/read", params: ["cwd": .string(config.directory.path)],
                                                   timeout: 10)["config"]) ?? .null
        }
        var params = Self.openParams(config, embedded: transport.isEmbedded, base: base, effectiveConfig: effective)
        if let root = config.projectRoot {
            params["projectId"] = .string(try await CodexProject.resolve(root, transport: transport))
        }
        let response = try await transport.call("thread/start", params: params, timeout: 120)
        guard response["modelProvider"] == "openai", let id = response["thread"]["id"].string,
              !id.isEmpty, loaded[id] == nil, !retiredThreads.contains(id) else {
            throw ConductorError("Codex did not open the expected OpenAI thread. No message was sent.")
        }
        if config.projectRoot != nil, response["thread"]["projectId"] != params["projectId"] {
            _ = try? await transport.call("thread/unsubscribe", params: ["threadId": .string(id)], timeout: 5)
            throw ConductorError("Codex did not confirm the selected project. No message was sent.")
        }
        if response["thread"]["ephemeral"] != true {
            _ = try? await transport.call("thread/unsubscribe", params: ["threadId": .string(id)], timeout: 5)
            throw ConductorError("Codex did not confirm an ephemeral session. No message was sent.")
        }
        if let expected = params["runtimeWorkspaceRoots"].array?.first?.string,
           !Self.confirmsWorkspace(response, expected: expected) {
            _ = try? await transport.call("thread/unsubscribe", params: ["threadId": .string(id)], timeout: 5)
            throw ConductorError("Codex did not confirm the assigned workspace roots. No message was sent.")
        }
        guard let cwd = response["cwd"].string,
              URL(fileURLWithPath: cwd).resolvingSymlinksInPath().path == config.directory.resolvingSymlinksInPath().path else {
            throw ConductorError("Codex returned a different working directory. Check the worktree before retrying.")
        }
        let session = ThreadSession(id: id, model: response["model"].string)
        loaded[id] = (agent.id, session)
        installedPrompts[id] = config.systemPrompt
        return session
    }

    private static func input(_ message: DispatchMessage, prompt: String) -> JSONValue {
        var input: [JSONValue] = [["type": "text", "text": .string(prompt), "text_elements": []]]
        for file in message.files where ["png", "jpg", "jpeg", "webp", "gif"].contains(file.pathExtension.lowercased()) {
            guard let artifact = ProjectArtifact(selectedFile: file), artifact.kind == .image,
                  let local = artifact.availableURL else { continue }
            input.append(["type": "localImage", "path": .string(local.path)])
        }
        return .array(input)
    }

    static func turnParams(thread: String, message: DispatchMessage, prompt: String, config: ThreadConfiguration,
                           embedded: Bool = false) -> JSONValue {
        let settings = config.permissions
        let sandbox: JSONValue
        switch settings.sandbox(for: config.agent) {
        case .readOnly: sandbox = ["type": "readOnly", "networkAccess": false]
        case .workspace:
            sandbox = ["type": "workspaceWrite", "writableRoots": [], "networkAccess": false,
                       "excludeTmpdirEnvVar": false, "excludeSlashTmp": false]
        case .full: sandbox = ["type": "dangerFullAccess"]
        }
        var params: JSONValue = [
            "threadId": .string(thread), "clientUserMessageId": .string(message.id),
            "input": input(message, prompt: prompt), "cwd": .string(config.directory.path),
            "approvalPolicy": settings.approvalPolicy, "approvalsReviewer": settings.reviewer,
            "sandboxPolicy": sandbox
        ]
        if embedded, settings.sandbox(for: config.agent) == .workspace {
            params["runtimeWorkspaceRoots"] = [.string(physicalRoot(config.directory.path) ?? config.directory.path)]
        }
        if let model = config.agent.model.model { params["model"] = .string(model) }
        config.agent.model.applySpeed(to: &params)
        if let effort = config.agent.model.effort { params["effort"] = .string(effort) }
        return params
    }

    static func promptUpdate(thread: String, prompt: String) -> JSONValue {
        let text = "The project owner replaced this role’s instructions. Supersede all prior Conductor role prompts and standing instructions with the following. The thread identity, tools and access controls still apply.\n\n" +
            (prompt.isEmpty ? "No custom role instructions." : prompt)
        return ["threadId": .string(thread), "items": [
            ["type": "message", "role": "developer", "content": [["type": "input_text", "text": .string(text)]]]
        ]]
    }

    func start(thread: String, message: DispatchMessage, prompt: String, config: ThreadConfiguration) async throws -> String {
        guard !retiredThreads.contains(thread) else { throw UnconfirmedDelivery() }
        try await requireChatGPT()
        if let rolePrompt = config.systemPrompt, installedPrompts[thread] != rolePrompt {
            // A live thread keeps its original instructions. Deliver a replacement
            // as a developer message before accepting another user turn.
            _ = try await transport.call("thread/inject_items", params: Self.promptUpdate(thread: thread, prompt: rolePrompt))
            installedPrompts[thread] = rolePrompt
        }
        let params = Self.turnParams(thread: thread, message: message, prompt: prompt, config: config,
                                     embedded: transport.isEmbedded)
        let result = try await deliver("turn/start", thread: thread, params: params)
        guard let id = result["turn"]["id"].string else { throw ConductorError("Missing Codex turn ID.") }
        return id
    }

    func steer(thread: String, turn: String, message: DispatchMessage, prompt: String) async throws {
        let response = try await deliver("turn/steer", thread: thread, params: [
            "threadId": .string(thread), "expectedTurnId": .string(turn), "clientUserMessageId": .string(message.id),
            "input": Self.input(message, prompt: prompt)
        ])
        guard response["turnId"].string == turn else { throw ConductorError("The target turn changed during delivery.") }
    }

    private func deliver(_ method: String, thread: String, params: JSONValue) async throws -> JSONValue {
        guard !retiredThreads.contains(thread) else { throw UnconfirmedDelivery() }
        do {
            return try await transport.call(method, params: params, timeout: deliveryTimeout)
        } catch is UnconfirmedDelivery {
            // Detach immediately. The caller may already be cancelled, so let
            // cleanup run independently and gate only this agent's next open.
            if let owner = loaded.removeValue(forKey: thread) {
                retiredThreads.insert(thread)
                installedPrompts[thread] = nil
                let observed = observedTurns.removeValue(forKey: thread)
                // Codex accepts an empty turn ID for a startup interrupt.
                let target = params["expectedTurnId"].string ?? observed ?? ""
                retirements[owner.agentID] = Task { [transport] in
                    let interrupt = try? await transport.call("turn/interrupt", params: [
                        "threadId": .string(thread), "turnId": .string(target)
                    ], timeout: 10)
                    let release = try? await transport.call("thread/unsubscribe", params: [
                        "threadId": .string(thread)
                    ], timeout: 10)
                    return release?["status"] == "notLoaded" ||
                        (interrupt?.object?.isEmpty == true && release?["status"] == "unsubscribed")
                }
            }
            throw UnconfirmedDelivery()
        }
    }

    func interrupt(thread: String, turn: String) async throws {
        _ = try await transport.call("turn/interrupt", params: ["threadId": .string(thread), "turnId": .string(turn)])
    }

    func suspend(thread: String) async {
        // Unsubscribing destroys an ephemeral session. Preserve the live
        // coordinator's context while the dispatcher releases its slot.
    }

    func release(thread: String) async {
        observedTurns[thread] = nil
        installedPrompts.removeValue(forKey: thread)
        guard loaded.removeValue(forKey: thread) != nil else { return }
        _ = try? await transport.call("thread/unsubscribe", params: ["threadId": .string(thread)], timeout: 10)
    }

    func respond(_ request: JSONValue, result: JSONValue) async throws {
        try await transport.reply(id: request, result: result)
    }

    func finish(_ call: ToolCall, text: String, success: Bool) async throws {
        try await respond(call.id, result: [
            "success": .bool(success),
            "contentItems": [["type": "inputText", "text": .string(text)]]
        ])
    }

    func stop() async {
        relay?.cancel()
        relay = nil
        loaded.removeAll()
        installedPrompts.removeAll()
        sink.finish()
        await transport.stop()
    }
}

extension ModelSelection {
    // Do not leave a sticky priority override on a reused thread.
    func applySpeed(to params: inout JSONValue) {
        if let fastMode { params["serviceTierForTurn"] = .string(fastMode ? "priority" : "default") }
    }
}

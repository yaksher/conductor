import Foundation

/// A single command item can produce multiple requests, including input to a
/// running process. Use the original RPC ID to correlate each response.
public struct Approval: Codable, Identifiable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case command = "item/commandExecution/requestApproval"
        case files = "item/fileChange/requestApproval"
        case permissions = "item/permissions/requestApproval"
        case question = "item/tool/requestUserInput"
        case elicitation = "mcpServer/elicitation/request"
        case legacyCommand = "execCommandApproval"
        case legacyPatch = "applyPatchApproval"
    }

    public let id: JSONValue
    public let kind: Kind
    public let params: JSONValue
    /// Optional item/started payload. The patch arrives on the item, while
    /// the approval request itself carries only an item ID.
    public let item: JSONValue

    public init?(id: JSONValue, method: String, params: JSONValue, item: JSONValue = .null) {
        guard let kind = Kind(rawValue: method), id.int != nil || id.string != nil else { return nil }
        self.id = id
        self.kind = kind
        self.params = params
        self.item = item["id"].string != nil && item["id"] == params["itemId"] ? item : .null
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        guard let request = try Approval(id: fields.decode(JSONValue.self, forKey: .id),
                                         method: fields.decode(String.self, forKey: .kind),
                                         params: fields.decode(JSONValue.self, forKey: .params),
                                         item: fields.decode(JSONValue.self, forKey: .item)) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid approval."))
        }
        self = request
    }

    public var method: String { kind.rawValue }
    public var threadID: String? { params["threadId"].string ?? params["conversationId"].string }
    public var turnID: String? { params["turnId"].string }
    public var title: String {
        switch kind {
        case .command, .legacyCommand:
            if params["networkApprovalContext"] != .null { return "Allow network access?" }
            switch params["kind"].string {
            case "writeStdin": return "Send input to the terminal?"
            case "humanCommand": return "Review this command in person"
            default: return "Run this command?"
            }
        case .files, .legacyPatch: return "Allow file changes?"
        case .permissions: return "Grant additional access?"
        case .question: return "Your input is needed"
        case .elicitation: return "Request from \(params["serverName"].string ?? "an MCP server")"
        }
    }

    public var command: String? {
        if kind == .legacyCommand { return Self.arguments(params["command"]) }
        guard kind == .command else { return nil }
        if let command = params["command"].string { return command }
        // A terminal write and a nested command may share the parent item's
        // ID without sharing its command. Never present that as the new input.
        guard params["kind"] != "writeStdin", params["approvalId"] == .null else { return nil }
        return item["command"].string
    }

    public struct FileChange: Identifiable, Sendable {
        public let id: Int
        public let path: String
        public let operation: String
        public let destination: String?
        public let diff: String
    }

    public var fileChanges: [FileChange] {
        let changes: [JSONValue]
        switch kind {
        case .legacyPatch:
            let files = params["fileChanges"]
            changes = (files.object?.keys.sorted() ?? []).map { path -> JSONValue in
                let change = files[path]
                return ["path": .string(path), "kind": change,
                        "diff": change["unified_diff"] == .null ? change["content"] : change["unified_diff"]]
            }
        case .files: changes = item["changes"].array ?? []
        default: return []
        }
        let parsed = changes.enumerated().compactMap { index, change -> FileChange? in
            guard let path = change["path"].string, !path.isEmpty,
                  let operation = change["kind"]["type"].string,
                  ["add", "delete", "update"].contains(operation),
                  let diff = change["diff"].string else { return nil }
            return FileChange(id: index, path: path, operation: operation,
                              destination: change["kind"]["move_path"].string, diff: diff)
        }
        // Don't present a partial patch as the full set of requested changes.
        return parsed.count == changes.count ? parsed : []
    }

    public var hasReviewContext: Bool {
        switch kind {
        case .command, .legacyCommand:
            let network = params["networkApprovalContext"]
            if network != .null {
                guard let host = network["host"].string, !host.isEmpty,
                      let transport = network["protocol"].string else { return false }
                return ["http", "https", "socks5Tcp", "socks5Udp"].contains(transport)
            }
            return command?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        case .files, .legacyPatch: return !fileChanges.isEmpty
        case .permissions: return !capabilities.isEmpty
        case .question, .elicitation: return fields != nil
        }
    }

    /// Safe response when dismissing a pending request. Legacy denial has a
    /// different shape from the string decision used by v2.
    public var denial: JSONValue {
        switch kind {
        case .command, .files:
            let offered = params["availableDecisions"].array ?? []
            if offered.contains("cancel"), !offered.contains("decline") { return ["decision": "cancel"] }
            return ["decision": "decline"]
        case .legacyCommand, .legacyPatch:
            return ["decision": ["denied": ["rejection": "Declined by the user."]]]
        case .permissions: return ["permissions": [:], "scope": "turn"]
        case .question: return ["answers": [:]]
        case .elicitation: return ["action": "decline", "content": .null, "_meta": .null]
        }
    }

    public struct Option: Identifiable, Hashable, Sendable {
        public enum Effect: Sendable { case once, session, rule, decline, cancel }
        public let title: String
        public let effect: Effect
        public let response: JSONValue
        public let detail: String?
        public var id: JSONValue { response }

        /// The quoted scope of an execution policy amendment, when offered.
        public var commandPrefix: String? {
            response["decision"]["acceptWithExecpolicyAmendment"] == .null ? nil : detail
        }

        fileprivate init(_ title: String, _ effect: Effect, _ response: JSONValue, detail: String? = nil) {
            self.title = title
            self.effect = effect
            self.response = response
            self.detail = detail
        }
    }

    /// Explicit decisions take precedence over suggestions. Older servers
    /// can send the proposed amendments without availableDecisions.
    public var options: [Option] {
        let decline = Option("Decline", .decline, denial)
        switch kind {
        case .command, .files:
            var available: [JSONValue]
            if params["availableDecisions"] != .null {
                available = params["availableDecisions"].array ?? []
            } else {
                available = ["accept"]
                if kind == .files, let root = params["grantRoot"].string, !root.isEmpty {
                    available.append("acceptForSession")
                }
                if kind == .command {
                    let prefix = params["proposedExecpolicyAmendment"]
                    if prefix != .null {
                        available.append(["acceptWithExecpolicyAmendment": ["execpolicy_amendment": prefix]])
                    }
                    for rule in params["proposedNetworkPolicyAmendments"].array ?? [] {
                        available.append(["applyNetworkPolicyAmendment": ["network_policy_amendment": rule]])
                    }
                }
                available += ["decline", "cancel"]
            }
            var seen = Set<JSONValue>()
            let reviewable = hasReviewContext
            var choices = available.filter { seen.insert($0).inserted }.compactMap {
                reviewable || $0 == "decline" || $0 == "cancel" ? decision($0) : nil
            }
            if !choices.contains(where: { $0.effect == .decline || $0.effect == .cancel }) {
                choices.append(decline)
            }
            return choices
        case .legacyCommand, .legacyPatch:
            guard hasReviewContext else { return [decline] }
            var choices = [Option("Allow once", .once, ["decision": "approved"])]
            if kind == .legacyPatch, let root = params["grantRoot"].string, !root.isEmpty {
                choices.append(Option("Allow for this session", .session, ["decision": "approved_for_session"], detail: root))
            }
            return choices + [decline, Option("Stop turn", .cancel, ["decision": "abort"])]
        case .permissions: return [decline]
        case .question: return [Option("Skip", .decline, denial)]
        case .elicitation:
            return [decline, Option("Cancel", .cancel, ["action": "cancel", "content": .null, "_meta": .null])]
        }
    }

    private func decision(_ value: JSONValue) -> Option? {
        let response: JSONValue = ["decision": value]
        switch value {
        case "decline": return Option("Decline", .decline, response)
        case "cancel": return Option("Stop turn", .cancel, response)
        default: break
        }
        let action = params["kind"].string ?? "command"
        guard kind == .files || ((params["kind"] == .null || params["kind"].string != nil)
              && ["command", "humanCommand", "writeStdin"].contains(action)) else { return nil }
        if value == "accept" { return Option("Allow once", .once, response) }
        // A mandatory human review must never become a reusable exception.
        guard action != "humanCommand" else { return nil }
        if value == "acceptForSession" {
            if kind == .files && params["grantRoot"].string?.isEmpty != false { return nil }
            return Option("Allow for this session", .session, response, detail: params["grantRoot"].string)
        }
        guard kind == .command, value.object?.count == 1 else { return nil }
        let exec = value["acceptWithExecpolicyAmendment"]
        if exec.object?.count == 1, let prefix = Self.arguments(exec["execpolicy_amendment"]) {
            return Option("Always allow this prefix", .rule, response, detail: prefix)
        }
        let policy = value["applyNetworkPolicyAmendment"]
        let amendment = policy["network_policy_amendment"]
        guard policy.object?.count == 1, amendment.object?.count == 2,
              let host = amendment["host"].string, !host.isEmpty else { return nil }
        switch amendment["action"] {
        case "allow": return Option("Always allow this host", .rule, response, detail: host)
        case "deny": return Option("Always block this host", .rule, response, detail: host)
        default: return nil
        }
    }

    /// Preserve the boundaries of each argument in command previews.
    private static func arguments(_ value: JSONValue) -> String? {
        guard let argv = value.array, let executable = argv.first?.string, !executable.isEmpty,
              argv.allSatisfy({ $0.string != nil }) else { return nil }
        let safe = CharacterSet(charactersIn: "_-./:=+@%,0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")
        return argv.compactMap(\.string).map { s in
            if !s.isEmpty, safe.isSuperset(of: CharacterSet(charactersIn: s)) { return s }
            return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }.joined(separator: " ")
    }

    /// Grant only requested capability groups. Keep any deny entries alongside
    /// the paths they constrain, including during a partial grant.
    public var capabilities: [String: JSONValue] {
        guard kind == .permissions else { return [:] }
        return (params["permissions"].object ?? [:]).filter { name, value in
            switch name {
            case "network": return value["enabled"] == true && value.object?.count == 1
            case "fileSystem": return Self.validFilesystemRequest(value)
            default: return false
            }
        }
    }

    private static func validFilesystemRequest(_ value: JSONValue) -> Bool {
        let supported = Set(["read", "write", "globScanMaxDepth", "entries"])
        guard let object = value.object, Set(object.keys).isSubset(of: supported),
              value["globScanMaxDepth"] == .null || (value["globScanMaxDepth"].int ?? -1) >= 0 else { return false }
        var requestingAccess = false
        for key in ["read", "write"] where value[key] != .null {
            guard let paths = value[key].array, paths.allSatisfy({ $0.string?.isEmpty == false }) else { return false }
            if !paths.isEmpty { requestingAccess = true }
        }
        if value["entries"] != .null {
            guard let entries = value["entries"].array else { return false }
            for entry in entries {
                let path = entry["path"]
                guard entry.object?.count == 2, path.object?.count == 2,
                      let access = entry["access"].string,
                      ["read", "write", "deny"].contains(access) else { return false }
                switch path["type"] {
                case "path": guard path["path"].string?.isEmpty == false else { return false }
                case "glob_pattern": guard path["pattern"].string?.isEmpty == false else { return false }
                case "special":
                    let special = path["value"]
                    switch special["kind"] {
                    case "root", "minimal", "tmpdir", "slash_tmp":
                        guard special.object?.count == 1 else { return false }
                    case "project_roots":
                        guard special.object?.keys.allSatisfy({ ["kind", "subpath"].contains($0) }) == true,
                              special["subpath"] == .null || special["subpath"].string != nil else { return false }
                    default: return false
                    }
                default: return false
                }
                if access != "deny" { requestingAccess = true }
            }
        }
        return requestingAccess
    }

    public func permissionResponse(scope: String, including names: Set<String>, strictAutoReview: Bool = false) -> JSONValue? {
        guard kind == .permissions, scope == "turn" || scope == "session",
              !names.isEmpty, names.isSubset(of: capabilities.keys) else { return nil }
        var response: [String: JSONValue] = [
            "permissions": .object(capabilities.filter { names.contains($0.key) }),
            "scope": .string(scope)
        ]
        if strictAutoReview { response["strictAutoReview"] = true }
        return .object(response)
    }
}

// MARK: - User input and MCP elicitation

extension Approval {
    public struct Field: Identifiable, Sendable {
        public struct Choice: Identifiable, Sendable {
            public let id: JSONValue
            public let label: String
            public let detail: String?
        }

        public let id: String
        public let title: String
        public let detail: String?
        public let choices: [Choice]
        public let required: Bool
        public let secure: Bool
        public let acceptsText: Bool
        fileprivate let schema: JSONValue
        public var multiple: Bool { schema["type"] == "array" }
        public var format: String? { schema["format"].string }
        public var initialValue: JSONValue {
            secure ? .null : validated(schema["default"]) ?? .null
        }
        public var placeholder: String {
            switch schema["type"] {
            case "integer": return "Whole number"
            case "number": return "Number"
            default:
                switch format {
                case "email": return "name@example.com"
                case "uri": return "https://example.com"
                case "date": return "YYYY-MM-DD"
                case "date-time": return "YYYY-MM-DDThh:mm:ssZ"
                default: return choices.isEmpty ? "Your answer" : "Another answer"
                }
            }
        }

        public func accepts(_ value: JSONValue) -> Bool {
            value == .null ? !required : validated(value) != nil
        }

        fileprivate init?(question: JSONValue) {
            guard let id = question["id"].string, !id.isEmpty,
                  let title = question["question"].string, !title.isEmpty,
                  question["options"] == .null || question["options"].array != nil,
                  question["isSecret"] == .null || question["isSecret"].bool != nil else { return nil }
            self.id = id
            self.title = title
            detail = question["header"].string
            required = true
            secure = question["isSecret"].bool == true
            schema = ["type": "string", "minLength": 1]
            let options = question["options"].array ?? []
            choices = options.compactMap { option in
                guard let label = option["label"].string, !label.isEmpty else { return nil }
                return Choice(id: .string(label), label: label, detail: option["description"].string)
            }
            guard choices.count == options.count, Set(choices.map(\.id)).count == choices.count else { return nil }
            acceptsText = choices.isEmpty || question["isOther"].bool == true
        }

        fileprivate init?(id: String, schema: JSONValue, required: Bool) {
            self.id = id
            self.schema = schema
            self.required = required
            title = schema["title"].string ?? id
            detail = schema["description"].string
            // MCP credentials belong in the external URL flow. Only Codex's
            // own tool input questions can use secure text fields.
            guard schema["writeOnly"] != true, schema["format"] != "password" else { return nil }
            secure = false
            let list = schema["type"] == "array" ? schema["items"] : schema
            switch schema["type"] {
            case "boolean":
                choices = [Choice(id: true, label: "Yes", detail: nil), Choice(id: false, label: "No", detail: nil)]
            case "number", "integer":
                choices = []
            case "string", "array":
                if let format = schema["format"].string,
                   !["date", "date-time", "email", "uri"].contains(format) { return nil }
                if let constants = list["oneOf"].array ?? list["anyOf"].array {
                    choices = constants.compactMap { value in
                        guard let label = value["title"].string, let raw = value["const"].string else { return nil }
                        return Choice(id: .string(raw), label: label, detail: raw == label ? nil : raw)
                    }
                    guard !choices.isEmpty, choices.count == constants.count else { return nil }
                } else if let options = list["enum"].array {
                    let names = list["enumNames"].array?.compactMap(\.string) ?? []
                    guard list["enumNames"] == .null || names.count == options.count else { return nil }
                    choices = options.enumerated().compactMap { index, option in
                        guard let raw = option.string else { return nil }
                        let label = index < names.count ? names[index] : raw
                        return Choice(id: option, label: label, detail: label == raw ? nil : raw)
                    }
                    guard !choices.isEmpty, choices.count == options.count else { return nil }
                } else {
                    guard schema["type"] == "string", list["enum"] == .null,
                          list["oneOf"] == .null, list["anyOf"] == .null else { return nil }
                    choices = []
                }
            default: return nil
            }
            guard Set(choices.map(\.id)).count == choices.count else { return nil }
            acceptsText = choices.isEmpty
        }

        fileprivate func validated(_ value: JSONValue) -> JSONValue? {
            if multiple {
                guard let values = value.array, Set(values).count == values.count,
                      values.count >= (schema["minItems"].int ?? 0),
                      values.count <= (schema["maxItems"].int ?? Int.max),
                      Set(values).isSubset(of: choices.map(\.id)) else { return nil }
                return value
            }
            if !acceptsText { return choices.first { $0.id == value }?.id }
            if schema["type"] == "string" {
                guard let text = value.string, text.unicodeScalars.count >= (schema["minLength"].int ?? 0),
                      text.unicodeScalars.count <= (schema["maxLength"].int ?? Int.max) else { return nil }
                if let format, !Self.validFormat(format, text) { return nil }
                return value
            }
            let raw = value.string ?? value.compact
            guard let number = Double(raw), number.isFinite,
                  number >= (Double(schema["minimum"].compact) ?? -.infinity),
                  number <= (Double(schema["maximum"].compact) ?? .infinity) else { return nil }
            if schema["type"] == "integer" { return Int(raw).map(JSONValue.int) }
            return .double(number)
        }

        private static func validFormat(_ format: String, _ text: String) -> Bool {
            switch format {
            case "email":
                let parts = text.split(separator: "@", omittingEmptySubsequences: false)
                return parts.count == 2 && parts.allSatisfy { !$0.isEmpty } && !text.contains(where: \.isWhitespace)
            case "uri":
                return URL(string: text, encodingInvalidCharacters: false)?.scheme != nil
            case "date":
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.dateFormat = "yyyy-MM-dd"
                guard let date = formatter.date(from: text) else { return false }
                return formatter.string(from: date) == text
            case "date-time":
                let formatter = ISO8601DateFormatter()
                if formatter.date(from: text) != nil { return true }
                formatter.formatOptions.insert(.withFractionalSeconds)
                return formatter.date(from: text) != nil
            default: return false
            }
        }
    }

    public var elicitationURL: URL? {
        guard kind == .elicitation, params["mode"] == "url", let raw = params["url"].string,
              let url = URL(string: raw, encodingInvalidCharacters: false), url.user == nil, url.password == nil,
              let host = url.host, !host.isEmpty,
              url.scheme?.lowercased() == "https" ||
                (url.scheme?.lowercased() == "http" && ["localhost", "127.0.0.1", "[::1]"].contains(host))
        else { return nil }
        return url
    }

    /// Nil indicates an unsupported form. In particular, clients must never
    /// fake the response to an out-of-band user verification challenge.
    public var fields: [Field]? {
        switch kind {
        case .question:
            guard let questions = params["questions"].array, !questions.isEmpty else { return nil }
            let fields = questions.compactMap(Field.init(question:))
            guard fields.count == questions.count, Set(fields.map(\.id)).count == fields.count else { return nil }
            return fields
        case .elicitation:
            guard params["serverName"].string?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
                  params["message"].string?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            else { return nil }
            if params["mode"] == "url" { return elicitationURL != nil ? [] : nil }
            // MCP 2025-11-25 defaults to form mode when the mode is omitted.
            if let mode = params.object?["mode"], !["form", "openai/form", "openaiForm"].contains(mode) { return nil }
            let schema = params["requestedSchema"]
            guard schema["type"] == "object", let properties = schema["properties"].object,
                  schema["required"] == .null || schema["required"].array != nil else { return nil }
            let required = schema["required"].array ?? []
            let names = Set(required.compactMap(\.string))
            guard names.count == required.count, names.isSubset(of: properties.keys) else { return nil }
            let fields = properties.keys.sorted().compactMap { key in
                Field(id: key, schema: schema["properties"][key], required: names.contains(key))
            }
            return fields.count == properties.count ? fields : nil
        default: return nil
        }
    }

    /// Convert raw UI entries to typed values. A form can be accepted only
    /// after every required entry is present and all responses validate.
    public func formResponse(_ values: [String: JSONValue]) -> JSONValue? {
        guard let fields, Set(values.keys).isSubset(of: fields.map(\.id)) else { return nil }
        var result: [String: JSONValue] = [:]
        for field in fields {
            guard let raw = values[field.id], raw != .null else {
                if field.required { return nil }
                continue
            }
            guard let value = field.validated(raw) else { return nil }
            result[field.id] = kind == .question ? ["answers": [value]] : value
        }
        if kind == .question { return ["answers": .object(result)] }
        return ["action": "accept", "content": params["mode"] == "url" ? .null : .object(result), "_meta": .null]
    }
}

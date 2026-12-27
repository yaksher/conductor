import Foundation
import XCTest
@testable import ConductorCore

final class ApprovalTests: XCTestCase {
    private func request(_ kind: Approval.Kind, _ params: JSONValue, item: JSONValue = .null) -> Approval {
        Approval(id: "rpc-42", method: kind.rawValue, params: params, item: item)!
    }

    private func form(_ properties: JSONValue, required: JSONValue = [], mode: JSONValue = "form") -> Approval {
        request(.elicitation, [
            "mode": mode, "serverName": "Tasks", "message": "Confirm settings",
            "requestedSchema": ["type": "object", "properties": properties, "required": required]
        ])
    }

    func testUnknownRequestAndInvalidRPCIdentifiersFailClosed() {
        XCTAssertNil(Approval(id: 1, method: "custom/requestApproval", params: [:]))
        XCTAssertNil(Approval(id: true, method: Approval.Kind.command.rawValue, params: [:]))
        XCTAssertNil(Approval(id: .null, method: Approval.Kind.files.rawValue, params: [:]))
        let unsupported = request(.command, ["kind": "futureKind", "command": "id"])
        XCTAssertEqual(unsupported.options.map(\.effect), [.decline, .cancel])
        XCTAssertEqual(request(.command, [:]).options.map(\.effect), [.decline, .cancel])
        XCTAssertEqual(request(.command, ["command": "id", "availableDecisions": []]).options.map(\.effect), [.decline])
    }

    func testApprovalIDsScopeRequestsAndPromptContext() {
        let params: JSONValue = ["threadId": "thread", "turnId": "turn", "itemId": "item", "kind": "command"]
        let item: JSONValue = ["type": "commandExecution", "id": "item", "command": "echo hello"]
        let pending = request(.command, params, item: item)
        XCTAssertEqual(pending.id, "rpc-42")
        XCTAssertEqual(pending.method, "item/commandExecution/requestApproval")
        XCTAssertEqual(pending.threadID, "thread")
        XCTAssertEqual(pending.turnID, "turn")
        XCTAssertEqual(pending.command, "echo hello")
        XCTAssertNil(request(.command, ["itemId": "other"], item: item).command)
        XCTAssertNil(request(.command, ["itemId": "item", "kind": "writeStdin"], item: item).command)
        XCTAssertNil(request(.command, ["itemId": "item", "approvalId": "nested"], item: item).command)
        let input = request(.command, ["itemId": "item", "kind": "writeStdin", "command": "continue"], item: item)
        XCTAssertEqual(input.command, "continue")
        XCTAssertEqual(input.options.first?.response, ["decision": "accept"])
    }

    func testExplicitChoicesRestrictDecisionsAndKeepServerOrder() {
        let params: JSONValue = [
            "command": "ls", "proposedExecpolicyAmendment": ["ls"],
            "availableDecisions": ["acceptForSession", "accept", "accept", "unknown", "cancel"]
        ]
        let approval = request(.command, params)
        XCTAssertEqual(approval.options.map(\.effect), [.session, .once, .cancel])
        XCTAssertEqual(approval.denial, ["decision": "cancel"])
        XCTAssertEqual(approval.options.map(\.response), [
            ["decision": "acceptForSession"], ["decision": "accept"], ["decision": "cancel"]
        ])
    }

    func testHumanReviewCannotCreatePersistentOrSessionExceptions() {
        let prefix: JSONValue = ["acceptWithExecpolicyAmendment": ["execpolicy_amendment": ["git", "add"]]]
        let network: JSONValue = ["applyNetworkPolicyAmendment": [
            "network_policy_amendment": ["host": "example.org", "action": "allow"]
        ]]
        let human = request(.command, [
            "kind": "humanCommand", "command": "git add docs",
            "availableDecisions": ["accept", "acceptForSession", prefix, network, "decline"]
        ])
        XCTAssertEqual(human.options.map(\.response), [["decision": "accept"], human.denial])
        let implicit = request(.command, [
            "kind": "humanCommand", "command": "git add docs", "proposedExecpolicyAmendment": ["git", "add"]
        ])
        XCTAssertEqual(implicit.options.map(\.effect), [.once, .decline, .cancel])
    }

    func testExecPolicyRulePreservesArgumentBoundariesAndWireObject() {
        let prefix: JSONValue = ["git", "-C", "/a b", "it's", ""]
        let rule: JSONValue = ["acceptWithExecpolicyAmendment": ["execpolicy_amendment": prefix]]
        let offered = request(.command, [
            "command": "git status", "availableDecisions": [
                rule, ["acceptWithExecpolicyAmendment": ["execpolicy_amendment": []]],
                ["acceptWithExecpolicyAmendment": ["execpolicy_amendment": [1]]], "cancel"
            ]
        ])
        XCTAssertEqual(offered.options.map(\.effect), [.rule, .cancel])
        XCTAssertEqual(offered.options.first?.response, ["decision": rule])
        XCTAssertEqual(offered.options.first?.detail, "git -C '/a b' 'it'\\''s' ''")
        let fallback = request(.command, ["command": "git status", "proposedExecpolicyAmendment": prefix])
        XCTAssertEqual(fallback.options.map(\.effect), [.once, .rule, .decline, .cancel])
        XCTAssertEqual(fallback.options[1].response, ["decision": rule])
        XCTAssertEqual(fallback.options[1].commandPrefix, "git -C '/a b' 'it'\\''s' ''")
    }

    func testEachCommandPrefixStaysWithItsOwnDecision() {
        let first: JSONValue = ["acceptWithExecpolicyAmendment": [
            "execpolicy_amendment": ["tool", "two words", ""]
        ]]
        let second: JSONValue = ["acceptWithExecpolicyAmendment": [
            "execpolicy_amendment": ["tool", "it's", "line\nbreak"]
        ]]
        let host: JSONValue = ["applyNetworkPolicyAmendment": [
            "network_policy_amendment": ["host": "example.org", "action": "allow"]
        ]]
        let offered = request(.command, [
            "command": "tool --complete-command",
            "availableDecisions": ["accept", first, host, "acceptForSession", second, "decline"]
        ])
        XCTAssertEqual(offered.options.map(\.commandPrefix), [
            nil, "tool 'two words' ''", nil, nil, "tool 'it'\\''s' 'line\nbreak'", nil
        ])
        XCTAssertEqual(offered.options.map(\.response), [
            ["decision": "accept"], ["decision": first], ["decision": host],
            ["decision": "acceptForSession"], ["decision": second], ["decision": "decline"]
        ])
    }

    func testNetworkPromptAllowsOnlyKnownHostRuleActions() {
        let context: JSONValue = ["host": "docs.example.org", "protocol": "https"]
        let allow: JSONValue = ["host": "docs.example.org", "action": "allow"]
        let deny: JSONValue = ["host": "docs.example.org", "action": "deny"]
        let approval = request(.command, [
            "networkApprovalContext": context,
            "proposedNetworkPolicyAmendments": [allow, deny, ["host": "x", "action": "ask"]]
        ])
        XCTAssertEqual(approval.options.map(\.effect), [.once, .rule, .rule, .decline, .cancel])
        XCTAssertEqual(approval.options[1].detail, "docs.example.org")
        for (index, amendment) in [allow, deny].enumerated() {
            XCTAssertEqual(approval.options[index + 1].response, ["decision": [
                "applyNetworkPolicyAmendment": ["network_policy_amendment": amendment]
            ]])
        }
        let malformed = request(.command, ["command": "curl", "networkApprovalContext": ["host": 3]])
        XCTAssertEqual(malformed.options.map(\.effect), [.decline, .cancel])
    }

    func testFilePatchesRequireCorrelatedCompleteContextAndExplicitSessionRoot() {
        let params: JSONValue = ["itemId": "edit", "grantRoot": "/tmp/output"]
        let file: JSONValue = [
            "path": "old.swift", "kind": ["type": "update", "move_path": "new.swift"], "diff": "-old\n+new"
        ]
        let item: JSONValue = ["type": "fileChange", "id": "edit", "changes": [file]]
        let approval = request(.files, params, item: item)
        XCTAssertEqual(approval.fileChanges.first?.path, "old.swift")
        XCTAssertEqual(approval.fileChanges.first?.destination, "new.swift")
        XCTAssertEqual(approval.fileChanges.first?.diff, "-old\n+new")
        XCTAssertEqual(approval.options.map(\.effect), [.once, .session, .decline, .cancel])
        XCTAssertEqual(approval.options[1].detail, "/tmp/output")
        XCTAssertEqual(request(.files, ["itemId": "edit"], item: item).options.map(\.effect), [.once, .decline, .cancel])
        let partial: JSONValue = ["id": "edit", "changes": [file, ["kind": ["type": "future"]]]]
        XCTAssertEqual(request(.files, params, item: partial).options.map(\.effect), [.decline, .cancel])
        XCTAssertEqual(request(.files, params).options.map(\.effect), [.decline, .cancel])
    }

    func testLegacyApprovalResponsesUseReviewDecisionShape() {
        let command = request(.legacyCommand, ["conversationId": "legacy", "command": ["echo", "two words"]])
        XCTAssertEqual(command.command, "echo 'two words'")
        XCTAssertEqual(command.threadID, "legacy")
        XCTAssertEqual(command.denial, ["decision": ["denied": ["rejection": "Declined by the user."]]])
        XCTAssertEqual(command.options.map(\.response), [["decision": "approved"], command.denial, ["decision": "abort"]])
        let files = request(.legacyPatch, [
            "fileChanges": [
                "new": ["type": "add", "content": "new body"],
                "old": ["type": "update", "unified_diff": "+a", "move_path": "better"]
            ], "grantRoot": "/tmp"
        ])
        XCTAssertEqual(files.fileChanges.map(\.diff), ["new body", "+a"])
        XCTAssertEqual(files.fileChanges.last?.destination, "better")
        XCTAssertEqual(files.options[1].response, ["decision": "approved_for_session"])
    }

    func testPermissionGrantsIntersectKnownRequestedCapabilities() {
        let fs: JSONValue = [
            "read": ["/a"], "write": .null, "globScanMaxDepth": 4,
            "entries": [
                ["path": ["type": "path", "path": "/b"], "access": "read"],
                ["path": ["type": "special", "value": ["kind": "project_roots", "subpath": "docs"]], "access": "write"],
                ["path": ["type": "glob_pattern", "pattern": "**/.git"], "access": "deny"]
            ]
        ]
        let network: JSONValue = ["enabled": true]
        let approval = request(.permissions, ["permissions": ["network": network, "fileSystem": fs, "future": true]])
        XCTAssertEqual(approval.denial, ["permissions": [:], "scope": "turn"])
        XCTAssertNil(approval.permissionResponse(scope: "session", including: ["network", "future"]))
        XCTAssertNil(approval.permissionResponse(scope: "always", including: ["network"]))
        XCTAssertNil(approval.permissionResponse(scope: "turn", including: []))
        XCTAssertEqual(approval.permissionResponse(scope: "turn", including: ["network"]), [
            "permissions": ["network": network], "scope": "turn"
        ])
        XCTAssertEqual(approval.permissionResponse(scope: "session", including: ["fileSystem"], strictAutoReview: true), [
            "permissions": ["fileSystem": fs], "scope": "session", "strictAutoReview": true
        ])
    }

    func testPermissionRequestsWithUnknownFieldsOrMalformedPathsAreNeverUpgraded() {
        let bad: [JSONValue] = [
            ["read": [false]], ["read": []], ["write": [""]], ["write": ["/a"], "extra": "root"],
            ["entries": [["access": "read", "path": ["type": "special", "value": ["kind": "unknown"]]]]],
            ["entries": [["access": "future", "path": ["type": "path", "path": "/"]]]],
            ["entries": [["access": "deny", "path": ["type": "path", "path": "/"]]]]
        ]
        for fs in bad {
            let approval = request(.permissions, ["permissions": ["network": ["enabled": false], "fileSystem": fs]])
            XCTAssertTrue(approval.capabilities.isEmpty, fs.compact)
            XCTAssertNil(approval.permissionResponse(scope: "turn", including: ["fileSystem"]))
        }
    }

    func testUserInputUsesQuestionIdentifiersAndSeparateAnswers() {
        let approval = request(.question, ["questions": [
            ["id": "scope", "question": "Which files?", "options": [["label": "All", "description": "Every file"]]],
            ["id": "name", "question": "What label?", "isOther": true, "options": [["label": "Foo"]]],
            ["id": "code", "question": "Enter code", "isSecret": true, "options": .null]
        ]])
        XCTAssertEqual(approval.fields?.count, 3)
        XCTAssertEqual(approval.fields?.last?.secure, true)
        XCTAssertEqual(approval.denial, ["answers": [:]])
        XCTAssertNil(approval.formResponse(["scope": "invented", "name": "Name", "code": "123"]))
        XCTAssertNil(approval.formResponse(["scope": "All", "name": "Name"]))
        XCTAssertNil(approval.formResponse(["scope": "All", "name": "Name", "code": ""]))
        XCTAssertEqual(approval.formResponse(["scope": "All", "name": "Other", "code": "123"]), [
            "answers": ["scope": ["answers": ["All"]], "name": ["answers": ["Other"]], "code": ["answers": ["123"]]]
        ])
    }

    func testRejectsDuplicateQuestionIDsOrMalformedOptions() {
        let question: JSONValue = ["id": "x", "question": "Name?"]
        XCTAssertNil(request(.question, ["questions": [question, question]]).fields)
        XCTAssertNil(request(.question, ["questions": [["id": "a", "question": "?", "options": "incorrect"]]]).fields)
        XCTAssertNil(request(.question, ["questions": [["id": "a", "question": "?", "options": [["label": 1]]]]]).fields)
        XCTAssertNil(request(.question, ["questions": []]).formResponse([:]))
    }

    func testMCPFormsCoerceNumbersAndPreserveTypedValues() {
        let properties: JSONValue = [
            "count": ["type": "integer", "minimum": 0, "maximum": 8, "default": 3],
            "factor": ["type": "number", "minimum": 0.5],
            "selected": ["type": "boolean", "default": false],
            "title": ["type": "string", "minLength": 3, "maxLength": 8],
            "note": ["type": "string"]
        ]
        let values: [String: JSONValue] = ["count": "2", "factor": "1.25", "selected": false, "title": "Demo"]
        for mode: JSONValue in ["form", "openai/form", "openaiForm"] {
            let approval = form(properties, required: ["count", "factor", "selected", "title"], mode: mode)
            XCTAssertEqual(approval.fields?.first?.initialValue, 3)
            XCTAssertEqual(approval.fields?.first(where: { $0.id == "selected" })?.initialValue, false)
            XCTAssertEqual(approval.formResponse(values), [
                "action": "accept", "_meta": .null,
                "content": ["count": 2, "factor": 1.25, "selected": false, "title": "Demo"]
            ])
            for (key, raw) in [("count", "1.2"), ("count", "9"), ("factor", "nan"), ("factor", "0.25"),
                               ("selected", "yes"), ("title", "ab"), ("title", "very long"), ("unknown", "key")] {
                var invalid = values
                invalid[key] = .string(raw)
                XCTAssertNil(approval.formResponse(invalid))
            }
        }
    }

    func testMCPEnumsIncludeTitledLegacyAndMultiSelectForms() {
        let entries: JSONValue = [["const": "x", "title": "X label"], ["const": "y", "title": "Y label"]]
        let approval = form([
            "legacy": ["type": "string", "enum": ["a", "b"], "enumNames": ["A label", "B label"]],
            "single": ["type": "string", "oneOf": entries],
            "several": ["type": "array", "minItems": 1, "maxItems": 2, "items": ["anyOf": entries]],
            "other": ["type": "array", "items": ["type": "string", "enum": ["b", "c"]]]
        ], required: ["several"])
        XCTAssertEqual(approval.fields?.first?.choices.first?.label, "A label")
        XCTAssertEqual(approval.fields?.last?.choices.last?.label, "Y label")
        XCTAssertEqual(approval.formResponse(["legacy": "a", "single": "y", "several": ["x", "y"], "other": ["c"]]), [
            "action": "accept", "content": ["legacy": "a", "single": "y", "several": ["x", "y"], "other": ["c"]], "_meta": .null
        ])
        XCTAssertNil(approval.formResponse(["several": []]))
        XCTAssertNil(approval.formResponse(["several": ["x", "x"]]))
        XCTAssertNil(approval.formResponse(["several": ["z"]]))
        XCTAssertNil(approval.formResponse(["several": ["x"], "single": "Y label"]))
    }

    func testMCPFormatsAndRequiredValues() {
        for (format, valid, invalid) in [
            ("date", "2024-02-29", "2023-02-29"),
            ("date-time", "2026-01-01T00:00:00.000Z", "invalid"),
            ("email", "a@b.org", "@example.org"),
            ("uri", "https://example.org", "not a uri")
        ] {
            let approval = form(["x": ["type": "string", "format": .string(format)]], required: ["x"])
            XCTAssertNil(approval.formResponse([:]))
            XCTAssertNil(approval.formResponse(["x": .string(invalid)]))
            XCTAssertNotNil(approval.formResponse(["x": .string(valid)]))
        }
        XCTAssertNil(form(["a": ["type": "object"]]).formResponse([:]))
        XCTAssertNil(form([:], required: ["missing"]).formResponse([:]))
        XCTAssertNil(form([:], required: "malformed").formResponse([:]))
    }

    func testURLRequestsRestrictBrowserTargetsAndNeverFakeVerification() {
        for url: JSONValue in ["https://example.org/path", "http://localhost:8080/path", "http://127.0.0.1"] {
            let request = request(.elicitation, ["mode": "url", "url": url, "serverName": "Tasks", "message": "Authorize"])
            XCTAssertNotNil(request.elicitationURL)
            XCTAssertEqual(request.formResponse([:]), ["action": "accept", "content": .null, "_meta": .null])
        }
        for url: JSONValue in ["file:///etc/passwd", "http://example.org", "javascript:alert(1)",
                               "https://user@example.org/", "http://localhost.example.org/", "data:text/html,x"] {
            let request = request(.elicitation, ["mode": "url", "url": url, "serverName": "Tasks", "message": "Authorize"])
            XCTAssertNil(request.elicitationURL)
            XCTAssertNil(request.formResponse([:]))
        }
        let verification = request(.elicitation, ["mode": "openai/userVerification", "challenge": "challenge"])
        XCTAssertNil(verification.fields)
        XCTAssertNil(verification.formResponse([:]))
        XCTAssertEqual(verification.options.map(\.effect), [.decline, .cancel])
        XCTAssertEqual(verification.denial, ["action": "decline", "content": .null, "_meta": .null])
    }

    func testMCPRequestsNeedAnIdentifiedServerAndSafeFormSchema() {
        XCTAssertNil(form(["credential": ["type": "string", "format": "password"]]).fields)
        XCTAssertNil(form(["credential": ["type": "string", "writeOnly": true]]).fields)
        XCTAssertNil(request(.elicitation, ["mode": "url", "url": "https://example.org"]).fields)
        let legacy = request(.elicitation, [
            "serverName": "Tasks", "message": "Proceed?",
            "requestedSchema": ["type": "object", "properties": [:]]
        ])
        XCTAssertEqual(legacy.formResponse([:]), ["action": "accept", "content": [:], "_meta": .null])
        XCTAssertNil(form([:], mode: "unknown").formResponse([:]))
    }
}

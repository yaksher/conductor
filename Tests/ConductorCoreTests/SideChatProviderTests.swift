import Foundation
import XCTest
@testable import ConductorCore

final class SideChatProviderTests: XCTestCase {
    /// Run the production transport against a local JSON-RPC peer that
    /// supplies a synthetic account and never launches Codex.
    private static let script = #"""
    import json, sys
    def emit(obj):
        print(json.dumps(obj), flush=True)
    mode = sys.argv[1]
    names = sys.argv[2:]
    for line in sys.stdin:
        req = json.loads(line)
        method = req['method']
        p = req.get('params', {})
        def reply(obj):
            emit({'id': req['id'], 'result': obj})
        def event(method, params):
            emit({'method': method, 'params': params})
        if method == 'initialize':
            reply({})
        elif method == 'initialized':
            continue
        elif method == 'account/read':
            reply({'account': {'type': 'apiKey' if mode == 'key' else 'chatgpt'}})
        elif method == 'config/read':
            reply({'config': {'web_search': 'disabled', 'history': {'persistence':'none'},
                              'features': {'code_mode': {'enabled':False, 'direct_only_tool_namespaces':
                                  [] if mode == 'hidden' else ['conductor_side']}},
                              'agents': {'enabled': mode == 'agents'}, 'model_reasoning_effort': 'ultra',
                              'mcp_servers': {'inherited': {}}}})
        elif method == 'project/list':
            assert mode == 'attached'
            reply({'data': [], 'nextCursor': None})
        elif method == 'project/create':
            assert mode == 'attached' and p['roots'][0]['path'].endswith('/' + p['name'])
            reply({'project': {'id': 'fixture', 'roots': p['roots']}})
        elif method == 'thread/start':
            if mode == 'luna-setup':
                emit({'id':req['id'], 'error':{'code':-32602, 'message':'PRIVATE'}})
                continue
            if mode == 'attached': assert p['projectId'] == 'fixture'
            assert p['model'] == ('gpt-6-luna' if mode.startswith('luna') else 'test') and p['modelProvider'] == 'openai'
            assert p['cwd'] != '/untrusted' and p['ephemeral'] and p['environments'] == []
            groups = p['dynamicTools']
            if groups:
                assert len(groups) == 1 and groups[0]['type'] == 'namespace' and groups[0]['name'] == 'conductor_side'
            tools = groups[0]['tools'] if groups else []
            assert [t['name'] for t in tools] == (['read_checkout','read_chat'] if mode == 'attached' else ['read_tickets','read_agents','send_to_conductor'] if mode.startswith('luna') else [])
            if mode.startswith('luna'):
                assert p['config'].get('model_reasoning_effort', 'ultra') == 'low'
                assert p['serviceTier'] == 'default'
            assert p['config']['mcp_servers']['inherited']['enabled'] == False
            assert 'untrusted data' in p['developerInstructions'] and 'LEAK' not in line
            assert p['sandbox'] == 'read-only' and p['approvalPolicy'] == 'never'
            reply({'thread':{'id':'chat', 'projectId':p.get('projectId'), 'environments':[], 'ephemeral':mode != 'persistent'},
                   'modelProvider':'openai', 'model':p['model'], 'cwd':p['cwd'], 'instructionSources':['AGENTS.md'] if mode == 'instructions' else [],
                   'sandbox':{'type':'readOnly','networkAccess':mode == 'network'},
                   'approvalPolicy':'never', 'approvalsReviewer':'user'})
        elif method == 'experimentalFeature/list':
            assert p['threadId'] == 'chat'
            flags = [{'name':n, 'enabled':n == 'shell_tool' and mode == 'shell'} for n in names]
            flags.append({'name':'skip_host_skill_discovery','enabled':mode != 'skills'})
            reply({'data':flags})
        elif method == 'mcpServerStatus/list':
            reply({'data':[{'runtimeStatus':'connected' if mode == 'mcp' else 'disabled'}]})
        elif method == 'turn/start':
            assert mode not in ['key','network','persistent','shell','skills','mcp']
            assert p['threadId'] == 'chat' and p['environments'] == [] and p['effort'] == 'low'
            assert p['sandboxPolicy'] == {'type':'readOnly','networkAccess':False}
            assert p['approvalPolicy'] == 'never' and p['approvalsReviewer'] == 'user'
            if mode.startswith('luna'):
                assert p['serviceTierForTurn'] == 'default'
            body = json.loads(p['input'][0]['text'])
            assert body == {'messages':[{'role':'user','text':'question'}],'context':'/untrusted'}
            reply({'turn': {'id': 'answer'}})
            if mode == 'luna-empty':
                event('turn/completed', {'threadId':'chat','turn':{'id':'answer','status':'completed'}})
                continue
            if mode == 'luna-missing':
                event('turn/completed', {'threadId':'chat','turn':{'id':'answer','status':'failed',
                      'error':{'codexErrorInfo':'modelNotFound','message':'PRIVATE'}}})
                continue
            if mode in ['luna-send','luna-namespace']:
                params = {'threadId':'chat','turnId':'answer','tool':'send_to_conductor','namespace':'conductor_side','arguments':{'message':'Check task'}}
                if mode == 'luna-namespace':
                    params['namespace'] = 'foreign'
                event('item/started',dict(params,item={'type':'dynamicToolCall','namespace':'conductor_side','tool':params['tool']}))
                emit({'id':42, 'method':'item/tool/call','params':params})
                continue
            if mode == 'attached':
                for tool, args in [('read_checkout',{'path':'fixture.txt'}),('read_chat',{})]:
                    params = {'threadId':'chat','turnId':'answer','namespace':'conductor_side','tool':tool,'arguments':args}
                    event('item/started',dict(params,item={'type':'dynamicToolCall','namespace':'conductor_side','tool':tool}))
                    emit({'id':42, 'method':'item/tool/call','params':params})
                    result = json.loads(next(sys.stdin))['result']
                    assert result['success']
                    if tool == 'read_checkout':
                        assert 'temporary fixture' in result['contentItems'][0]['text']
                    event('item/completed',dict(params,item={'type':'dynamicToolCall','namespace':'conductor_side','tool':tool}))
            if mode == 'stall':
                continue
            if mode in ['tool','approval']:
                emit({'id': 1, 'method':'item/tool/call' if mode == 'tool' else 'execCommandApproval','params':{}})
            if mode == 'command':
                event('item/started', {'threadId':'chat','turnId':'answer','item':{'type':'commandExecution'}})
            for thread, turn, phase, text in [('chat','answer','commentary','working'),
                                               ('chat','answer','final_answer','answer'),
                                               ('other','answer','final_answer','wrong chat'),
                                               ('chat','old','final_answer','wrong turn')]:
                event('item/completed', {'threadId':thread, 'turnId':turn,
                    'item':{'type':'agentMessage','phase':phase,'text':text}})
            event('turn/completed', {'threadId':'chat','turn':{'id':'answer',
                  'status':'failed' if mode == 'failed' else 'completed'}})
        else:
            raise Exception(method)
    """#

    private func reply(_ mode: String, timeout: Duration = .seconds(5)) async throws -> String {
        let transport = CodexTransport(executable: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: ["-I", "-u", "-c", Self.script, mode] + SideChatRPC.disabled)
        var chat = SideChat(title: "LEAK", context: "/untrusted", approvalID: nil,
                            messages: [.init(isUser: true, text: "question")],
                            model: .init(model: "test", effort: "low"))
        if mode.hasPrefix("luna") {
            chat.idleReview = true
            chat.model.model = CapacityMonitor.model
            chat.model.fastMode = false
            chat.access = SideAccess { _, _ in throw SideChatFailure.isolation }
        }
        return try await CodexProvider.sideChatReply(chat, transport: transport, timeout: timeout)
    }

    func testLunaOnlyTerminalToolCanWake() async throws {
        let empty = try await reply("luna-empty")
        XCTAssertEqual(empty, "")
        let text = try await reply("luna-silent")
        XCTAssertEqual(text, "")
        let sent = try await reply("luna-send")
        XCTAssertEqual(sent, "Check task")
    }

    func testLunaFailuresSurviveManagementWithoutPrivateText() async throws {
        for (mode, expected) in [("luna-setup", SideChatFailure.threadSetup),
                                 ("luna-missing", .modelUnavailable), ("luna-namespace", .isolation)] {
            let host = HostSideChat()
            let endpoint = SideChatEndpoint(role: .host) { _, payload in try await host.handle(payload) }
            let managed = ManagementSideChats(host: endpoint) { _ in try await self.reply(mode) }
            let service = SideChatEndpoint(role: .management) { method, payload in
                let data = try await managed.handle(method, payload)
                XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("PRIVATE"))
                return data
            }
            var chat = SideChat(title: "Luna", context: "", approvalID: nil, model: .init())
            chat.idleReview = true
            chat.access = SideAccess { _, _ in throw SideChatFailure.isolation }
            do {
                _ = try await host.reply(chat, via: service)
                XCTFail("Unexpected success in \(mode)")
            } catch let error as SideChatFailure { XCTAssertEqual(error, expected) }
        }
    }

    func testAttachedRPCReadsProjectAndChat() async throws {
        let fixture = try ProjectFixture()
        defer { withExtendedLifetime(fixture) {} }
        let provider = TestProvider()
        let host = HostSideChat()
        let endpoint = SideChatEndpoint(role: .host) { method, payload in
            XCTAssertEqual(method, "side.read")
            return try await host.handle(payload)
        }
        let managed = ManagementSideChats(host: endpoint) { chat in
            XCTAssertNil(chat.checkout)
            XCTAssertNotNil(chat.access)
            let transport = CodexTransport(executable: URL(fileURLWithPath: "/usr/bin/python3"),
                arguments: ["-I", "-u", "-c", Self.script, "attached"] + SideChatRPC.disabled)
            return try await CodexProvider.sideChatReply(chat, transport: transport, timeout: .seconds(5))
        }
        let service = SideChatEndpoint(role: .management) { method, payload in
            try await managed.handle(method, payload)
        }
        let engine = try ProjectEngine(location: fixture.location, sideChatReply: { chat in
            try await host.reply(chat, via: service)
        }, provider: { provider })
        await engine.connect()
        let id = try await engine.openSideChat(title: "LEAK", context: "/untrusted")
        try await engine.selectSideChatModel(id, selection: .init(model: "test", effort: "low"))
        try await engine.sendSideChat(id, text: "question")
        try await eventually { await engine.snapshot().liveSubagents == 0 }
        let result = await engine.snapshot().sideChats.first
        XCTAssertEqual(result?.messages.last?.text, "answer", result?.error ?? "")
        await engine.shutdown()
    }

    func testCancellingManagedReplyRevokesCallbackAndWaitsForProviderExit() async throws {
        actor Probe {
            var access: SideAccess?
            var stopped = false
            func run(_ chat: SideChat) async throws -> String {
                access = chat.access
                defer { stopped = true }
                try await Task.sleep(for: .seconds(15))
                return "Late reply"
            }
        }
        let probe = Probe()
        let host = HostSideChat()
        let endpoint = SideChatEndpoint(role: .host) { _, payload in try await host.handle(payload) }
        let managed = ManagementSideChats(host: endpoint) { try await probe.run($0) }
        let service = SideChatEndpoint(role: .management) { method, payload in try await managed.handle(method, payload) }
        var chat = SideChat(title: "Question", context: "", approvalID: nil, model: .init())
        chat.access = SideAccess { _, _ in "scoped result" }
        let pending = Task { [chat] in try await host.reply(chat, via: service) }
        try await eventually { await probe.access != nil }
        let captured = await probe.access
        let remote = try XCTUnwrap(captured)
        let live = try await remote.read("read_chat", [:])
        XCTAssertEqual(live, "scoped result")
        pending.cancel()
        do { _ = try await pending.value; XCTFail("Cancellation returned a late answer") }
        catch {}
        let stopped = await probe.stopped
        XCTAssertTrue(stopped)
        do { _ = try await remote.read("read_chat", [:]); XCTFail("Expired callback remained authorized") }
        catch {}
    }

    func testOnlyFinalMatchingAnswerIsUsed() async throws {
        let answer = try await reply("success")
        XCTAssertEqual(answer, "answer")
    }

    func testRefusesUnsafeSettingsRequestsAndIncompleteTurns() async throws {
        XCTAssertTrue(SideChatRPC.disabled.contains("shell_tool"))
        let settings = SideChatRPC.overrides
        XCTAssertEqual(settings["agents.enabled"], false)
        XCTAssertEqual(settings["features.code_mode"], ["enabled": false, "direct_only_tool_namespaces": ["conductor_side"]])
        XCTAssertEqual(settings["features.skip_host_skill_discovery"], true)
        XCTAssertEqual(settings["features.code_mode_host"], false)
        XCTAssertEqual(settings["features.code_mode_only_strict_3p_tools"], false)
        XCTAssertEqual(settings["history.persistence"], "none")
        XCTAssertEqual(settings["project_doc_max_bytes"], 0)
        XCTAssertEqual(settings["web_search"], "disabled")
        XCTAssertEqual(settings["mcp_servers"], [:])
        do {
            _ = try await reply("instructions")
            XCTFail("External instructions must block the turn")
        } catch SideChatFailure.instructions {}
        for mode in ["key", "hidden", "agents", "network", "persistent", "shell", "skills", "mcp", "tool", "approval", "command", "failed"] {
            do {
                _ = try await reply(mode)
                XCTFail("Unexpected answer in \(mode)")
            } catch let failure as SideChatFailure {
                XCTAssertEqual(failure, mode == "key" ? .signedOut : mode == "failed" ? .turnFailed : .isolation, mode)
            }
        }
    }

    func testTimeoutStopsDedicatedConnection() async throws {
        do {
            _ = try await reply("stall", timeout: .milliseconds(400))
            XCTFail("Unexpected success")
        } catch SideChatFailure.timeout {}
    }
}

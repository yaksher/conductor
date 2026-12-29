import Darwin
import Foundation
import XCTest
@testable import ConductorCore

func verifyRoleBaseOnWire(_ transport: CodexTransport) async throws {
    let provider = CodexProvider(transport: transport) { model, role in
        model == "fixture" && role == .conductor ? "Role fixture" : nil
    }
    try await provider.connect()
    var agent = Agent.main
    agent.model.model = "fixture"
    let config = ThreadConfiguration(agent: agent, directory: URL(fileURLWithPath: "/tmp"), instructions: "Policy",
                                     permissions: .init(), tools: ProjectTools.definitions(.conductor),
                                     environment: [:], systemPrompt: "Saved")
    let session = try await provider.open(config)
    XCTAssertEqual(session.id, "thread")
    await provider.stop()
}

final class CodexTransportTests: XCTestCase {
    // Isolated Python is supplied with Xcode's developer tools. Use real pipes
    // so argument handling, cancellation and shutdown run through production I/O.
    private func server(_ mode: String = "normal") -> CodexTransport {
        CodexTransport(executable: URL(fileURLWithPath: "/usr/bin/python3"),
                       arguments: ["-I", "-u", "-c", Self.script, mode])
    }

    func testStdioRoleBaseOnWire() async throws {
        try await verifyRoleBaseOnWire(server())
    }

    func testManagementInitialAccountBoundaryUsesWireOrder() async throws {
        for validating in [true, false] {
            let transport = CodexTransport(executable: URL(fileURLWithPath: "/usr/bin/python3"),
                arguments: ["-I", "-u", "-c", Self.script, "account-events"],
                validatingInitialAccount: validating)
            try await transport.start()
            var phases: [String] = []
            var events = transport.events.makeAsyncIterator()
            for _ in 0..<2 {
                _ = try await transport.call("account/read", params: ["refreshToken": false])
                while let event = await events.next() {
                    guard case .notification(let method, let params) = event else { continue }
                    if method == "barrier" { break }
                    if let phase = params["phase"].string { phases.append(phase) }
                }
            }
            await transport.stop()
            XCTAssertEqual(phases, validating ? ["later", "initial", "later"] :
                            ["initial", "later", "initial", "later"])
        }
    }

    private static let script = #"""
    import json, os, signal, subprocess, sys, time
    def send(value):
        print(json.dumps(value, ensure_ascii=False), flush=True)
    def respond(request, result):
        send({"id": request["id"], "result": result})

    greeting = json.loads(sys.stdin.readline())
    assert greeting["method"] == "initialize"
    assert greeting["params"]["clientInfo"]["name"] == "conductor"
    flags = greeting["params"]["capabilities"]
    assert flags["experimentalApi"] and flags["requiredHumanApproval"]
    assert flags["mcpServerOpenaiFormElicitation"] and not flags["requestAttestation"]
    if sys.argv[1] == "bad-init":
        respond(greeting, None)
        sys.exit()
    if sys.argv[1] == "delayed-init":
        send({"method": "booting"})
        sys.stdin.read()
        sys.exit()
    respond(greeting, {"userAgent": "test/1.0"})
    assert json.loads(sys.stdin.readline()) == {"method": "initialized"}
    held, replies = [], []
    for line in sys.stdin:
        req = json.loads(line)
        method = req.get("method")
        params = req.get("params")
        if method == "echo":
            respond(req, params)
        elif method == "account/read":
            assert params == {"refreshToken": False}
            if sys.argv[1] == "account-events":
                send({"method":"account/updated","params":{"phase":"initial"}})
            respond(req, {"account": {"type": "chatgpt"}, "userId": "user"})
            if sys.argv[1] == "account-events":
                send({"method":"account/updated","params":{"phase":"later"}})
                send({"method":"barrier"})
        elif method == "config/read":
            assert params == {"cwd": "/tmp"}
            respond(req, {"config": {"personality": "pragmatic", "instructions": None}})
        elif method == "thread/start":
            assert params["baseInstructions"] == "Role fixture"
            assert params["developerInstructions"] == "Policy\n\nSaved"
            assert params["config"]["agents"]["enabled"] is False
            assert params["config"]["features"]["multi_agent_v2"] is False
            respond(req, {"thread": {"id": "thread", "ephemeral": True}, "modelProvider": "openai", "cwd": "/tmp"})
        elif method == "account/rateLimits/read":
            assert params == {"excludeResetCreditDetails": True}
            respond(req, {"accountId": "account", "rateLimits": {"primary": {"usedPercent": 7}}})
        elif method == "account/usage/read":
            assert params == {}
            respond(req, {"dailyUsageBuckets": [{"startDate": "2026-12-20", "tokens": 1000000}]})
        elif method == "pid":
            respond(req, os.getpid())
        elif method == "reverse":
            held.append(req)
            if len(held) == params["count"]:
                for item in reversed(held):
                    respond(item, item["params"]["value"])
                held.clear()
        elif method == "events":
            sys.stderr.write("x" * 1024 * 1024)
            prefix = b'\r\n{"method":"delta","params":{"text":"'
            glyph = "🎛".encode("utf-8")
            sys.stdout.buffer.write(prefix + glyph[:2])
            time.sleep(0.02)
            sys.stdout.buffer.write(glyph[2:] + b'"}}\r\n')
            send({"id": req["id"], "method": "approval", "params": {"action": "test"}})
            send({"id": "r-2", "method": "unavailable", "params": {}})
            waiting = req
        elif method is None:
            replies.append(req)
            if len(replies) == 2:
                respond(waiting, replies)
        elif method == "fail":
            send({"id": req["id"], "error": {"code": -32001, "message": "failed", "data": {"a": 3}}})
        elif method == "wait":
            held.append(req)
            send({"method": "waiting"})
        elif method == "flush":
            for item in held:
                respond(item, "stale")
            held.clear()
            respond(req, "new")
        elif method == "invalid":
            print(params.replace("$id", str(req["id"])), flush=True)
        elif method == "broken":
            os.close(0)
            respond(req, True)
            time.sleep(10)
        elif method == "stall":
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
            respond(req, os.getpid())
            time.sleep(10)
        elif method == "exit":
            send({"method": "first"})
            sys.stdout.write('{"method":"last"}')
            sys.stdout.flush()
            sys.exit()
        elif method == "descendant":
            child = subprocess.Popen(["/bin/sleep", "8"])
            respond(req, child.pid)
            sys.exit()
    """#

    func testEnvironmentUsesManagedLoginAndAbsoluteSearchPaths() {
        let removed = ["OPENAI_API_KEY", "CODEX_API_KEY", "AZURE_OPENAI_API_KEY", "OPENAI_BASE_URL",
                       "CODEX_ACCESS_TOKEN", "OPENAI_FEDERATION_RULE_ID", "OPENAI_IDENTITY_TOKEN_FILE",
                       "OPENAI_WORKLOAD_IDENTITY_CONTEXT"]
        var supplied = Dictionary(uniqueKeysWithValues: removed.map { ($0, "dummy") })
        supplied["CODEX_HOME"] = "/testing/home"
        supplied["PATH"] = "bin:.:/example/bin::/usr/bin"
        let environment = CodexTransport.launchEnvironment(supplied)
        for name in removed { XCTAssertNil(environment[name]) }
        XCTAssertEqual(environment["CODEX_HOME"], "/testing/home")
        let path = environment["PATH"]?.components(separatedBy: ":") ?? []
        XCTAssertTrue(path.allSatisfy { $0.hasPrefix("/") })
        XCTAssertTrue(path.contains("/example/bin"))
        XCTAssertEqual(path.filter { $0 == "/usr/bin" }.count, 1)
    }

    func testUsageProtocolOverSyntheticStdio() async throws {
        let client = CodexProvider(transport: server())
        addTeardownBlock { await client.stop() }
        try await client.connect()
        let account = try await client.account()
        let report = try await client.limits()
        let days = try await client.dailyUsage()
        XCTAssertEqual(account?.userID, "user")
        XCTAssertEqual(report.accountID, "account")
        XCTAssertEqual(report.windows.first?.remaining, 93)
        XCTAssertEqual(days?.first?.count, 1_000_000)
    }

    func testHandshakeLargeUnicodeAndNull() async throws {
        let transport = server()
        try await transport.start()
        let payload: JSONValue = ["long": .string(String(repeating: "A🚂\nλ", count: 128_000)), "state": [nil, 42, true]]
        let result = try await transport.call("echo", params: payload, timeout: 5)
        XCTAssertTrue(result == payload)
        let nothing = try await transport.call("echo", params: .null)
        XCTAssertEqual(nothing, .null)
        await transport.stop()
    }

    func testConcurrentRequestsAreCorrelatedByID() async throws {
        let transport = server()
        try await transport.start()
        let count = 100
        try await withThrowingTaskGroup(of: (Int, JSONValue).self) { group in
            for value in 0..<count {
                group.addTask {
                    let params: JSONValue = ["value": .int(value), "count": .int(count)]
                    return (value, try await transport.call("reverse", params: params, timeout: 5))
                }
            }
            for try await (value, response) in group { XCTAssertEqual(response, .int(value)) }
        }
        await transport.stop()
    }

    func testNotificationsAndBidirectionalRequestsInWireOrder() async throws {
        let transport = server()
        let listener = Task { () throws -> [String] in
            var seen = [String]()
            for await event in transport.events {
                switch event {
                case let .notification(method, params):
                    XCTAssertEqual(params["text"], "🎛")
                    seen.append(method)
                case let .request(id, method, params):
                    seen.append(method)
                    if method == "approval" {
                        XCTAssertEqual(params["action"], "test")
                        XCTAssertNotNil(id.int)
                        try await transport.reply(id: id, result: ["decision": "decline"])
                    } else {
                        try await transport.reject(id: id, message: "Unsupported")
                    }
                case .disconnected: XCTFail("Unexpected disconnect")
                }
            }
            return seen
        }
        try await transport.start()
        let replies = try await transport.call("events", params: [:], timeout: 5)
        await transport.stop()
        let seen = try await listener.value
        XCTAssertEqual(seen, ["delta", "approval", "unavailable"])
        XCTAssertEqual(replies.array?.first?["result"]["decision"], "decline")
        XCTAssertEqual(replies.array?.last, ["id": "r-2", "error": ["code": -32601, "message": "Unsupported"]])
    }

    func testServerErrorDoesNotCloseConnection() async throws {
        let transport = server()
        try await transport.start()
        do {
            _ = try await transport.call("fail", params: [:])
            XCTFail("Expected server error")
        } catch let CodexTransportError.rpc(code, message, data) {
            XCTAssertEqual(code, -32001)
            XCTAssertEqual(message, "failed")
            XCTAssertEqual(data, ["a": 3])
        }
        let result = try await transport.call("echo", params: "ok")
        XCTAssertEqual(result, "ok")
        await transport.stop()
    }

    func testTimeoutCancellationAndLateResponses() async throws {
        let transport = server()
        try await transport.start()
        let waiting = Task { try await transport.call("wait", params: [:], timeout: 5) }
        let cancel = Task {
            for await event in transport.events {
                if case .notification("waiting", _) = event {
                    waiting.cancel()
                    return
                }
            }
        }
        do {
            _ = try await waiting.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        await cancel.value
        for seconds: TimeInterval in [0.1, 0, -1, .infinity, .nan, .greatestFiniteMagnitude] {
            do {
                _ = try await transport.call("wait", params: [:], timeout: seconds)
                XCTFail("Expected timeout")
            } catch CodexTransportError.timedOut("wait") {}
        }
        let response = try await transport.call("flush", params: [:], timeout: 2)
        XCTAssertEqual(response, "new")
        await transport.stop()
    }

    func testMalformedFramesDisconnectAndFailPendingRequests() async throws {
        for frame in ["{broken", "[]", "{}", #"{"method":"x","id":{}}"#, #"{"id":$id}"#,
                      #"{"id":$id,"result":null,"error":{}}"#, #"{"id":$id,"error":5}"#] {
            let transport = server()
            try await transport.start()
            do {
                _ = try await transport.call("invalid", params: .string(frame), timeout: 2)
                XCTFail("Expected protocol error")
            } catch CodexTransportError.disconnected {}
            await transport.stop()
            var disconnects = 0
            for await event in transport.events {
                if case .disconnected = event { disconnects += 1 }
            }
            XCTAssertEqual(disconnects, 1)
        }
    }

    func testUnterminatedFinalFramePrecedesOneDisconnect() async throws {
        let transport = server()
        try await transport.start()
        do {
            _ = try await transport.call("exit", params: [:], timeout: 3)
            XCTFail("Expected EOF")
        } catch CodexTransportError.disconnected {}
        var seen = [String]()
        for await event in transport.events {
            switch event {
            case let .notification(method, _): seen.append(method)
            case .disconnected: seen.append("disconnected")
            case .request: XCTFail("Unexpected request")
            }
        }
        XCTAssertEqual(seen, ["first", "last", "disconnected"])
        await transport.stop()
    }

    func testIntentionalStopDuringPendingRequestIsSilentAndIdempotent() async throws {
        let transport = server()
        try await transport.start()
        let shutdown = Task {
            for await event in transport.events {
                if case .notification("waiting", _) = event {
                    async let first: Void = transport.stop()
                    async let second: Void = transport.stop()
                    _ = await (first, second)
                } else {
                    XCTFail("Unsolicited event on stop")
                }
            }
        }
        do {
            _ = try await transport.call("wait", params: [:], timeout: 3)
            XCTFail("Expected closure")
        } catch CodexTransportError.notRunning {}
        await shutdown.value
        do {
            try await transport.start()
            XCTFail("Each launch requires a fresh transport")
        } catch CodexTransportError.notRunning {}
    }

    func testUnavailableExecutableAndInvalidHandshakeFailClosed() async throws {
        let missing = CodexTransport(executable: URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)"))
        for transport in [missing, server("bad-init")] {
            do {
                try await transport.start()
                XCTFail("Unexpected successful start")
            } catch {}
            do {
                _ = try await transport.call("echo", params: [:])
                XCTFail("An uninitialized connection must reject calls")
            } catch CodexTransportError.notRunning {}
            await transport.stop()
        }
    }

    func testCancellationDuringStartupDoesNotLeakTheServer() async throws {
        let transport = server("delayed-init")
        let startup = Task { try await transport.start() }
        for await event in transport.events {
            if case .notification("booting", _) = event {
                startup.cancel()
            } else {
                XCTFail("Unexpected event on cancelled initialization")
            }
        }
        do {
            try await startup.value
            XCTFail("Expected startup cancellation")
        } catch is CancellationError {}
        await transport.stop()
    }

    func testDroppingConnectionWithoutStopReapsSubprocess() async throws {
        func makeServer() async throws -> pid_t {
            let transport = server()
            try await transport.start()
            let response = try await transport.call("pid", params: [:], timeout: 2)
            return pid_t(try XCTUnwrap(response.int))
        }
        let pid = try await makeServer()
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while kill(pid, 0) == 0 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(kill(pid, 0), -1, "Transport retained its idle subprocess")
    }

    func testBrokenPipeFailsWithoutSIGPIPE() async throws {
        let transport = server()
        try await transport.start()
        _ = try await transport.call("broken", params: [:], timeout: 3)
        do {
            _ = try await transport.call("echo", params: "closed", timeout: 2)
            XCTFail("Expected broken pipe")
        } catch CodexTransportError.disconnected {}
        await transport.stop()
    }

    func testStalledPipeTimeoutReapsHungProcess() async throws {
        let transport = server()
        try await transport.start()
        let response = try await transport.call("stall", params: [:], timeout: 3)
        let pid = try XCTUnwrap(response.int)
        do {
            _ = try await transport.call("echo", params: .string(String(repeating: "x", count: 2_000_000)), timeout: 0.1)
            XCTFail("Expected timeout")
        } catch CodexTransportError.timedOut("echo") {}
        await transport.stop()
        XCTAssertEqual(kill(pid_t(pid), 0), -1, "Stalled subprocess still exists")
    }

    func testInheritedStdoutDoesNotKeepConnectionOrChildAlive() async throws {
        let transport = server()
        try await transport.start()
        let response = try await transport.call("descendant", params: [:], timeout: 3)
        let pid = try XCTUnwrap(response.int)
        let start = ContinuousClock.now
        for await event in transport.events {
            guard case .disconnected = event else { continue }
            break
        }
        await transport.stop()
        XCTAssertLessThan(start.duration(to: .now), .seconds(5))
        XCTAssertEqual(kill(pid_t(pid), 0), -1, "Orphaned group child still exists")
    }

    func testBundledCodexAccountReadOnly() async throws {
        guard ProcessInfo.processInfo.environment["CONDUCTOR_LIVE_CODEX"] == "1" else {
            throw XCTSkip("Set CONDUCTOR_LIVE_CODEX=1 to verify a local ChatGPT login.")
        }
        let transport = liveCodexTransport()
        try await transport.start()
        let response = try await transport.call("account/read", params: ["refreshToken": false])
        await transport.stop()
        XCTAssertEqual(response["account"]["type"].string, "chatgpt")
    }
}

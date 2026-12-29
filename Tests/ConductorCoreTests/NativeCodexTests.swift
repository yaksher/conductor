import Foundation
import XCTest
@testable import ConductorCore

final class NativeCodexTests: XCTestCase {
    func fixture(version: Int = 1) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let contents = root.appendingPathComponent("Test.app/Contents")
        let executable = contents.appendingPathComponent("MacOS/Test")
        let library = contents.appendingPathComponent("Frameworks/libconductor_codex.dylib")
        for url in [executable, library] {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        try Data().write(to: executable)
        let source = root.appendingPathComponent("stub.m")
        try Self.stub.write(to: source, atomically: true, encoding: .utf8)
        let compiler = Process()
        compiler.executableURL = URL(fileURLWithPath: "/usr/bin/clang")
        compiler.arguments = ["-dynamiclib", "-fobjc-arc", "-framework", "Foundation", "-DVERSION=\(version)",
                              source.path, "-o", library.path]
        try compiler.run()
        compiler.waitUntilExit()
        XCTAssertEqual(compiler.terminationStatus, 0)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"),
            to: library.deletingLastPathComponent().appendingPathComponent("conductor-codex-helper"))
        return executable
    }

    func testBothTransportsDisableNativeDelegationAndRespectInstructionOverrides() {
        let config = ThreadConfiguration(agent: .main, directory: URL(fileURLWithPath: "/tmp"), instructions: "Test",
                                         permissions: .init(), tools: ProjectTools.definitions(.conductor), environment: [:])
        for embedded in [false, true] {
            func params(_ effective: JSONValue) -> JSONValue {
                CodexProvider.openParams(config, embedded: embedded, base: "Role template", effectiveConfig: effective)
            }
            let wire = params([:])
            XCTAssertEqual(wire["config"]["agents"], ["enabled": false])
            XCTAssertEqual(wire["config"]["features"], ["multi_agent_v2": false])
            XCTAssertEqual(wire["baseInstructions"], "Role template")
            XCTAssertEqual(wire["developerInstructions"], "Test")
            for name in ["project_dispatch", "project_frontend_design"] {
                XCTAssertTrue(wire["dynamicTools"].array?.contains { $0["name"].string == name } == true)
            }
            XCTAssertNil(params(.null).object?["baseInstructions"])
            XCTAssertNil(CodexProvider.openParams(config, embedded: embedded).object?["baseInstructions"])
            XCTAssertEqual(params(["personality": "none"])["baseInstructions"], "Role template")
            XCTAssertEqual(params(["profile": "work", "profiles": ["work": ["model": "test"]]])["baseInstructions"], "Role template")
            XCTAssertNil(params(["profile": "work", "profiles": ["work": ["model_instructions_file": "user.md"]]])
                .object?["baseInstructions"])
            for key in ["instructions", "model_instructions_file", "base_instructions", "profile"] {
                XCTAssertNil(params(.object([key: "User"])).object?["baseInstructions"])
            }
        }
    }

    func testNativeRoleBaseOnWire() async throws {
        let library = try NativeCodexLibrary(executable: fixture(), environment: [:])
        try await verifyRoleBaseOnWire(CodexTransport(nativeLibrary: { library }))
    }

    func testSelectionAndLoader() throws {
        let env = ["CONDUCTOR_CODEX_BACKEND": "embedded"]
        let path = try fixture(version: 2)
        let args = ["app-server", "--stdio"]
        XCTAssertTrue(CodexTransport.usesEmbedded(executable: nil, arguments: args, environment: env))
        XCTAssertFalse(CodexTransport.usesEmbedded(executable: nil, arguments: args, environment: [:]))
        XCTAssertFalse(CodexTransport.usesEmbedded(executable: path, arguments: args, environment: env))
        XCTAssertFalse(CodexTransport.usesEmbedded(executable: nil, arguments: args + ["-c", "x"], environment: env))
        XCTAssertThrowsError(try NativeCodexLibrary(executable: path, environment: [:]))
        let valid = try fixture()
        for key in ["OPENAI_API_KEY", "DYLD_LIBRARY_PATH"] {
            XCTAssertThrowsError(try NativeCodexLibrary(executable: valid, environment: [key: "test"]))
        }
        let file = valid.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Frameworks/libconductor_codex.dylib")
        let outside = valid.deletingLastPathComponent().appendingPathComponent("external")
        let helper = file.deletingLastPathComponent().appendingPathComponent("conductor-codex-helper")
        try FileManager.default.removeItem(at: helper)
        XCTAssertThrowsError(try NativeCodexLibrary(executable: valid, environment: [:]))
        let signed = URL(fileURLWithPath: "/usr/bin/true")
        try FileManager.default.createSymbolicLink(at: helper, withDestinationURL: signed)
        XCTAssertThrowsError(try NativeCodexLibrary(executable: valid, environment: [:]))
        try FileManager.default.removeItem(at: helper)
        try FileManager.default.copyItem(at: signed, to: helper)
        try FileManager.default.moveItem(at: file, to: outside)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: outside)
        XCTAssertThrowsError(try NativeCodexLibrary(executable: valid, environment: ["PATH": outside.path]))
    }

    func testParallelStartsSteeringAndApprovals() async throws {
        let library = try NativeCodexLibrary(executable: fixture(), environment: [:])
        let start = ContinuousClock.now
        try await withThrowingTaskGroup(of: Void.self) { group in
            for n in 0..<12 {
                group.addTask {
                    let transport = CodexTransport(nativeLibrary: { library })
                    try await transport.start()
                    let turn = JSONValue.string("turn-\(n)")
                    let result = try await transport.call("turn/start", params: ["id": turn], timeout: 3)
                    XCTAssertEqual(result["turn"]["id"], turn)
                    var events = transport.events.makeAsyncIterator()
                    guard case .request(let id, "approval", let params) = await events.next() else {
                        return XCTFail("Missing approval")
                    }
                    XCTAssertEqual(params["id"], turn)
                    try await transport.reply(id: id, result: ["decision": "accept"])
                    for _ in 0..<50 {
                        let reply = try await transport.call("turn/steer", params: ["expectedTurnId": turn], timeout: 3)
                        XCTAssertEqual(reply["turnId"], turn)
                    }
                    await transport.stop()
                    if await events.next() != nil { XCTFail("Intentional stop emitted an event") }
                }
            }
            try await group.waitForAll()
        }
        print("Fake native bridge, 12 parallel connections + 600 steer round trips: \(start.duration(to: .now))")
    }

    func testNativeDisconnectDoesNotReplayPendingInput() async throws {
        let library = try NativeCodexLibrary(executable: fixture(), environment: [:])
        for mode in ["start", "steer", "completeBeforeDisconnect", "malformedBeforeDisconnect"] {
            let project = try ProjectFixture()
            let transport = CodexTransport(nativeLibrary: { library })
            let router = HostProviderRouter(local: CodexProvider(transport: transport)) { _ in
                throw ConductorError("Unexpected management call")
            }
            let engine = try ProjectEngine(location: project.location, provider: { router })
            addTeardownBlock {
                await engine.shutdown()
                withExtendedLifetime(project) {}
            }
            await engine.connect()
            _ = try await transport.call("mode", params: .string(mode))
            try await engine.submit("First")
            if mode != "start" {
                try await eventually { await engine.snapshot().state.conductor.run?.turnID == "active" }
                try await engine.submit("Steer")
            }
            try await eventually {
                if case .failed = await engine.snapshot().connection { return true }
                return false
            }
            let agent = await engine.snapshot().state.conductor
            XCTAssertTrue(agent.failure?.contains("delivery could be confirmed") == true, "\(String(describing: agent.failure))")
            XCTAssertTrue(agent.queue.isEmpty)
            XCTAssertNil(agent.run)
        }
    }

    func testLiveDeliveryQuarantine() async throws {
        let library = try NativeCodexLibrary(executable: fixture(), environment: [:])
        for mode in ["liveMalformed", "liveTimeout", "liveEarlyEnd", "liveSteer", "liveFailedInterrupt", "liveFailedRelease"] {
            let project = try ProjectFixture()
            let transport = CodexTransport(nativeLibrary: { library })
            let provider = CodexProvider(transport: transport, deliveryTimeout: 0.25)
            let engine = try ProjectEngine(location: project.location, provider: { provider })
            addTeardownBlock {
                await engine.shutdown()
                withExtendedLifetime(project) {}
            }
            await engine.connect()
            _ = try await transport.call("mode", params: .string(mode))
            var other = ThreadConfiguration(agent: .main, directory: URL(fileURLWithPath: "/tmp"),
                                            instructions: "", permissions: .init(), tools: [], environment: [:])
            other.agent.id = "other"
            other.agent.threadID = try await provider.open(other).id
            try await engine.submit("Original input")
            if mode == "liveSteer" {
                try await eventually { await engine.snapshot().state.conductor.run?.turnID == "active" }
                try await engine.submit("Ambiguous steer")
            }
            try await eventually { await engine.snapshot().state.conductor.failure != nil }
            let paused = await engine.snapshot().state.conductor
            XCTAssertTrue(paused.failure?.contains("delivery could be confirmed") == true)
            XCTAssertNil(paused.threadID)
            XCTAssertNil(paused.run)
            XCTAssertTrue(paused.queue.isEmpty)
            try await engine.control(Agent.mainID, .resume)
            try await engine.submit("Fresh request")
            if mode.hasPrefix("liveFailed") {
                try await eventually { await engine.snapshot().state.conductor.failure?.contains("Reconnect") == true }
            } else {
                try await eventually { await engine.snapshot().state.conductor.run?.turnID == "fresh" }
                _ = try await transport.call("late", params: [:])
                try await eventually { try await transport.call("audit", params: [:])["rejected"] == true }
                let resumed = await engine.snapshot().state.conductor
                XCTAssertEqual(resumed.threadID, "thread-3")
                XCTAssertEqual(resumed.run?.turnID, "fresh")
            }
            let session = try await provider.open(other)
            XCTAssertEqual(session.id, "thread-1")
            let audit = try await transport.call("audit", params: [:])
            XCTAssertEqual(audit["target"].string, mode == "liveSteer" || mode == "liveTimeout" ? "active" : "")
            XCTAssertEqual(audit["released"], "thread-2")
            XCTAssertEqual(audit["starts"].int, mode.hasPrefix("liveFailed") ? 1 : 2)
            XCTAssertEqual(audit["replayed"], false)
        }
    }

    func testCancelledNativeStartStillRetiresThread() async throws {
        let library = try NativeCodexLibrary(executable: fixture(), environment: [:])
        let transport = CodexTransport(nativeLibrary: { library })
        let provider = CodexProvider(transport: transport)
        addTeardownBlock { await provider.stop() }
        try await provider.connect()
        _ = try await transport.call("mode", params: "liveTimeout")
        var config = ThreadConfiguration(agent: .main, directory: URL(fileURLWithPath: "/tmp"),
                                         instructions: "", permissions: .init(), tools: [], environment: [:])
        let thread = try await provider.open(config).id
        config.agent.threadID = thread
        let pending = Task { [config] in
            try await provider.start(thread: thread, message: DispatchMessage("First", origin: .user),
                                     prompt: "First", config: config)
        }
        try await eventually { try await transport.call("audit", params: [:])["starts"] == 1 }
        pending.cancel()
        do { _ = try await pending.value; XCTFail() } catch is UnconfirmedDelivery {}
        let fresh = try await provider.open(config)
        XCTAssertNotEqual(fresh.id, thread)
        let audit = try await transport.call("audit", params: [:])
        XCTAssertEqual(audit["released"].string, thread)
        XCTAssertNotEqual(audit["target"], "missing")
    }

    func testDeliveryFailuresAndCancellation() async throws {
        let library = try NativeCodexLibrary(executable: fixture(), environment: [:])
        let transport = CodexTransport(nativeLibrary: { library })
        try await transport.start()
        var events = transport.events.makeAsyncIterator()
        let task = Task { try await transport.call("wait", params: [:]) }
        guard case .notification("waiting", _) = await events.next() else { return XCTFail() }
        task.cancel()
        do { _ = try await task.value; XCTFail() } catch is CancellationError {}
        let blocked = Task { try await transport.call("blocked", params: [:], timeout: 3) }
        guard case .notification("full", _) = await events.next() else { return XCTFail() }
        blocked.cancel()
        do { _ = try await blocked.value; XCTFail() } catch is CancellationError {}
        let large = JSONValue.string(String(repeating: "🐝", count: 30_000))
        let echo = try await transport.call("echo", params: large, timeout: 3)
        XCTAssertEqual(echo, large)
        for method in ["turn/start", "turn/steer"] {
            do {
                _ = try await transport.call(method, params: ["mode": "reject"], timeout: 3)
                XCTFail()
            } catch CodexTransportError.rpc(-32000, "rejected", _) {}
            for mode in ["malformed", "timeout"] {
                do {
                    _ = try await transport.call(method, params: ["mode": .string(mode)], timeout: 0.1)
                    XCTFail()
                } catch is UnconfirmedDelivery {}
            }
        }
        do {
            _ = try await transport.call("turn/steer", params: ["mode": "disconnect"], timeout: 3)
            XCTFail()
        } catch is UnconfirmedDelivery {}
        guard case .disconnected = await events.next() else { return XCTFail() }
        if await events.next() != nil { XCTFail("Duplicate disconnect") }
        await transport.stop()
    }

    // Each loaded image retains a small, fixed set of test sessions. The
    // reader blocks until a frame arrives or the matching handle is closed.
    private static let stub = #"""
    #import <Foundation/Foundation.h>
    #include <stdatomic.h>
    static atomic_uint next;
    static NSCondition *locks[32];
    static NSMutableArray *queues[32];
    static BOOL full[32], closed[32], initialized[32], approved[32];
    static NSString *turn[32], *mode[32], *target[32], *released[32];
    static int threads[32], starts[32];
    static BOOL rejected[32], replayed[32];
    uint32_t conductor_codex_abi_version(void) { return VERSION; }
    uint64_t conductor_codex_open(void) {
        unsigned i = atomic_fetch_add(&next, 1) + 1;
        if (i >= 32) return 0;
        locks[i] = [NSCondition new];
        queues[i] = [NSMutableArray new];
        return i;
    }
    static atomic_uint waits[32];
    static atomic_bool retired[32];
    int32_t conductor_codex_wait_for_exit(uint64_t i, uint32_t timeout) {
        if (!timeout) return atomic_load(&retired[i]) ? 0 : 1;
        if (!atomic_fetch_add(&waits[i], 1)) return 1;
        [NSThread sleepForTimeInterval:0.1];
        atomic_store(&retired[i], YES);
        return 0;
    }
    int32_t conductor_codex_close(uint64_t i) {
        [locks[i] lock]; closed[i] = YES; [locks[i] broadcast]; [locks[i] unlock];
        return 0;
    }
    static void emit(uint64_t i, NSDictionary *frame) {
        [locks[i] lock];
        [queues[i] addObject:[NSJSONSerialization dataWithJSONObject:frame options:0 error:nil]];
        [locks[i] signal]; [locks[i] unlock];
    }
    int32_t conductor_codex_send(uint64_t i, const uint8_t *bytes, size_t n) {
      @autoreleasepool {
        if (!n || bytes[n-1] == '\n') return -2;
        NSDictionary *r = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:bytes length:n] options:0 error:nil];
        NSString *m = r[@"method"];
        id p = r[@"params"];
        id result = @{};
        if ([m isEqual:@"initialize"]) {
            if (![p[@"capabilities"][@"requiredHumanApproval"] boolValue]) return -2;
        } else if ([m isEqual:@"initialized"]) { initialized[i] = YES; return 0; }
        else if (!initialized[i]) return -2;
        else if (!m) {
            if ([r[@"id"] isEqual:@"late"]) rejected[i] = r[@"error"] != nil;
            approved[i] = [r[@"id"] isEqual:@"check"] && [r[@"result"][@"decision"] isEqual:@"accept"];
            return 0;
        } else if ([m isEqual:@"echo"]) result = p;
        else if ([m isEqual:@"account/read"]) result = @{@"account":@{@"type":@"chatgpt"}};
        else if ([m isEqual:@"model/list"]) result = @{@"data":@[@{@"model":@"test", @"isDefault":@YES}]};
        else if ([m hasPrefix:@"account/"]) result = @{};
        else if ([m isEqual:@"mode"]) mode[i] = p;
        else if ([m isEqual:@"project/list"]) result = @{@"data":@[]};
        else if ([m isEqual:@"project/create"]) result = @{@"project":@{@"id":@"project", @"roots":p[@"roots"]}};
        else if ([m isEqual:@"lastMode"]) result = mode[i];
        else if ([m isEqual:@"audit"]) {
            result = @{@"target":target[i] ?: @"missing", @"released":released[i] ?: @"missing",
                       @"starts":@(starts[i]), @"rejected":@(rejected[i]), @"replayed":@(replayed[i])};
        } else if ([m isEqual:@"late"]) {
            NSDictionary *old = @{@"threadId":@"thread-2", @"turnId":@"active", @"tool":@"project_agents"};
            emit(i, @{@"method":@"turn/started", @"params":old});
            emit(i, @{@"method":@"turn/completed", @"params":old});
            emit(i, @{@"method":@"item/tool/call", @"params":old, @"id":@"late"});
        } else if ([m isEqual:@"turn/interrupt"]) {
            target[i] = p[@"turnId"];
            if ([mode[i] isEqual:@"liveFailedInterrupt"]) {
                emit(i, @{@"id":r[@"id"], @"error":@{@"code":@(-32000), @"message":@"failed"}}); return 0;
            }
        } else if ([m isEqual:@"thread/unsubscribe"]) {
            released[i] = p[@"threadId"];
            if ([mode[i] isEqual:@"extraRoot"]) mode[i] = @"unsubscribed";
            if (![mode[i] isEqual:@"liveFailedRelease"]) result = @{@"status":@"unsubscribed"};
        } else if ([m isEqual:@"config/read"]) {
            result = @{@"config":@{@"personality":@"pragmatic", @"instructions":[NSNull null]}};
        } else if ([m isEqual:@"thread/start"]) {
            if ([p[@"model"] isEqual:@"fixture"] &&
                (![p[@"baseInstructions"] isEqual:@"Role fixture"] ||
                 ![p[@"developerInstructions"] isEqual:@"Policy\n\nSaved"] ||
                 ![p[@"config"][@"agents"][@"enabled"] isEqual:@NO] ||
                 ![p[@"config"][@"features"][@"multi_agent_v2"] isEqual:@NO])) return -2;
            NSString *thread = [mode[i] hasPrefix:@"live"] ? [NSString stringWithFormat:@"thread-%d", ++threads[i]] : @"thread";
            NSArray *roots = [mode[i] isEqual:@"extraRoot"] ? @[p[@"cwd"], @"/"] : p[@"runtimeWorkspaceRoots"];
            result = @{@"modelProvider":@"openai", @"cwd":p[@"cwd"], @"runtimeWorkspaceRoots":roots ?: @[],
                       @"sandbox":@{@"type":@"workspaceWrite", @"writableRoots":@[]},
                       @"thread":@{@"id":thread, @"ephemeral":@YES, @"projectId":@"project"}};
        } else if ([mode[i] hasPrefix:@"live"] && [m isEqual:@"turn/start"]) {
            if (++starts[i] > 1) {
                NSString *text = p[@"input"][0][@"text"];
                replayed[i] = [text containsString:@"Original input"] || [text containsString:@"Ambiguous steer"]
                    || ![text containsString:@"Fresh request"] || ![released[i] isEqual:@"thread-2"];
                result = @{@"turn":@{@"id":@"fresh"}};
            } else if ([mode[i] isEqual:@"liveEarlyEnd"]) {
                emit(i, @{@"method":@"turn/completed", @"params":@{@"threadId":p[@"threadId"],
                          @"turn":@{@"id":@"active", @"status":@"completed"}}});
                return 0;
            } else if ([mode[i] isEqual:@"liveTimeout"]) {
                emit(i, @{@"method":@"turn/started", @"params":@{@"threadId":p[@"threadId"], @"turnId":@"active"}});
                return 0;
            } else if ([mode[i] isEqual:@"liveSteer"]) result = @{@"turn":@{@"id":@"active"}};
        } else if ([mode[i] isEqual:@"liveSteer"] && [m isEqual:@"turn/steer"]) {
            result = @{@"turnId":@"wrong"};
        } else if (mode[i] && [m isEqual:@"turn/start"]) {
            if ([mode[i] isEqual:@"start"]) return conductor_codex_close(i);
            result = @{@"turn":@{@"id":@"active"}};
        } else if (mode[i] && [m isEqual:@"turn/steer"]) {
            if ([mode[i] isEqual:@"malformedBeforeDisconnect"]) {
                emit(i, @{@"id":r[@"id"], @"result":@{@"turnId":@"wrong"}});
            }
            if ([mode[i] isEqual:@"completeBeforeDisconnect"]) {
                emit(i, @{@"method":@"turn/completed", @"params":@{@"threadId":@"thread",
                      @"turn":@{@"id":@"active", @"status":@"completed"}}});
            }
            return conductor_codex_close(i);
        } else if ([m isEqual:@"blocked"]) {
            if (!full[i]) emit(i, @{@"method":@"full"});
            full[i] = YES;
            return 1;
        }
        else if ([m isEqual:@"wait"]) { emit(i, @{@"method":@"waiting"}); return 0; }
        else if ([p[@"mode"] isEqual:@"reject"]) {
            emit(i, @{@"id":r[@"id"], @"error":@{@"code":@(-32000), @"message":@"rejected"}}); return 0;
        } else if ([p[@"mode"] isEqual:@"timeout"]) return 0;
        else if ([p[@"mode"] isEqual:@"disconnect"]) return conductor_codex_close(i);
        else if ([p[@"mode"] isEqual:@"malformed"]) result = @{};
        else if ([m isEqual:@"turn/start"]) {
            turn[i] = p[@"id"];
            emit(i, @{@"id":@"check", @"method":@"approval", @"params":p});
            result = @{@"turn":p};
        } else if (approved[i] && [p[@"expectedTurnId"] isEqual:turn[i]]) result = @{@"turnId":turn[i]};
        else return -2;
        emit(i, @{@"id":r[@"id"], @"result":result});
        return 0;
      }
    }
    int32_t conductor_codex_recv(uint64_t i, uint8_t *buf, size_t cap, size_t *len, uint32_t timeout) {
      @autoreleasepool {
        [locks[i] lock];
        while (!closed[i] && !queues[i].count) [locks[i] wait];
        if (!queues[i].count) { [locks[i] unlock]; return -1; }
        NSData *data = queues[i].firstObject;
        *len = data.length;
        if (*len > cap) { [locks[i] unlock]; return 2; }
        memcpy(buf, data.bytes, *len);
        [queues[i] removeObjectAtIndex:0];
        [locks[i] unlock]; return 0;
      }
    }
    """#
}

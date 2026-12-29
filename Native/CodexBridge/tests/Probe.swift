// Run only via model.py inside its disposable app and home.
@testable import ConductorCore
import Foundation
import Darwin

private extension ProjectEngine {
    func workerConfig(_ cwd: URL) throws -> ThreadConfiguration {
        let git = GitWorkspace(path: cwd, branch: "main", base: "HEAD", clonedFiles: 0)
        state.workspaces.append(Workspace(id: "fixture", name: "fixture", git: git))
        let worker = Agent(id: "worker", name: "Worker", path: "/main/fixture/worker", role: .worker,
                           workspaceID: "fixture", model: .init(model: "gpt-6.3-astra"))
        return try configuration(for: worker)
    }
}

@main struct Probe {
    static func main() async throws {
        setbuf(stdout, nil)
        let cwd = URL(filePath: FileManager.default.currentDirectoryPath)
        let home = cwd.deletingLastPathComponent()
        precondition(home.lastPathComponent.hasPrefix("codex-probe-") &&
                     ProcessInfo.processInfo.environment["CODEX_HOME"] == home.path)
        let rpc = CodexTransport(validatingInitialAccount: true)
        precondition(rpc.isEmbedded)
        let start = ContinuousClock.now
        try await rpc.start()
        print("initialize", start.duration(to: .now))
        let account = try await rpc.call("account/read", params: ["refreshToken": false])
        precondition(account["account"] == .null)
        // Exercise the exact production side-chat envelope on a second handle.
        let side = CodexTransport(overrides: SideChatRPC.overrides)
        try await side.start()
        let scoped = try await side.call("config/read", params: ["cwd": .string(cwd.path)])["config"]
        precondition(scoped["history"]["persistence"] == "none" && scoped["web_search"] == "disabled")
        precondition(scoped["features"]["code_mode"]["direct_only_tool_namespaces"] == ["conductor_side"])
        precondition(scoped["features"]["shell_tool"] == false && scoped["agents"]["enabled"] == false)
        await side.stop()
        let regular = try await rpc.call("config/read", params: ["cwd": .string(cwd.path)])["config"]
        precondition(regular["features"]["code_mode"]["direct_only_tool_namespaces"] != ["conductor_side"])
        print("isolated side-chat configuration verified")
        let engine = try ProjectEngine(location: ProjectLocation(root: cwd, storage: home.appending(path: "state"))) {
            fatalError("no authenticated provider")
        }
        var config = try await engine.workerConfig(cwd)
        config.environment = [:] // Never expose mailbox credentials to synthetic tools.
        var params = CodexProvider.openParams(config, embedded: true)
        params["modelProvider"] = "offline"
        let opened = try await rpc.call("thread/start", params: params)
        print("sandbox", opened["sandbox"].compact)
        precondition(CodexProvider.confirmsWorkspace(opened, expected: cwd.path))
        let thread = opened["thread"]["id"].string!
        let prompt = "offline verification"
        let turn = try await rpc.call("turn/start", params: CodexProvider.turnParams(
            thread: thread, message: DispatchMessage(prompt, origin: .user), prompt: prompt,
            config: config, embedded: true))["turn"]["id"]
        var tools = 0
        var approved = false
        var steered = false
        var output = Data()
        var done = false
        var exited = false
        let count = 2048
        let record = String(repeating: "x", count: 4096)
        let script = "for i in range(\(count)):\n print('%04d'%i+'\(record)', flush=True)\n time.sleep(.0006)"
        _ = try await rpc.call("process/spawn", params: [
            "command": ["/usr/bin/python3", "-c", .string("import time\n" + script)],
            "processHandle": "load", "cwd": .string(cwd.path),
            "streamStdoutStderr": true, "outputBytesCap": .null, "timeoutMs": 30000
        ])
        for await event in rpc.events {
            switch event {
            case .request(let id, "item/tool/call", let p):
                precondition(p["tool"] == "project_tasks")
                tools += 1
                try await rpc.reply(id: id, result: [
                    "success": true, "contentItems": [["type": "inputText", "text": "fixture result"]]
                ])
            case .request(let id, let method, _):
                print("request", method, "at byte", output.count)
                precondition(method == "item/commandExecution/requestApproval")
                let t = ContinuousClock.now
                try await rpc.reply(id: id, result: ["decision": "decline"])
                print("approval write", t.duration(to: .now))
                approved = true
            case .notification(let method, let p):
                switch method {
                case "process/outputDelta":
                    output.append(Data(base64Encoded: p["deltaBase64"].string!)!)
                    try await Task.sleep(for: .milliseconds(1))
                    if !steered && output.count > 40960 {
                        let t = ContinuousClock.now
                        let ack = try await rpc.call("turn/steer", params: [
                            "threadId": .string(thread), "expectedTurnId": turn,
                            "input": [["type": "text", "text": "steered offline"]]
                        ])
                        precondition(ack["turnId"] == turn)
                        print("steer", t.duration(to: .now))
                        try Data().write(to: home.appending(path: "steered"))
                        steered = true
                    }
                case "process/exited": exited = true
                case "turn/completed":
                    print("turn", p["turn"]["status"].compact)
                    precondition(p["turn"]["status"] == "completed")
                    done = true
                case "error": print("error", p["error"]["message"].compact)
                case "account/updated": fatalError("unexpected account change")
                default: break
                }
            case .disconnected(let reason): fatalError(reason)
            }
            if done && exited { break }
        }
        var stats = rusage()
        getrusage(RUSAGE_SELF, &stats)
        print("peak RSS before checking output", stats.ru_maxrss)
        let expected = (0..<count).map { String(format: "%04d", $0) + record + "\n" }.joined()
        precondition(tools == 2 && done && exited && steered && approved && output == Data(expected.utf8))
        print("ordered bytes", output.count)
        let next = try await rpc.call("turn/start", params: CodexProvider.turnParams(
            thread: thread, message: DispatchMessage(prompt, origin: .user), prompt: prompt,
            config: config, embedded: true))["turn"]["id"]
        let deadline = ContinuousClock.now + .seconds(10)
        while !FileManager.default.fileExists(atPath: home.appending(path: "streaming").path) {
            precondition(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
        let interrupt = ContinuousClock.now
        _ = try await rpc.call("turn/interrupt", params: ["threadId": .string(thread), "turnId": next])
        var interrupted = false
        for await event in rpc.events {
            if case .notification("turn/completed", let p) = event, p["turn"]["id"] == next {
                interrupted = p["turn"]["status"] == "interrupted"
                break
            }
        }
        precondition(interrupted)
        print("interrupt through completion", interrupt.duration(to: .now))
        let stop = ContinuousClock.now
        await rpc.stop()
        print("stop", stop.duration(to: .now))
        await engine.shutdown()
    }
}

import Foundation
import XCTest
@testable import ConductorCore

// XCTest runs outside the application. Only explicitly opted-in live tests
// load the signed engine from the standard bundle built in this checkout.
func liveCodexTransport() -> CodexTransport {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    let executable = root.appending(path: "dist/Conductor.app/Contents/MacOS/Conductor")
    return CodexTransport(nativeLibrary: {
        try NativeCodexLibrary(executable: executable, environment: ProcessInfo.processInfo.environment)
    })
}

/// Explicitly opt in to this smoke test. It uses a small amount of ChatGPT
/// plan usage, a disposable Git repository and a single ephemeral thread.
final class LiveCodexTests: XCTestCase {
    func testLiveDynamicToolAndShell() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["CONDUCTOR_LIVE_TURN"] == "1" else { throw XCTSkip("Set CONDUCTOR_LIVE_TURN=1 to run a live ChatGPT turn.") }
        let fixture = try ProjectFixture()
        let location = fixture.location
        let mailbox = try ShellMailbox()
        let journal = try ProjectJournal(storage: location.storage)
        try journal.save(ProjectState())
        _ = try journal.post(BoardPost(sender: "/user", tags: ["smoke"], text: "CLI_OK_109"))
        let client = CodexProvider(transport: liveCodexTransport())
        try await client.connect()
        do {
            let profile = try await client.account()
            XCTAssertNotNil(profile)
            let models = try await client.models()
            let model = env["CONDUCTOR_TEST_MODEL"] ?? models.first(where: { $0.id.contains("luna") })?.id
            let agent = Agent(id: Agent.mainID, name: "Temporary check", path: "/main", role: .subagent,
                              model: .init(model: model, effort: "low"))
            var permissions = PermissionSettings()
            permissions.mode = .never
            var shell = mailbox.environment(location: location, agentID: agent.id)
            if let executable = env["CONDUCTOR_TEST_CLI"] { shell["CONDUCTOR_CTL"] = executable }
            let config = ThreadConfiguration(agent: agent, directory: location.root,
                instructions: "Run only the two requested verification operations in this disposable fixture. Do not edit any files.",
                permissions: permissions, tools: ProjectTools.definitions(.subagent), environment: shell)
            let session = try await client.open(config)
            let prompt = """
            Verify two integrations. First call the project_tasks tool with action ready. Then execute exactly \
            "$CONDUCTOR_CTL" board --limit 1 in the shell. Return just the two marker strings supplied by them, \
            or a brief error if an operation failed. Do not inspect any other files or environment variables.
            """
            let message = DispatchMessage(prompt, origin: .user)
            let turn = try await client.start(thread: session.id, message: message, prompt: prompt, config: config)
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    var called = false
                    var answer = ""
                    for await event in client.events {
                        switch event {
                        case .tool(let tool):
                            called = true
                            XCTAssertEqual(tool.name, "project_tasks")
                            XCTAssertEqual(tool.threadID, session.id)
                            XCTAssertEqual(tool.turnID, turn)
                            try await client.finish(tool, text: "DYNAMIC_OK_341", success: true)
                        case .approval(let card):
                            try await client.respond(card.id, result: card.denial)
                            XCTFail("Unexpected approval in the fixture.")
                        case .item(_, let item):
                            if item.kind == .assistant && !item.streaming { answer = item.text }
                        case .ended(_, _, let outcome):
                            XCTAssertEqual(outcome, .success)
                            XCTAssertTrue(called)
                            XCTAssertTrue(answer.contains("DYNAMIC_OK_341"), String(answer.prefix(250)))
                            XCTAssertTrue(answer.contains("CLI_OK_109"), String(answer.prefix(250)))
                            return
                        case .disconnected(let reason): throw ConductorError(reason)
                        default: break
                        }
                    }
                    if !Task.isCancelled { throw ConductorError("Disconnected before turn completion.") }
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(120))
                    throw ConductorError("Live verification exceeded two minutes.")
                }
                try await group.next()
                group.cancelAll()
            }
            await client.stop()
        } catch {
            await client.stop()
            throw error
        }
        withExtendedLifetime((mailbox, fixture, journal)) {}
    }
}

import Foundation
import XCTest
@testable import ConductorCore

final class ProjectFixture {
    let folder: URL
    let location: ProjectLocation
    init() throws {
        let tmp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        folder = tmp.appendingPathComponent("Conductor Tests " + UUID().uuidString, isDirectory: true)
        location = ProjectLocation(root: folder.appendingPathComponent("test project", isDirectory: true),
                                   storage: folder.appendingPathComponent("private local data", isDirectory: true))
        try FileManager.default.createDirectory(at: location.root, withIntermediateDirectories: true)
        try git("init", "-q", "-b", "main")
        try git("config", "user.name", "Conductor Test")
        try git("config", "user.email", "fixture@example.invalid")
        try "temporary fixture".write(to: location.root.appendingPathComponent("fixture.txt"), atomically: false, encoding: .utf8)
        try git("add", "fixture.txt")
        try git("commit", "-qm", "Test fixture")
    }

    @discardableResult func git(_ args: String...) throws -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        proc.currentDirectoryURL = location.root
        proc.environment = ["PATH": "/usr/bin:/bin", "HOME": folder.path, "GIT_CONFIG_NOSYSTEM": "1"]
        proc.arguments = args
        let output = Pipe()
        proc.standardOutput = output
        proc.standardError = output
        try proc.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { throw ConductorError(text) }
        return text
    }

    deinit { try? FileManager.default.removeItem(at: folder) }
}

final class CoreTests: XCTestCase {
    func testGlobalLimitsOnlySeedNewProjectSettings() async throws {
        let fixture = try ProjectFixture()
        do {
            let engine = try await ProjectEngine.open(fixture.location, initialMaxWorkers: 12, initialMaxCoordinators: 5, initialMaxSubagents: 6)
            var settings = await engine.snapshot().state.settings
            XCTAssertEqual(settings.maxWorkers, 12)
            XCTAssertEqual(settings.maxSubagents, 6)
            XCTAssertEqual(settings.maxCoordinators, 5)
            settings.maxCoordinators = 2
            settings.maxWorkers = 7
            settings.maxSubagents = 2
            try await engine.configure(settings)
            await engine.shutdown()
        }
        let reopened = try await ProjectEngine.open(fixture.location, initialMaxWorkers: 20, initialMaxCoordinators: 9, initialMaxSubagents: 8)
        let saved = await reopened.snapshot().state.settings
        XCTAssertEqual(saved.maxWorkers, 7)
        XCTAssertEqual(saved.maxCoordinators, 2)
        XCTAssertEqual(saved.maxSubagents, 2)
        await reopened.shutdown()
        withExtendedLifetime(fixture) {}
    }

    func testJSONRoundtripAndTypedIDs() throws {
        let value: JSONValue = ["bool": true, "num": 1, "text": "1", "object": ["turn": "春🎧"], "none": nil,
                                "list": [4.5, -1, false]]
        XCTAssertEqual(value, try JSONDecoder().decode(JSONValue.self, from: Data(value.compact.utf8)))
        XCTAssertNotEqual(value["num"], value["text"])
        XCTAssertNotEqual(value["bool"], value["num"])
        XCTAssertEqual(value["missing"]["key"], .null)
    }

    func testJournalUpsertPaginationSearchAndRollback() throws {
        let fixture = try ProjectFixture()
        let journal = try ProjectJournal(storage: fixture.location.storage)
        XCTAssertThrowsError(try ProjectJournal(storage: fixture.location.storage))
        try journal.save(ProjectState())
        var streamed = TranscriptItem(agentID: "a", kind: .assistant, text: "under", streaming: true)
        let initial = try journal.put(streamed)
        streamed.text = "understanding FTS ✅"
        streamed.streaming = false
        let final = try journal.put(streamed)
        XCTAssertEqual(initial.sequence, final.sequence)
        let count = 800
        try journal.transaction {
            for index in 0..<count {
                try journal.put(TranscriptItem(agentID: "a", kind: .user, text: "Work on issue \(index)."))
            }
        }
        let page = try journal.history("a", limit: 40)
        XCTAssertEqual(page.count, 40)
        XCTAssertEqual(page.last?.text, "Work on issue 799.")
        XCTAssertEqual(try journal.history("a", before: page[0].sequence, limit: 40).last?.text, "Work on issue 759.")
        XCTAssertEqual(try journal.search("underst FT").first, final)
        XCTAssertEqual(try journal.search("underst", agentID: "b"), [])
        let newest = try journal.search("issue", agentID: "a", limit: 5)
        XCTAssertEqual(newest.map(\.text), (795..<800).reversed().map { "Work on issue \($0)." })
        XCTAssertEqual(newest.first?.sequence, page.last?.sequence)
        XCTAssertEqual(try journal.search("'; DROP TABLE entries; --"), [])
        XCTAssertThrowsError(try journal.transaction {
            _ = try journal.post(BoardPost(sender: "/user", text: "Before error"))
            throw ConductorError("Force rollback")
        })
        XCTAssertTrue(try journal.posts().isEmpty)
        let reader = try ProjectJournal(storage: fixture.location.storage, readOnly: true)
        XCTAssertEqual(try reader.load().conductor.name, "Conductor")
        XCTAssertThrowsError(try reader.save(ProjectState()))
    }

    func testPermissionProfilesAndDynamicToolRoles() {
        var config = ThreadConfiguration(agent: .main, directory: URL(fileURLWithPath: "/tmp"), instructions: "Test",
                                         permissions: .init(), tools: ProjectTools.definitions(.conductor), environment: [:])
        config.permissions.sandbox = .full
        config.permissions.mode = .autoReview
        let start = CodexProvider.openParams(config)
        XCTAssertEqual(start["sandbox"], "read-only")
        XCTAssertEqual(start["approvalsReviewer"], "auto_review")
        XCTAssertEqual(start["approvalPolicy"], "on-request")
        XCTAssertEqual(start["modelProvider"], "openai")
        XCTAssertTrue(start["dynamicTools"].array?.contains { $0["name"] == "project_dispatch" } == true)
        config.permissions.mode = .granular
        config.permissions.skills = false
        config.agent = Agent(id: "w", name: "W", path: "/main/w", role: .worker, threadID: "existing")
        let resume = CodexProvider.openParams(config)
        XCTAssertEqual(resume["approvalPolicy"]["granular"]["skill_approval"], false)
        XCTAssertEqual(resume["sandbox"], "danger-full-access")
        XCTAssertNotNil(resume["dynamicTools"].array)
        XCTAssertEqual(resume["threadId"], .null)
        XCTAssertEqual(resume["ephemeral"], true)
        let workerTools = ProjectTools.definitions(.worker).map(\.name)
        XCTAssertFalse(workerTools.contains("project_control"))
        XCTAssertFalse(ProjectTools.definitions(.subagent).map(\.name).contains("project_dispatch"))
        config.permissions = .init()
        let turn = CodexProvider.turnParams(thread: "t", message: .init("hi", origin: .user), prompt: "hi", config: config)
        XCTAssertEqual(turn["sandboxPolicy"]["type"], "workspaceWrite")
        XCTAssertEqual(turn["sandboxPolicy"]["networkAccess"], false)
        XCTAssertEqual(turn["sandboxPolicy"]["writableRoots"], [])
    }

    func testCodexEventsPairApprovalWithExactPatch() throws {
        var decoder = CodexEventDecoder()
        let item: JSONValue = ["id": "i", "type": "fileChange", "changes": []]
        let params: JSONValue = ["threadId": "A", "turnId": "T", "itemId": "i"]
        var started = params
        started["item"] = item
        _ = decoder.notification("item/started", started)
        var patch = params
        patch["changes"] = [["path": "A.swift", "diff": "+hello"]]
        _ = decoder.notification("item/fileChange/patchUpdated", patch)
        let method = "item/fileChange/requestApproval"
        guard case .approval(let card) = decoder.request(17, method, params) else { return XCTFail() }
        XCTAssertEqual(card.item["changes"], patch["changes"])
        var other = params
        other["threadId"] = "B"
        guard case .approval(let otherCard) = decoder.request(18, method, other) else { return XCTFail() }
        XCTAssertEqual(otherCard.item, .null)
        XCTAssertNil(decoder.request(19, "unrecognized", params))
        _ = decoder.notification("turn/completed", params)
        guard case .approval(let stale) = decoder.request(20, method, params) else { return XCTFail() }
        XCTAssertEqual(stale.item, .null)
    }
}

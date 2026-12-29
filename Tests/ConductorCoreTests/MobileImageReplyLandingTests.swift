import Foundation
import XCTest
@testable import ConductorCore

final class MobileImageReplyLandingTests: XCTestCase {
    @MainActor
    func testPairedImageOnlyReplyAndRejectedSource() async throws {
        let fixture = try ProjectFixture()
        let provider = TestProvider()
        let engine = try ProjectEngine(location: fixture.location, provider: { provider })
        addTeardownBlock {
            await engine.shutdown()
            withExtendedLifetime(fixture) {}
        }
        await engine.connect()
        await engine.record(TranscriptItem(id: "original", agentID: "main", kind: .assistant, text: "Quote source"))
        var instant = ContinuousClock.now
        let sessions = MobileSessions(limiter: MobileTokenLimiter(now: { instant })) { MobileControlSession(engine: engine) }
        defer { sessions.stop() }
        var cookie: String?
        var project: UUID?
        func post(_ path: String, _ fields: [String: Any]) async throws -> MobileHTTPResponse {
            var headers = ["host": "mac.example", "origin": "https://mac.example", "x-forwarded-proto": "https",
                           "content-type": "application/json", "x-request-id": UUID().uuidString]
            headers["x-mobile-project"] = project?.uuidString
            headers["cookie"] = cookie
            headers["x-mobile-device"] = sessions.devices.first?.id.uuidString
            let body = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
            var request = MobileHTTPRequest(method: "POST", path: path, headers: headers, body: body)
            try request.validate(origin: MobileOrigin("https://mac.example"), proxy: true)
            if path == "/api/images" { request.imageAdmission = try sessions.authorizeImages(request) }
            return try await sessions.respond(request)
        }
        let pair = try await post("/pair", ["name":"Phone", "code":try sessions.issuePairing().code])
        instant += .seconds(1)
        cookie = try XCTUnwrap(pair.setCookie?.components(separatedBy: ";").first)
        project = try firstMobileProject(await post("/projects", [:]).body)
        func api(_ fields: [String: Any]) async throws -> MobileResponse {
            let response = try await post(fields["images"] == nil ? "/api" : "/api/images", fields)
            return try JSONDecoder().decode(MobileResponse.self, from: response.body)
        }

        let image = try XCTUnwrap(MobileWeb.data(path: "/icon-180.png"))
        let url = "data:image/png;base64," + image.base64EncodedString()
        let folder = fixture.location.storage.appending(path: "MobileImages")
        for allowed in [false, true] {
            let result = try await api(["id":UUID().uuidString, "action":"snapshot"])
            let main = try XCTUnwrap(result.snapshot?.threads.first)
            let history = try await api(["id":UUID().uuidString, "action":"history", "agentID":"main", "audience":"forYou"])
            let item = try XCTUnwrap(history.history?.first { $0.text == "Quote source" }?.itemID)
            let mutation = UUID().uuidString
            let fields: [String: Any] = ["id":mutation, "action":"send", "agentID":"main",
                                         "revision":main.revision, "images":[url], "text":"",
                                         "replyingTo":allowed ? item : "not-issued"]
            let response = try await api(fields)
            XCTAssertEqual(response.id, mutation)
            XCTAssertEqual(response.ok, allowed, response.error ?? "")
            let replay = try await api(fields)
            XCTAssertEqual(replay.id, mutation)
            XCTAssertEqual(replay.ok, allowed)
            XCTAssertEqual(replay.error, response.error)
            var changed = fields
            changed["replyingTo"] = allowed ? "not-issued" : item
            let mismatch = try await api(changed)
            XCTAssertFalse(mismatch.ok)
            XCTAssertEqual(mismatch.error, "Request ID already used.")
            if !allowed {
                XCTAssertTrue(response.error?.contains("Original message unavailable") == true)
                XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
                let turns = await provider.turns
                XCTAssertTrue(turns.isEmpty)
            }
        }
        try await eventually { await provider.turns.count == 1 }
        let turns = await provider.turns
        let turn = try XCTUnwrap(turns.first)
        XCTAssertEqual(turn.message.reply?.itemID, "original")
        XCTAssertEqual(turn.message.reply?.excerpt, "Quote source")
        XCTAssertEqual(turn.message.text, "")
        XCTAssertEqual(turn.message.files.count, 1)
        let file = try XCTUnwrap(turn.message.files.first)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [file.lastPathComponent])
        let prompts = await provider.receivedPrompts
        let prompt = try XCTUnwrap(prompts[turn.message.id])
        XCTAssertTrue(prompt.contains("Quote source"))
        let config = ThreadConfiguration(agent: .main, directory: fixture.location.root, instructions: "Test",
                                         permissions: .init(), tools: [], environment: [:])
        let params = CodexProvider.turnParams(thread: turn.thread, message: turn.message, prompt: prompt, config: config)
        let local = try XCTUnwrap(ProjectArtifact(selectedFile: file)?.availableURL)
        XCTAssertEqual(params["input"].array?.last, ["type":"localImage", "path":.string(local.path)])
        let latest = try await api(["id":UUID().uuidString, "action":"history", "agentID":"main", "audience":"forYou"])
        let sent = try XCTUnwrap(latest.history?.first { $0.kind == "user" })
        XCTAssertEqual(sent.reply?.itemID, "original")
        XCTAssertEqual(sent.reply?.excerpt, "Quote source")
        XCTAssertFalse(sent.text.contains(file.lastPathComponent))

        // A previously issued target can become internal while its reply draft
        // is still open. Recheck before storing another image or emitting a quote.
        let jump = try XCTUnwrap(sent.reply?.before)
        try await provider.complete("main")
        try await eventually { await engine.snapshot().state.conductor.run == nil }
        var hidden = TranscriptItem(id: "original", agentID: "main", kind: .assistant, text: "Quote source")
        hidden.audience = .coordination
        await engine.record(hidden)
        let stored = try await engine.history("main").first { $0.id == hidden.id }
        XCTAssertEqual(stored?.isForUser, false)
        let fresh = try await api(["id": UUID().uuidString, "action": "snapshot"])
        let revision = try XCTUnwrap(fresh.snapshot?.threads.first?.revision)
        let denied = try await api(["id": UUID().uuidString, "action": "send", "agentID": "main",
                                    "revision": revision, "images": [url], "text": "", "replyingTo": hidden.id])
        XCTAssertFalse(denied.ok)
        XCTAssertTrue(denied.error?.contains("Original message unavailable") == true)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [file.lastPathComponent])
        let scoped = try await api(["id": UUID().uuidString, "action": "history", "agentID": "main"])
        XCTAssertNil(scoped.history?.first { $0.kind == "user" }?.reply)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(scoped), as: UTF8.self).contains(hidden.text))
        let earlier = try await api(["id": UUID().uuidString, "action": "history", "agentID": "main",
                                     "audience": "forYou", "before": jump])
        XCTAssertEqual(earlier.history?.count, 0)
        let full = try await api(["id": UUID().uuidString, "action": "history", "agentID": "main", "audience": "fullStream"])
        let internalRow = try XCTUnwrap(full.history?.first { $0.text == hidden.text })
        XCTAssertNil(internalRow.itemID)
        XCTAssertNil(full.history?.first { $0.kind == "user" }?.reply)
        let active = await engine.snapshot().state.conductor
        XCTAssertTrue(active.queue.isEmpty)
    }
}

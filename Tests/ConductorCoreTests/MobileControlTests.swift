import AppKit
import Foundation
import XCTest
@testable import ConductorCore

private extension MobileControlSession {
    func call(_ action: String, id: String = UUID().uuidString, agent: String? = nil, thread: MobileThread? = nil,
              text: String? = nil, approval: String? = nil, before: String? = nil,
              audience: String? = nil) async throws -> MobileResponse {
        var body = ["id": id, "action": action]
        body["agentID"] = agent ?? thread?.id
        body["revision"] = thread?.revision
        body["text"] = text
        body["approvalID"] = approval
        body["before"] = before
        body["audience"] = audience
        let request = try JSONSerialization.data(withJSONObject: body, options: .sortedKeys)
        let response = await handle(request)
        XCTAssertLessThanOrEqual(response.count, 256 * 1024)
        return try JSONDecoder().decode(MobileResponse.self, from: response)
    }

    func snapshot() async throws -> MobileSnapshot {
        let response = try await call("snapshot")
        return try XCTUnwrap(response.snapshot)
    }

    func main() async throws -> MobileThread {
        let snapshot = try await snapshot()
        return try XCTUnwrap(snapshot.threads.first { $0.id == Agent.mainID })
    }
}

final class MobileControlTests: XCTestCase {
    private func project() async throws -> (ProjectEngine, TestProvider) {
        let fixture = try ProjectFixture()
        let provider = TestProvider()
        let engine = try ProjectEngine(location: fixture.location, sideChatReply: { _ in
            try await Task.sleep(for: .seconds(30))
            return "Explanation"
        }, provider: { provider })
        addTeardownBlock {
            await engine.shutdown()
            withExtendedLifetime(fixture) {}
        }
        await engine.connect()
        return (engine, provider)
    }

    func testSendRetrySteerStopAndStaleTurn() async throws {
        let (engine, provider) = try await project()
        let session = MobileControlSession(engine: engine)
        let initial = try await session.main()
        let send = try await session.call("send", id: "unique", thread: initial, text: "first")
        XCTAssertTrue(send.ok)
        let retry = try await session.call("send", id: "unique", thread: initial, text: "first")
        XCTAssertTrue(retry.ok)
        let mismatch = try await session.call("send", id: "unique", thread: initial, text: "second")
        XCTAssertFalse(mismatch.ok)
        try await eventually { await engine.snapshot().state.conductor.run?.turnID != nil }
        let active = try await session.main()
        let steer = try await session.call("steer", thread: active, text: "change")
        XCTAssertTrue(steer.ok)
        try await eventually { await provider.steers.first?.message.text == "change" }
        try await provider.complete("main")
        try await eventually { await engine.snapshot().state.conductor.run == nil }
        let turns = await provider.turns
        XCTAssertEqual(turns.count, 1)
        XCTAssertTrue(turns[0].message.files.isEmpty)
        try await engine.submit("new")
        try await eventually { await engine.snapshot().state.conductor.run?.turnID == "turn-1" }
        let stale = try await session.call("stop", thread: active)
        XCTAssertFalse(stale.ok)
        let current = try await session.main()
        let stop = try await session.call("stop", thread: current)
        XCTAssertTrue(stop.ok)
        try await eventually { await provider.interrupted == ["turn-1"] }
    }

    func testRevisionIsScopedToOnePhoneAndProjectAndInvalidatedOnDisconnect() async throws {
        let (engine, _) = try await project()
        let (other, _) = try await project()
        let session = MobileControlSession(engine: engine)
        let local = try await session.main()
        for peer in [MobileControlSession(engine: engine), MobileControlSession(engine: other)] {
            _ = try await peer.main()
            let forged = try await peer.call("pause", thread: local)
            XCTAssertFalse(forged.ok)
        }
        let pause = try await session.call("pause", thread: local)
        XCTAssertTrue(pause.ok)
        let paused = try await session.main()
        XCTAssertTrue(paused.paused)
        let resume = try await session.call("resume", thread: paused)
        XCTAssertTrue(resume.ok)
        let old = try await session.call("pause", thread: local)
        XCTAssertFalse(old.ok)
        let revoked = MobileControlSession(engine: engine)
        let pending = try await revoked.main()
        revoked.invalidate()
        let denied = try await revoked.call("send", thread: pending, text: "revoked")
        XCTAssertFalse(denied.ok)
        await engine.disconnect("private error")
        XCTAssertFalse(session.valid)
        let closed = try await session.call("snapshot")
        XCTAssertFalse(closed.ok)
        XCTAssertNil(closed.snapshot)
        XCTAssertFalse(closed.error?.contains("private error") == true)
    }

    func testRejectUnknownFieldsFilesAndOutOfBoundsRequests() async throws {
        let (engine, provider) = try await project()
        let session = MobileControlSession(engine: engine)
        let thread = try await session.main()
        let base = #"{"id":"abc","action":"send","agentID":"main","revision":"\#(thread.revision)","text":"a""#
        for extra in [#","files":["/tmp/example"]}"#, #","project":"other"}"#, #","decision":"acceptForSession"}"#] {
            let data = await session.handle(Data((base + extra).utf8))
            XCTAssertFalse(try JSONDecoder().decode(MobileResponse.self, from: data).ok)
        }
        let bad = try await session.call("send", thread: thread, text: String(repeating: "a", count: 8193))
        XCTAssertFalse(bad.ok)
        let unknown = try await session.call("history", agent: "/main")
        XCTAssertFalse(unknown.ok)
        let invalid = try await session.call("board", before: "-1")
        XCTAssertFalse(invalid.ok)
        let noTurns = await provider.turns.isEmpty
        XCTAssertTrue(noTurns)
    }

    func testBoundedSnapshotOmitsSettingsPathsAndTicketBodies() async throws {
        let (engine, _) = try await project()
        var settings = ProjectSettings()
        settings.memory = "private memory"
        settings.instructions = "private instructions"
        try await engine.configure(settings)
        let edits = (0..<100).map { Ticket(id: "task-\($0)", title: "Title \($0)", details: "private body") }
        try await engine.saveTickets(edits)
        let session = MobileControlSession(engine: engine)
        let snapshot = try await session.snapshot()
        XCTAssertTrue(snapshot.truncated)
        XCTAssertEqual(snapshot.tickets.count, 96)
        XCTAssertEqual(snapshot.project, engine.location.name)
        let serialized = String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self)
        for excluded in ["private memory", "private instructions", "private body", "Conductor Tests", "session-main"] {
            XCTAssertFalse(serialized.contains(excluded))
        }
        await engine.setProjectPaused(true)
        let paused = try await session.snapshot()
        XCTAssertTrue(paused.paused)
        XCTAssertTrue(paused.threads.allSatisfy { $0.actions.isEmpty })
    }

    func testMainAudienceDefaultsToForYouAndWorkerHistoryStaysAvailable() async throws {
        let (engine, _) = try await project()
        let session = MobileControlSession(engine: engine)
        let worker = try await engine.delegate(Assignment(name: "Visible worker", prompt: "Work on this"))
        await engine.record(TranscriptItem(agentID: "main", kind: .user, text: "visible"))
        for _ in 0..<128 {
            var hidden = TranscriptItem(agentID: "main", kind: .assistant, text: "internal result")
            hidden.audience = .coordination
            await engine.record(hidden)
        }
        let scoped = try await session.call("history", agent: "main")
        XCTAssertEqual(scoped.history?.map(\.text), ["visible"])
        let stream = try await session.call("history", agent: "main", audience: "fullStream")
        XCTAssertEqual(stream.history?.last?.text, "internal result")
        let workerView = try await session.call("history", agent: worker.id)
        XCTAssertTrue(workerView.history?.contains { $0.kind == "assignment" } == true)
        let snapshot = try await session.snapshot()
        XCTAssertFalse(snapshot.tickets.isEmpty)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self).contains("internal result"))
        let unsupported = try await session.call("history", agent: worker.id, audience: "fullStream")
        XCTAssertFalse(unsupported.ok)
    }

    func testHistoryAndBoardPageWithoutLeakingToolOrAttachmentMetadata() async throws {
        let (engine, _) = try await project()
        let session = MobileControlSession(engine: engine)
        let long = String(repeating: "🌳", count: 3000)
        for n in 0..<26 {
            var row = TranscriptItem(agentID: "main", kind: .assistant, text: n == 25 ? long : String(n),
                                     detail: "hidden detail")
            row.files = [URL(fileURLWithPath: "/hidden-attachment")]
            await engine.record(row)
            try await engine.post(n == 25 ? long : String(n))
        }
        await engine.record(TranscriptItem(agentID: "main", kind: .command, text: "hidden command"))
        await engine.record(TranscriptItem(agentID: "main", kind: .tool, text: "hidden tool"))
        let first = try await session.call("history", agent: "main")
        XCTAssertEqual(first.history?.last?.truncated, true)
        let older = try await session.call("history", agent: "main", before: XCTUnwrap(first.before))
        let combined = try XCTUnwrap(older.history) + XCTUnwrap(first.history)
        XCTAssertEqual(combined.count, 26)
        XCTAssertEqual(combined.first?.text, "0")
        XCTAssertEqual(Set(combined.map(\.id)).count, 26)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(combined), as: UTF8.self).contains("hidden"))
        let page = try await session.call("board")
        XCTAssertEqual(page.board?.last?.truncated, true)
        let previous = try await session.call("board", before: XCTUnwrap(page.before))
        XCTAssertEqual(previous.board?.map(\.text), ["0", "1"])
        XCTAssertNil(previous.before)
    }

    func testSingleCommandOnlyOptInAndReusedRPCIdentifier() async throws {
        let (engine, provider) = try await project()
        try await engine.submit("review")
        try await eventually { await engine.snapshot().state.conductor.run?.turnID == "turn-0" }
        let session = MobileControlSession(engine: engine, allowApprovals: true)
        let disabled = MobileControlSession(engine: engine)
        let method = "item/commandExecution/requestApproval"
        let params: JSONValue = ["threadId": "session-main", "turnId": "turn-0", "command": "git status",
                                 "availableDecisions": ["accept", "decline", "acceptForSession"]]
        let request = try XCTUnwrap(Approval(id: 18, method: method, params: params))
        await engine.handle(.approval(request), from: provider)
        let initial = try await session.snapshot()
        let approval = try XCTUnwrap(initial.approvals.first)
        XCTAssertEqual(approval.command, "git status")
        let hidden = try await disabled.snapshot()
        XCTAssertTrue(hidden.approvals.isEmpty)
        let rejected = try await disabled.call("approve", thread: hidden.threads.first, approval: approval.id)
        XCTAssertFalse(rejected.ok)
        await engine.handle(.resolved(18), from: provider)
        await engine.handle(.approval(request), from: provider)
        let stale = try await session.call("approve", thread: initial.threads.first, approval: approval.id)
        XCTAssertFalse(stale.ok)
        let fresh = try await session.snapshot()
        let next = try XCTUnwrap(fresh.approvals.first)
        XCTAssertNotEqual(approval.id, next.id)
        let pending = await engine.snapshot().approvals
        let chat = try await engine.askAboutCommand(XCTUnwrap(pending.first))
        let reused = try await session.call("approve", thread: fresh.threads.first, approval: approval.id)
        XCTAssertFalse(reused.ok)
        let held = await engine.snapshot()
        XCTAssertTrue(held.sideChats.contains { $0.id == chat && $0.isRunning })
        XCTAssertEqual(held.liveSubagents, 1)
        let untouched = await provider.decisions
        XCTAssertTrue(untouched.isEmpty)
        let accept = try await session.call("approve", thread: fresh.threads.first, approval: next.id)
        XCTAssertTrue(accept.ok)
        try await eventually { await engine.snapshot().liveSubagents == 0 }
        let resolved = await engine.snapshot()
        XCTAssertTrue(resolved.sideChats.isEmpty)
        XCTAssertTrue(resolved.approvals.isEmpty)
        let allowed = await provider.decisions[18]
        XCTAssertEqual(allowed, ["decision": "accept"])
        for (key, value): (String, JSONValue) in [
            ("additionalPermissions", ["network": ["enabled": true]]), ("networkApprovalContext", ["host": "test"]),
            ("command", .string(String(repeating: "x", count: 4097))), ("kind", "writeStdin"),
            ("kind", "humanCommand"), ("command", "cmd\u{202e}"), ("availableDecisions", ["acceptForSession", "decline"])
        ] {
            var unsupported = params
            unsupported[key] = value
            let prompt = try XCTUnwrap(Approval(id: 19, method: method, params: unsupported))
            await engine.handle(.approval(prompt), from: provider)
            let snapshot = try await session.snapshot()
            XCTAssertTrue(snapshot.approvals.isEmpty, key)
            await engine.handle(.resolved(19), from: provider)
        }
        await engine.handle(.approval(request), from: provider)
        let final = try await session.snapshot()
        let decline = try await session.call("decline", thread: final.threads.first, approval: final.approvals.first?.id)
        XCTAssertTrue(decline.ok)
        let denied = await provider.decisions[18]
        XCTAssertEqual(denied, ["decision": "decline"])
    }

    func testImageValidationScopeAndSteering() async throws {
        let (engine, provider) = try await project()
        let session = MobileControlSession(engine: engine)
        try await engine.submit("initial")
        try await eventually { await engine.snapshot().state.conductor.run?.turnID != nil }
        let thread = try await session.main()
        let png = try XCTUnwrap(MobileWeb.data(path: "/icon-180.png"))
        let valid = "data:image/png;base64," + png.base64EncodedString()
        let folder = engine.location.storage.appending(path: "MobileImages")
        func submit(_ images: Any, id: String = UUID().uuidString, via peer: MobileControlSession? = nil,
                    extra: [String: Any] = [:], route: Bool = true) async throws -> MobileResponse {
            var body: [String: Any] = ["id": id, "action": "steer", "agentID": "main",
                                       "revision": thread.revision, "text": "compare", "images": images]
            body.merge(extra) { _, new in new }
            let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])
            let response = await (peer ?? session).handle(data, imageSubmission: route)
            return try JSONDecoder().decode(MobileResponse.self, from: response)
        }
        let (other, _) = try await project()
        for peer in [MobileControlSession(engine: engine), MobileControlSession(engine: other)] {
            _ = try await peer.main()
            let response = try await submit([valid], via: peer)
            XCTAssertFalse(response.ok)
        }
        let revoked = MobileControlSession(engine: engine)
        revoked.invalidate()
        let revokedResult = try await submit([valid], via: revoked)
        XCTAssertFalse(revokedResult.ok)
        let tooLarge = Data(repeating: 0, count: MobileImageDecoder.byteLimit + 1)
        let wide = try XCTUnwrap(CGContext(data: nil, width: 2049, height: 1, bitsPerComponent: 8,
                                            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage())
        let widePNG = try XCTUnwrap(NSBitmapImageRep(cgImage: wide).representation(using: .png, properties: [:]))
        let invalid: [Any] = [[], [valid, valid, valid, valid], ["/etc/passwd"], [["path": "/etc/passwd"]],
                              ["file:///etc/passwd"], ["data:image/svg+xml;base64,PHN2Zy8+"],
                              ["data:image/jpeg;base64," + png.base64EncodedString()],
                              ["data:image/png;base64,invalid!"], ["data:image/png;base64," + png.prefix(24).base64EncodedString()],
                              ["data:image/png;base64," + widePNG.base64EncodedString()],
                              ["data:image/png;base64," + tooLarge.base64EncodedString()], [valid, "bad"]]
        for images in invalid {
            let result = try await submit(images)
            XCTAssertFalse(result.ok)
        }
        for extra in [["action": "pause"], ["agentID": "other"], ["files": "/etc/passwd"], ["path": "secret"],
                      ["text": String(repeating: "t", count: 8193)]] {
            let result = try await submit([valid], extra: extra)
            XCTAssertFalse(result.ok)
        }
        let wrongRoute = try await submit([valid], route: false)
        XCTAssertFalse(wrongRoute.ok)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        let jpeg = try XCTUnwrap(NSBitmapImageRep(data: png)?.representation(using: .jpeg, properties: [:]))
        let sent = try await submit([valid, "data:image/jpeg;base64," + jpeg.base64EncodedString()], id: "steer")
        XCTAssertTrue(sent.ok, sent.error ?? "")
        let changed = try await submit([valid], id: "steer")
        XCTAssertFalse(changed.ok)
        try await eventually { await provider.steers.count == 1 }
        let steer = await provider.steers.first?.message
        XCTAssertEqual(steer?.text, "compare")
        XCTAssertEqual(steer?.files.map(\.pathExtension), ["png", "jpg"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 2)
    }

    func testImageSubmissionRechecksJoinedMembershipAndRevocation() async throws {
        let (engine, provider) = try await project()
        let png = try XCTUnwrap(MobileWeb.data(path: "/icon-180.png"))
        func upload(_ session: MobileControlSession, _ thread: MobileThread, to id: String) async throws -> Bool {
            let fields: [String: Any] = ["id": UUID().uuidString, "action": "send", "agentID": id,
                                         "revision": thread.revision, "text": "inspect",
                                         "images": ["data:image/png;base64," + png.base64EncodedString()]]
            let data = try JSONSerialization.data(withJSONObject: fields)
            let response = await session.handle(data, imageSubmission: true)
            return try JSONDecoder().decode(MobileResponse.self, from: response).ok
        }

        let solo = MobileControlSession(engine: engine)
        let main = try await solo.main()
        _ = try await engine.prepareJoin(name: "Client")
        await engine.simulateJoined()
        let joined = MobileControlSession(engine: engine)
        let snapshot = try await joined.snapshot()
        let worker = try XCTUnwrap(snapshot.threads.first { $0.id == "local" })
        let stale = try await upload(solo, main, to: main.id)
        XCTAssertFalse(stale)
        for id in ["main", "other"] {
            let forged = try await upload(joined, worker, to: id)
            XCTAssertFalse(forged)
        }
        // A genuinely issued, unused revision must not survive a revoked pairing.
        joined.invalidate()
        let revoked = try await upload(joined, worker, to: worker.id)
        XCTAssertFalse(revoked)
        let folder = engine.location.storage.appending(path: "MobileImages")
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        let turns = await provider.turns
        XCTAssertTrue(turns.isEmpty)
    }

    func testImageStorageQuotaSymlinksAndRollback() async throws {
        let fixture = try ProjectFixture()
        let fm = FileManager.default
        let storage = fixture.location.storage
        let folder = storage.appending(path: "MobileImages", directoryHint: .isDirectory)
        try fm.createDirectory(at: storage, withIntermediateDirectories: true)
        let image = try XCTUnwrap(MobileWeb.data(path: "/icon-180.png"))
        let decoded = try await MobileImageDecoder.shared.decode(["data:image/png;base64," + image.base64EncodedString()])
        try fm.createSymbolicLink(at: folder, withDestinationURL: fixture.location.root)
        XCTAssertThrowsError(try MobileImage.submit(decoded, in: storage) { _ in XCTFail("Followed symlink") })
        try fm.removeItem(at: folder)
        XCTAssertThrowsError(try MobileImage.submit(decoded, in: storage) { _ in throw ConductorError("Failed enqueue") })
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), [])
        let full = folder.appending(path: "full.png")
        try Data().write(to: full)
        let handle = try FileHandle(forWritingTo: full)
        try handle.truncate(atOffset: 256 * 1024 * 1024)
        try handle.close()
        XCTAssertThrowsError(try MobileImage.submit(decoded, in: storage) { _ in XCTFail("Exceeded quota") })
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), ["full.png"])
    }
}

private extension ProjectEngine {
    func simulateJoined() {
        state.participation = Participation(host: "host", project: "test", machineID: "client", name: "Client")
        multiplayer.status.mode = .joined
        var worker = Agent(id: "local", name: "My worker", path: "/main/client/local", role: .worker)
        worker.multiplayerSession = state.participation?.key
        state.agents[worker.id] = worker
        var coordinator = Agent(id: "other", name: "Restricted", path: "/main/client/other", role: .coordinator)
        coordinator.multiplayerSession = state.participation?.key
        state.agents[coordinator.id] = coordinator
        publish()
    }
}

extension MobileControlTests {
    func testAccountRefreshAndShutdownInvalidateExistingAuthority() async throws {
        let (engine, _) = try await project()
        let previous = MobileControlSession(engine: engine)
        let thread = try await previous.main()
        try await engine.refreshAccount()
        XCTAssertFalse(previous.valid)
        let action = try await previous.call("send", thread: thread, text: "stale")
        XCTAssertFalse(action.ok)
        let current = MobileControlSession(engine: engine)
        XCTAssertTrue(current.valid)
        await engine.shutdown()
        XCTAssertFalse(current.valid)
        XCTAssertNil(engine.mobileScopeID)
    }

    func testJoinedScopeAndMembership() async throws {
        let (engine, _) = try await project()
        let initial = MobileControlSession(engine: engine)
        let main = try await initial.main()
        try await engine.post("Solo only")
        let unused = MobileControlSession(engine: engine)
        _ = try await engine.prepareJoin(name: "Client")
        XCTAssertNil(engine.mobileScopeID)
        XCTAssertFalse(initial.valid)
        XCTAssertFalse(unused.valid)
        let whileJoining = MobileControlSession(engine: engine)
        await engine.simulateJoined()
        XCTAssertFalse(whileJoining.valid)
        let old = try await initial.call("send", thread: main, text: "old project")
        XCTAssertFalse(old.ok)
        let joined = MobileControlSession(engine: engine)
        let snapshot = try await joined.snapshot()
        XCTAssertEqual(snapshot.threads.map(\.id), ["local"])
        let joinedPosts = try await joined.call("board")
        XCTAssertEqual(joinedPosts.board?.count, 0)
        for id in ["main", "other"] {
            let read = try await joined.call("history", agent: id)
            XCTAssertFalse(read.ok)
            let action = try await joined.call("send", agent: id, thread: snapshot.threads.first, text: "forged")
            XCTAssertFalse(action.ok)
        }
        let pause = try await joined.call("pause", thread: snapshot.threads.first)
        XCTAssertTrue(pause.ok)
        await engine.disconnectMultiplayer()
        XCTAssertFalse(joined.valid)
        XCTAssertNil(engine.mobileScopeID)
        await engine.leaveMultiplayer()
        let solo = MobileControlSession(engine: engine)
        let detached = try await solo.snapshot()
        XCTAssertEqual(detached.threads.map(\.id), ["main"])
        let soloPosts = try await solo.call("board")
        XCTAssertEqual(soloPosts.board?.map(\.text), ["Solo only"])
        await engine.disconnectMultiplayer()
        XCTAssertFalse(solo.valid)
    }
}

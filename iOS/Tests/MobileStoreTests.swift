import XCTest
@testable import ConductorMobile

@MainActor
final class MobileStoreTests: XCTestCase {
    private func open(_ client: StoreFixture) async -> MobileStore {
        let store = MobileStore(client: client)
        await store.refresh()
        store.selectProject("one")
        await store.refresh()
        store.selectThread("main")
        await store.refresh()
        return store
    }

    func testPagingAndStreamingReplacement() async {
        let client = StoreFixture()
        let store = await open(client)
        XCTAssertEqual(store.messages.map(\.id), ["2", "3"])
        await store.loadOlderMessages()
        await store.loadOlderPosts()
        await client.advance()
        await store.refresh()
        XCTAssertEqual(store.messages.map(\.id), ["1", "2", "3", "4"])
        XCTAssertEqual(store.messages[2].text, "final")
        XCTAssertEqual(store.posts.map(\.id), ["1", "2"])
        XCTAssertFalse(store.hasOlderPosts)
        XCTAssertFalse(store.hasOlderMessages)
        store.selectAudience(.fullStream)
        XCTAssertTrue(store.messages.isEmpty)
        await store.refresh()
        XCTAssertEqual(store.messages.map(\.id), ["3", "4"])
        XCTAssertTrue(store.hasOlderMessages)
    }

    func testRepeatedEmptyLatestPagePreservesOlderRowsAndCursor() async {
        let client = StoreFixture()
        await client.hideLatest(before: "5")
        let store = await open(client)
        XCTAssertTrue(store.messages.isEmpty && store.posts.isEmpty)
        await store.loadOlderMessages()
        await store.loadOlderPosts()
        await store.refresh()
        XCTAssertEqual(store.messages.map(\.id), ["4"])
        XCTAssertEqual(store.posts.map(\.id), ["4"])
        await store.loadOlderMessages()
        await store.loadOlderPosts()
        await store.refresh()
        XCTAssertEqual(store.messages.map(\.id), ["3", "4"])
        XCTAssertEqual(store.posts.map(\.id), ["3", "4"])
        XCTAssertFalse(store.hasOlderMessages)
        XCTAssertFalse(store.hasOlderPosts)

        await client.hideLatest(before: "6")
        await store.refresh()
        XCTAssertTrue(store.messages.isEmpty && store.posts.isEmpty)
        XCTAssertTrue(store.hasOlderMessages && store.hasOlderPosts)
        await store.loadOlderMessages()
        await store.loadOlderPosts()
        XCTAssertEqual(store.messages.first?.id, "5")
        XCTAssertEqual(store.posts.first?.id, "5")
        await client.hideLatest(before: nil)
        await store.refresh()
        XCTAssertTrue(store.messages.isEmpty && store.posts.isEmpty)
        XCTAssertFalse(store.hasOlderMessages || store.hasOlderPosts)
    }

    func testMatchingEmptyPageCursorDoesNotCarryRowsAcrossScopes() async {
        let client = StoreFixture()
        await client.hideLatest(before: "5")
        let store = await open(client)
        await store.loadOlderMessages()
        await store.loadOlderPosts()
        store.selectAudience(.fullStream)
        await store.refresh()
        XCTAssertTrue(store.messages.isEmpty)
        XCTAssertEqual(store.posts.first?.id, "4")
        await store.loadOlderMessages()
        store.selectThread(nil)
        store.selectThread("main")
        await store.refresh()
        XCTAssertTrue(store.messages.isEmpty)
        await store.loadOlderMessages()
        store.selectProject("two")
        await store.refresh()
        store.selectThread("main")
        await store.refresh()
        XCTAssertTrue(store.messages.isEmpty && store.posts.isEmpty)
    }

    func testSwitchWhileReadingAndDraftLifetime() async {
        let client = StoreFixture()
        let store = await open(client)
        let draft = store.draft(for: "main")
        await client.hold(.history)
        let refresh = Task { await store.refresh() }
        await client.waitUntilHeld()
        store.selectProject("two")
        await store.refresh()
        store.selectThread("main")
        await store.refresh()
        await client.release()
        await refresh.value
        XCTAssertEqual(store.messages.first?.text, "two")
        XCTAssertFalse(store.draft(for: "main") === draft)
        store.selectProject("one")
        XCTAssertTrue(store.draft(for: "main") === draft)
        store.reset()
        await store.refresh()
        store.selectProject("one")
        XCTAssertFalse(store.draft(for: "main") === draft)
        store.reset()
    }

    func testSwitchDuringMutationAndReopenSameProject() async throws {
        let client = StoreFixture()
        let store = await open(client)
        let scope = store.scopeID
        let thread = try XCTUnwrap(store.thread)
        await client.hold(.send)
        let send = Task { await store.perform(.send, thread: thread, text: "hello", scopeID: scope) }
        await client.waitUntilHeld()
        store.selectProject("two")
        await store.refresh()
        await client.release()
        let accepted = await send.value
        XCTAssertFalse(accepted)
        XCTAssertEqual(store.snapshot?.project, "two")
        XCTAssertNil(store.errorMessage)
        store.selectProject("one")
        await store.refresh()
        let stale = await store.perform(.send, thread: thread, text: "hello", scopeID: scope)
        XCTAssertFalse(stale)
        let writes = await client.writes
        XCTAssertEqual(writes, ["one"])
    }

    func testLostWriteIsNeverReplayedAndStaleRevisionIsRefused() async throws {
        let client = StoreFixture()
        let store = await open(client)
        let thread = try XCTUnwrap(store.thread)
        await client.fail(.offline)
        let sent = await store.perform(.send, thread: thread, text: "hello")
        XCTAssertFalse(sent)
        XCTAssertTrue(store.errorMessage?.contains("confirm") == true)
        await store.refresh()
        await client.advance()
        await store.refresh()
        let stale = await store.perform(.send, thread: thread, text: "hello")
        XCTAssertFalse(stale)
        let writes = await client.writes
        XCTAssertEqual(writes, ["one"])
    }

    func testDetailMutationsRequireMatchingReadAndEditableRow() async {
        let client = StoreFixture()
        let store = await open(client)
        let scope = store.scopeID
        var command = MobileRequest(id: UUID().uuidString, action: .removeQueued, agentID: "main",
                                    revision: "queue-version", queueID: "first")
        let unseen = await store.perform(command, scopeID: scope)
        XCTAssertFalse(unseen)
        _ = await store.queue(for: "main", scopeID: scope)
        command.queueID = "clipped"
        let clipped = await store.perform(command, scopeID: scope)
        XCTAssertFalse(clipped)
        command.queueID = "first"
        let removed = await store.perform(command, scopeID: scope)
        XCTAssertTrue(removed)
        await store.refresh()
        let repeated = await store.perform(command, scopeID: scope)
        XCTAssertFalse(repeated)
        _ = await store.ticket("a", scopeID: scope)
        let edit = MobileRequest(id: UUID().uuidString, action: .editTicket, revision: "ticket-version",
                                 ticketID: "a", title: "Updated")
        let saved = await store.perform(edit, scopeID: scope)
        XCTAssertTrue(saved)
        await store.refresh()
    }

    func testTerminalUsesPairingScopeAndIndependentPermission() async throws {
        let client = StoreFixture()
        let store = MobileStore(client: client)
        let pairing = store.sessionID
        _ = try await store.terminal(.init(action: .poll), sessionID: pairing)
        await store.refresh()
        store.selectProject("one")
        await store.refresh()
        await client.fail(.rejected(403))
        do {
            _ = try await store.terminal(.init(action: .poll), sessionID: pairing)
            XCTFail("Expected permission denial")
        } catch PhoneClientError.rejected(403) {}
        XCTAssertEqual(store.projectID, "one")
        XCTAssertEqual(store.sessionID, pairing)
        store.reset()
        do {
            _ = try await store.terminal(.init(action: .poll), sessionID: pairing)
            XCTFail("An old terminal must not use a new pairing")
        } catch is CancellationError {}
        let calls = await client.terminalCalls
        XCTAssertEqual(calls, 2)
    }

    func testProjectRejectionAndSessionRevocation() async {
        let client = StoreFixture()
        let store = await open(client)
        await client.fail(.rejected(403))
        await store.refresh()
        XCTAssertNil(store.projectID)
        XCTAssertFalse(store.unauthorized)
        XCTAssertEqual(store.projects.map(\.id), ["two"])
        store.selectProject("two")
        await store.refresh()
        await client.fail(.unauthorized)
        await store.refresh()
        XCTAssertTrue(store.unauthorized)
        XCTAssertNil(store.snapshot)
        XCTAssertTrue(store.projects.isEmpty)
    }
}

private actor StoreFixture: PhoneAPI, PhoneTerminalAPI {
    private(set) var terminalCalls = 0

    func terminal(_ request: MobileTerminalRequest) throws -> MobileTerminalResponse {
        terminalCalls += 1
        if let failure {
            self.failure = nil
            throw failure
        }
        return MobileTerminalResponse(closed: true)
    }

    private var advanced = false
    private var hiddenLatest = false
    private var hiddenCursor: String?
    func hideLatest(before cursor: String?) {
        hiddenLatest = true
        hiddenCursor = cursor
    }
    private var failure: PhoneClientError?
    private var heldAction: MobileRequest.Action?
    private var blocked: CheckedContinuation<Void, Never>?
    private var waiting: CheckedContinuation<Void, Never>?
    private(set) var writes = [String]()

    func advance() { advanced = true }
    func fail(_ error: PhoneClientError) { failure = error }
    func hold(_ action: MobileRequest.Action) { heldAction = action }
    func waitUntilHeld() async {
        if blocked == nil { await withCheckedContinuation { waiting = $0 } }
    }
    func release() { blocked?.resume(); blocked = nil }

    func restore() -> String? { nil }
    func info() -> PhoneConnection? { nil }
    func pair(origin: String, code: String, name: String) {}
    func logout() {}
    func disconnect() {}
    func reconnect() {}
    func setActive(_ active: Bool) {}
    func projects() -> [PhoneProject] {
        ["one", "two"].map { PhoneProject(id: $0, name: "Same", ready: true) }
    }

    func send(_ request: MobileRequest, projectID: String) async throws -> MobileResponse {
        if request.action == .send { writes.append(projectID) }
        if heldAction == request.action {
            heldAction = nil
            await withCheckedContinuation {
                blocked = $0
                waiting?.resume()
                waiting = nil
            }
        }
        if let failure {
            self.failure = nil
            throw failure
        }
        var response = MobileResponse(id: request.id)
        if hiddenLatest, request.action == .history || request.action == .board {
            let ids = request.before.flatMap(Int.init).map { [String($0 - 1)] } ?? []
            response.before = request.before == nil ? hiddenCursor : ids.first.flatMap { $0 == "3" ? nil : $0 }
            if request.action == .history {
                response.history = ids.map {
                    MobileMessage(id: $0, kind: "text", text: projectID, timestamp: 0, streaming: false, truncated: false)
                }
            } else {
                response.board = ids.map {
                    MobilePost(id: $0, sender: "main", recipient: nil, tags: [], text: projectID, timestamp: 0, truncated: false)
                }
            }
            return response
        }
        switch request.action {
        case .snapshot:
            let thread = MobileThread(id: "main", name: "Main", role: "conductor", status: "ready",
                                      revision: advanced ? "new" : "old", paused: false, running: false,
                                      queued: 2, actions: [.send, .removeQueued])
            response.snapshot = MobileSnapshot(project: projectID, ready: true, paused: false,
                                               threads: [thread], tickets: [], approvals: [], truncated: false,
                                               actions: [.editTicket])
        case .queue:
            response.revision = "queue-version"
            response.queue = [MobileQueued(id: "first", text: "Complete", editable: true),
                              MobileQueued(id: "clipped", text: "Partial", editable: false)]
        case .ticket:
            response.revision = "ticket-version"
            response.ticket = MobileTicket(id: "a", title: "Original", status: "todo", assignee: nil)
        case .history:
            let ids = request.before == nil ? (advanced ? ["3", "4"] : ["2", "3"]) : ["1"]
            response.history = ids.map {
                MobileMessage(id: $0, kind: "text", text: advanced ? "final" : projectID,
                              timestamp: 0, streaming: $0 == "3" && !advanced, truncated: false)
            }
            response.before = request.before == nil ? ids.first : nil
        case .board:
            response.board = [MobilePost(id: request.before == nil ? "2" : "1", sender: "main",
                                         recipient: nil, tags: [], text: projectID, timestamp: 0, truncated: false)]
            response.before = request.before == nil ? "2" : nil
        default: break
        }
        return response
    }
}

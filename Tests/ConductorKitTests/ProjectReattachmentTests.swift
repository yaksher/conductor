import Foundation
import XCTest
@testable import ConductorCore
@testable import ConductorKit

@MainActor
final class ProjectReattachmentTests: XCTestCase {
    private func fixture() async throws -> ProjectEngine {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let location = ProjectLocation(root: folder.appendingPathComponent("checkout"), storage: folder.appendingPathComponent("state"))
        try FileManager.default.createDirectory(at: location.root, withIntermediateDirectories: true)
        try location.requiredSetup()?.initialize()
        do {
            let journal = try ProjectJournal(storage: location.storage)
            var state = ProjectState()
            state.agents[Agent.mainID]?.hasUnread = true
            try journal.save(state)
            try journal.put(.init(agentID: Agent.mainID, kind: .assistant, text: "Waiting for you"))
        }
        let engine = try await ProjectEngine.open(location)
        addTeardownBlock {
            await engine.shutdown()
            try FileManager.default.removeItem(at: folder)
        }
        return engine
    }

    private func preferences() throws -> UserDefaults {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func waitFor(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !ready() {
            guard ContinuousClock.now < deadline else { throw ConductorError("Timed out waiting for the project window.") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testUnreadAfterRelaunchOpensAtLastReadMessage() async throws {
        let engine = try await fixture()
        let prefs = try preferences()
        let initial = await engine.snapshot()
        let first = ProjectWindow(engine: engine, initial: initial, preferences: prefs)
        first.show(Agent.mainID)
        try await waitFor { first.conversation.loaded }
        let previous = try XCTUnwrap(first.conversation.rows.last)
        await engine.record(.init(agentID: Agent.mainID, kind: .assistant, text: "New answer"))
        let reopened = ProjectWindow(engine: engine, initial: initial, preferences: prefs)
        reopened.show(Agent.mainID)
        try await waitFor { reopened.conversation.loaded }
        XCTAssertEqual(reopened.conversation.position?.message.id, previous.id)
        XCTAssertEqual(reopened.conversation.rows.last?.text, "New answer")
        XCTAssertFalse(reopened.conversation.following)
        first.detach()
        reopened.detach()
    }

    func testReadingPositionRestoresUntilJumpToLatest() async throws {
        let engine = try await fixture()
        let prefs = try preferences()
        let snapshot = await engine.snapshot()
        let row = try await engine.history(Agent.mainID).first
        let anchor = ConversationTarget(try XCTUnwrap(row))
        let first = ProjectWindow(engine: engine, initial: snapshot, preferences: prefs)
        first.show(Agent.mainID)
        first.conversation.track(.init(message: anchor, offset: -9), following: false)
        let reopened = ProjectWindow(engine: engine, initial: snapshot, preferences: prefs)
        reopened.show(Agent.mainID)
        XCTAssertEqual(reopened.conversation.position?.message.id, anchor.id)
        XCTAssertEqual(reopened.conversation.position?.offset, -9)
        XCTAssertFalse(reopened.conversation.following)
        reopened.showLatest(Agent.mainID)
        reopened.show(Agent.mainID)
        XCTAssertTrue(reopened.conversation.following)
        first.detach()
        reopened.detach()
    }

    func testRemoveFromProjectsPersistsUntilExplicitReopen() async throws {
        let engine = try await fixture()
        let prefs = try preferences()
        let path = engine.location.id
        prefs.set([path, "/missing"], forKey: "recentProjects")
        func makeStudio() -> Studio {
            Studio(preferences: prefs, openProjects: { [path] }, makeWindow: { _ in
                ProjectWindow(engine: engine, initial: await engine.snapshot(), preferences: prefs)
            })
        }
        let studio = makeStudio()
        studio.restore(arguments: [])
        try await waitFor { !studio.restoring }
        studio.forget("/missing")
        studio.forget(path)
        XCTAssertTrue(studio.projectPaths.isEmpty)
        XCTAssertEqual(studio.selected, path)
        XCTAssertNotNil(studio.current)
        let restored = makeStudio()
        restored.restore(arguments: [])
        try await waitFor { !restored.restoring }
        XCTAssertTrue(restored.projectPaths.isEmpty)
        restored.open(engine.location.root)
        try await waitFor { restored.opening == nil }
        XCTAssertEqual(restored.projectPaths, [path])
        XCTAssertEqual(prefs.stringArray(forKey: "hiddenProjects"), [])
    }

    func testRestoresAllLiveProjectsOnceWithoutReadingHiddenThreads() async throws {
        let first = try await fixture(), second = try await fixture()
        let preferences = try preferences()
        let recent = [second.location.id, "/missing/inactive"]
        preferences.set(recent, forKey: "recentProjects")
        var opens = [String]()
        let studio = Studio(preferences: preferences, openProjects: {
            [first.location.id, second.location.id, first.location.id]
        }, makeWindow: { location in
            opens.append(location.id)
            let engine = location.id == first.location.id ? first : second
            return ProjectWindow(engine: engine, initial: await engine.snapshot(), preferences: preferences)
        })
        studio.restore(arguments: [])
        studio.restore(arguments: [])
        XCTAssertTrue(studio.restoring)
        try await waitFor { !studio.restoring && studio.current?.state.conductor.hasUnread == false }
        XCTAssertNil(studio.error)
        XCTAssertFalse(studio.restoreIncomplete)
        XCTAssertEqual(opens, [first.location.id, second.location.id])
        XCTAssertEqual(studio.selected, second.location.id)
        XCTAssertEqual(studio.current?.conversation.rows.map(\.text), ["Waiting for you"])
        XCTAssertEqual(studio.projectPaths, recent + [first.location.id])
        XCTAssertEqual(preferences.stringArray(forKey: "recentProjects"), recent)
        let hidden = await first.snapshot()
        XCTAssertTrue(hidden.state.conductor.hasUnread)

        studio.open(first.location.root)
        try await waitFor { studio.opening == nil && studio.current?.state.conductor.hasUnread == false }
        XCTAssertEqual(studio.selected, first.location.id)
        XCTAssertEqual(opens.count, 2)
        studio.detach()
        try await first.submit("The host is still available")
        let queued = await first.snapshot()
        XCTAssertEqual(queued.state.conductor.queue.last?.text, "The host is still available")
    }

    func testFinderSelectionDuringRestoreSurvivesAnotherProjectFailingToAttach() async throws {
        let explicit = try await fixture()
        let preferences = try preferences()
        let other = explicit.location.root.deletingLastPathComponent().appendingPathComponent("Missing")
        let studio = Studio(preferences: preferences, openProjects: {
            [other.path, explicit.location.id]
        }, makeWindow: { location in
            guard location.id == explicit.location.id else { throw ConductorError("Project unavailable") }
            return ProjectWindow(engine: explicit, initial: await explicit.snapshot(), preferences: preferences)
        })
        studio.restore(arguments: ["Conductor", "--project", other.path])
        studio.open(explicit.location.root)
        try await waitFor { !studio.restoring && studio.opening == nil }
        XCTAssertTrue(studio.restoreIncomplete)
        XCTAssertTrue(studio.error?.contains("Project unavailable") == true)
        XCTAssertEqual(studio.selected, explicit.location.id)
        XCTAssertEqual(studio.recent, [explicit.location.id])
        XCTAssertEqual(studio.projects.count, 1)
        XCTAssertNil(studio.setup)
        studio.detach()
    }

    func testRestoringRejectsRedirectedProjectAndCanRetry() async throws {
        let engine = try await fixture()
        let preferences = try preferences()
        let alias = engine.location.root.deletingLastPathComponent().appendingPathComponent("redirected")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: engine.location.root)
        var paths = [alias.path]
        var count = 0
        let studio = Studio(preferences: preferences, openProjects: { paths }, makeWindow: { _ in
            count += 1
            return ProjectWindow(engine: engine, initial: await engine.snapshot(), preferences: preferences)
        })
        studio.restore(arguments: [])
        try await waitFor { !studio.restoring }
        XCTAssertTrue(studio.restoreIncomplete)
        XCTAssertEqual(count, 0)
        XCTAssertTrue(studio.projects.isEmpty)
        paths = [engine.location.id]
        studio.error = nil
        studio.restore(arguments: [])
        try await waitFor { !studio.restoring }
        XCTAssertFalse(studio.restoreIncomplete)
        XCTAssertEqual(count, 1)
        XCTAssertEqual(studio.selected, engine.location.id)
        studio.detach()
    }

    func testReconnectRefreshesTranscriptArtifactsAndBoardWithoutDroppingDraft() async throws {
        let engine = try await fixture()
        let updates = AsyncStream<ProjectEvent>.makeStream()
        let project = ProjectWindow(engine: engine, initial: await engine.snapshot(), preferences: try preferences(),
                                    events: updates.stream)
        await project.start()
        project.setCurrent(true)
        try await waitFor { project.conversation.rows.count == 1 }
        let draft = project.draft
        draft.text = "Still editing"
        var visible = TranscriptItem(agentID: "main", kind: .assistant, text: "[Draft](draft.pdf)")
        await engine.record(visible)
        let liveRows = try await engine.history("main")
        visible = try XCTUnwrap(liveRows.last)
        updates.continuation.yield(.items([visible]))
        try await waitFor { project.conversation.rows.last?.id == visible.id && project.artifacts.recents.first?.name == "draft.pdf" }
        project.reply(to: visible)
        XCTAssertNotNil(draft.reply)

        updates.continuation.yield(.reconnecting)
        try await waitFor { project.reconnecting }
        project.submit()
        XCTAssertEqual(draft.text, "Still editing")
        XCTAssertFalse(project.hasPendingSends)

        // The feed skipped an audience correction and a completed message.
        visible.audience = .coordination
        await engine.record(visible)
        let completed = TranscriptItem(agentID: "main", kind: .assistant, text: "[Final](final.pdf)")
        await engine.record(completed)
        updates.continuation.yield(.resync(await engine.snapshot()))
        try await waitFor {
            project.conversation.rows.last?.id == completed.id && draft.reply == nil
                && project.artifacts.recents.map(\.name) == ["final.pdf"]
        }
        XCTAssertFalse(project.conversation.rows.contains { $0.id == visible.id })
        XCTAssertFalse(project.reconnecting)
        XCTAssertTrue(project.draft === draft)
        XCTAssertEqual(draft.text, "Still editing")

        project.select(.board)
        let post = try await engine.post("Live post")
        updates.continuation.yield(.post(post))
        try await waitFor { project.board.last?.id == post.id }
        let missed = try await engine.post("Backfilled post")
        updates.continuation.yield(.resync(await engine.snapshot()))
        try await waitFor { project.board.last?.id == missed.id }
        XCTAssertEqual(project.board.map(\.id), [post.id, missed.id])
        XCTAssertNil(project.error)
        project.detach()
        updates.continuation.finish()
    }
}

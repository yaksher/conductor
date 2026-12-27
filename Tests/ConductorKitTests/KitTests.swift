import AppKit
import SwiftUI
import XCTest
@testable import ConductorCore
@testable import ConductorKit

final class KitTests: XCTestCase {
    func testProjectSearchIncludesPathsAndDetailsAndLimitsLargeLists() async throws {
        var state = ProjectState()
        for i in 0..<1_000 {
            var agent = Agent(id: "thread-\(i)", name: "Reviewer \(i)", path: "/main/branch-\(i)", role: .worker)
            agent.createdAt = Date(timeIntervalSince1970: Double(10_000 + i))
            state.agents[agent.id] = agent
        }
        let tickets = (0..<5_000).map { i in
            Ticket(id: "t-\(i)", title: "Feature \(i)", details: i == 4999 ? "round trip" : "Summary")
        }
        let snapshot = ProjectSnapshot(state: state, tickets: tickets)
        let agents = try await ProjectMatches.find("REVIEWER", in: snapshot)
        XCTAssertEqual(agents.agents.map(\.id), (0..<8).map { "thread-\($0)" })
        let path = try await ProjectMatches.find("branch-999", in: snapshot)
        XCTAssertEqual(path.agents.map(\.id), ["thread-999"])
        let broad = try await ProjectMatches.find("Feature", in: snapshot)
        XCTAssertEqual(broad.tickets.count, 10)
        let detail = try await ProjectMatches.find("Round trip", in: snapshot)
        XCTAssertEqual(detail.tickets.map(\.id), ["t-4999"])
    }

    func testOutlineFiltersKeepAncestorsWithoutRecursion() {
        let tickets = (0..<5_000).map { i in
            Ticket(id: "t-\(i)", title: "Task \(i)", status: i == 4999 ? .review : .todo,
                   parentID: i == 0 ? nil : "t-\(i - 1)")
        }
        let outline = TaskOutline(tickets: tickets, query: "4999", statuses: [.review], collapsed: [])
        XCTAssertEqual(outline.matching, 1)
        XCTAssertEqual(outline.rows.last?.depth, 4999)
        let folded = TaskOutline(tickets: tickets, query: "", statuses: Set(TicketStatus.allCases), collapsed: ["t-1"])
        XCTAssertEqual(folded.rows.count, 2)
    }

    @MainActor
    func testReopenedRemoteProjectKeepsLocalConductorOutOfNavigationUntilDetach() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let client = ProjectLocation(root: root.appendingPathComponent("Client"), storage: root.appendingPathComponent("State"))
        try FileManager.default.createDirectory(at: client.root, withIntermediateDirectories: true)
        let git = try GitCommand(root: client.root)
        try git.run(["init", "--quiet", "--template=", "--initial-branch=main"])
        try git.run(["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "-c", "core.hooksPath=/dev/null",
                     "commit", "--quiet", "--allow-empty", "--no-gpg-sign", "-m", "Fixture"])
        let participation = Participation(host: "fixture", project: UUID().uuidString, machineID: "fixture-client", name: "Client")
        let coordinator = Agent(id: "local-coordinator", name: "Local coordinator", path: "/main/local-coordinator",
                                role: .coordinator, parentID: Agent.mainID)
        var worker = Agent(id: "remote-worker", name: "Remote worker", path: "/main/client/worker", role: .worker)
        worker.multiplayerSession = participation.key
        do {
            let journal = try ProjectJournal(storage: client.storage)
            var state = ProjectState()
            state.participation = participation
            state.agents[coordinator.id] = coordinator
            state.agents[worker.id] = worker
            try journal.save(state)
            try journal.put(.init(agentID: Agent.mainID, kind: .user, text: "Original main thread"))
            try journal.put(.init(agentID: coordinator.id, kind: .assistant, text: "Original coordinator thread"))
        }

        let engine = try await ProjectEngine.open(client)
        let restored = await engine.snapshot()
        let project = ProjectWindow(engine: engine, initial: restored)
        XCTAssertEqual(restored.multiplayer.mode, .disconnected)
        XCTAssertTrue(restored.multiplayer.isRemote)
        XCTAssertEqual(project.page, .overview)
        project.show(Agent.mainID)
        XCTAssertEqual(project.page, .overview)
        project.show(coordinator.id)
        XCTAssertEqual(project.page, .overview)
        XCTAssertEqual(project.visibleAgents.map(\.id), [worker.id])
        let matches = try await ProjectMatches.find("", in: restored)
        XCTAssertEqual(matches.agents.map(\.id), [worker.id])

        await engine.disconnectMultiplayer()
        let disconnected = await engine.snapshot()
        XCTAssertTrue(disconnected.multiplayer.isRemote)
        await engine.leaveMultiplayer()
        let detached = await engine.snapshot()
        let localProject = ProjectWindow(engine: engine, initial: detached)
        XCTAssertEqual(detached.multiplayer.mode, .solo)
        XCTAssertFalse(detached.multiplayer.isRemote)
        XCTAssertEqual(localProject.page, .conversation(Agent.mainID))
        XCTAssertEqual(Set(localProject.visibleAgents.map(\.id)), [Agent.mainID, coordinator.id])
        let mainHistory = try await engine.history(Agent.mainID)
        let coordinatorHistory = try await engine.history(coordinator.id)
        XCTAssertEqual(mainHistory.map(\.text), ["Original main thread"])
        XCTAssertEqual(coordinatorHistory.map(\.text), ["Original coordinator thread"])
        await engine.shutdown()
    }

    @MainActor
    func testDraftAndStreamingViewportRemainIndependent() {
        let draft = Draft()
        draft.text = "Do not change this.\n" + String(repeating: "本", count: 1024)
        let conversation = Conversation()
        let start = ContinuousClock.now
        for i in 0..<10_000 {
            let row = TranscriptItem(id: "stream", agentID: "worker", kind: .assistant, text: "Content \(i)", streaming: true)
            conversation.receive([row], for: "worker")
        }
        print("10,000 updates of one visible row:", start.duration(to: .now))
        XCTAssertEqual(conversation.rows.count, 1)
        XCTAssertEqual(conversation.rows.first?.text, "Content 9999")
        XCTAssertEqual(draft.text.count, 1044)
    }

    private func makeProject(in root: URL) throws -> ProjectLocation {
        let location = ProjectLocation(root: root.appendingPathComponent("Orbit", isDirectory: true),
                                       storage: root.appendingPathComponent("state", isDirectory: true))
        try FileManager.default.createDirectory(at: location.root, withIntermediateDirectories: true)
        for arguments in [["init", "-b", "main"], ["commit", "--allow-empty", "-m", "Fixture"]] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.currentDirectoryURL = location.root
            process.arguments = ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                                 "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgSign=false"] + arguments
            process.standardOutput = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
        }
        return location
    }

    @MainActor
    func testAudienceAppliesToQueuePreviewsAndArtifactSources() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let location = try makeProject(in: root)
        let visible = TranscriptItem(agentID: "main", kind: .assistant, text: "[visible](public.pdf)")
        let hidden = TranscriptItem(agentID: "main", kind: .result, text: "[new](public.pdf) [internal](internal.pdf)")
        do {
            let journal = try ProjectJournal(storage: location.storage)
            try journal.save(ProjectState())
            try journal.put(visible)
            try journal.put(hidden)
        }
        let engine = try await ProjectEngine.open(location)
        let suite = UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        var state = ProjectState()
        state.agents["main"]?.queue = [.init("internal", origin: .result), .init("request", origin: .user)]
        state.agents["main"]?.run = Run(message: .init("agent request", origin: .conductor))
        state.agents["main"]?.run?.userSteered = true
        let project = ProjectWindow(engine: engine, initial: .init(state: state), preferences: preferences)
        XCTAssertEqual(project.visibleQueueCount, 1)
        XCTAssertNil(project.preview(for: state.conductor))
        try await project.artifacts.load(state: state)
        XCTAssertEqual(project.artifacts.recents.map(\.messageID), [visible.id])
        XCTAssertTrue(project.artifacts(for: hidden).isEmpty)
        project.setStreamMode(.fullStream)
        XCTAssertEqual(project.visibleQueueCount, 2)
        XCTAssertEqual(project.preview(for: state.conductor), "agent request")
        try await project.artifacts.load(state: state)
        XCTAssertEqual(project.artifacts.recents.count, 2)
        let file = try XCTUnwrap(project.artifacts.recents.first { $0.name == "internal.pdf" })
        project.pin(file)
        XCTAssertTrue(project.isPinned(file))
        project.showSource(file)
        XCTAssertEqual(project.conversation.historyTarget, hidden.id)
        project.setStreamMode(.forYou)
        XCTAssertNil(project.conversation.historyTarget)
        XCTAssertFalse(project.isPinned(file))
        project.showSource(file)
        XCTAssertNil(project.conversation.historyTarget)
        XCTAssertEqual(project.error, "Open Full Stream to see this source.")
        project.setStreamMode(.fullStream)
        XCTAssertTrue(project.isPinned(file))
        await engine.shutdown()
    }

    @MainActor
    func testAudiencePagingAndSearch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let location = try makeProject(in: root)
        do {
            let journal = try ProjectJournal(storage: location.storage)
            var state = ProjectState()
            state.agents["main"]?.hasUnread = true
            try journal.save(state)
            for i in 1...61 {
                try journal.put(.init(agentID: "main", kind: .assistant, text: "Visible \(i)"))
            }
            try journal.put(.init(agentID: "worker", kind: .command, text: "Visible worker"))
            for i in 1...80 {
                try journal.put(.init(agentID: "main", kind: .command, text: "Visible only in full stream \(i)"))
            }
        }
        let engine = try await ProjectEngine.open(location)
        let suite = UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let request = try XCTUnwrap(Approval(id: .int(7), method: Approval.Kind.command.rawValue,
                                             params: ["command": "swift test"]))
        let approval = PendingApproval(agentID: "main", request: request)
        var state = ProjectState()
        state.agents["worker"] = Agent(id: "worker", name: "Worker", path: "/main/worker", role: .worker)
        state.agents["main"]?.queue = [.init("internal", origin: .result), .init("your request", origin: .user)]
        let snapshot = ProjectSnapshot(state: state, approvals: [approval])
        let project = ProjectWindow(engine: engine, initial: snapshot, preferences: preferences)
        XCTAssertEqual(project.streamMode, .forYou)
        XCTAssertEqual(project.visibleConductor.queue.map(\.text), ["your request"])
        XCTAssertEqual(project.pending, [approval])
        let conversation = project.conversation
        try await conversation.load("main", client: project.client)
        XCTAssertTrue(conversation.hasEarlier)
        XCTAssertEqual(conversation.rows.map(\.text), (2...61).map { "Visible \($0)" })
        try await conversation.load("main", client: project.client, direction: .earlier)
        XCTAssertFalse(conversation.hasEarlier)
        XCTAssertEqual(conversation.rows.map(\.text), (1...61).map { "Visible \($0)" })
        let results = try await project.searchMessages("Visible")
        XCTAssertEqual(results.count, 35)
        XCTAssertEqual(results.first?.agentID, "worker")
        XCTAssertTrue(results.dropFirst().allSatisfy { $0.kind == .assistant })

        project.select(.conversation("main"), target: results.last)
        try await waitForPage(project)
        let history = await engine.snapshot()
        XCTAssertTrue(history.state.conductor.hasUnread)
        XCTAssertTrue(project.conversation.rows.contains { $0.id == results.last?.id })
        XCTAssertEqual(project.conversation.rows.last?.text, "Visible 61")
        project.draft.text = "Keep this draft"
        project.setStreamMode(.fullStream)
        XCTAssertEqual(project.conversation.historyTarget, results.last?.id)
        XCTAssertEqual(project.visibleConductor.queue.count, 2)
        XCTAssertEqual(project.pending, [approval])
        XCTAssertEqual(ProjectWindow(engine: engine, initial: snapshot, preferences: preferences).streamMode, .fullStream)
        let other = try await ProjectEngine.open(makeProject(in: root.appendingPathComponent("another")))
        XCTAssertEqual(ProjectWindow(engine: other, initial: snapshot, preferences: preferences).streamMode, .forYou)
        await other.shutdown()
        let fullResults = try await project.searchMessages("Visible")
        XCTAssertEqual(fullResults.first?.kind, .command)
        project.select(.conversation("main"), target: fullResults.first)
        XCTAssertNotNil(project.conversation.historyTarget)
        project.setStreamMode(.forYou)
        XCTAssertNil(project.conversation.historyTarget)
        XCTAssertEqual(project.draft.text, "Keep this draft")
        project.show("worker")
        XCTAssertFalse(project.conversation.forUserOnly)
        try await waitForPage(project)
        XCTAssertEqual(project.conversation.rows.map(\.text), ["Visible worker"])
        XCTAssertTrue(project.pending.isEmpty)
        project.show("main")
        project.setStreamMode(.fullStream)
        project.setStreamMode(.forYou)
        try await waitForPage(project)
        XCTAssertEqual(project.conversation.rows.map(\.text), (2...61).map { "Visible \($0)" })
        let latest = await engine.snapshot()
        XCTAssertFalse(latest.state.conductor.hasUnread)
        await engine.shutdown()
    }

    @MainActor
    private func waitForPage(_ project: ProjectWindow) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while project.conversation.revision == 0 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThan(project.conversation.revision, 0)
        XCTAssertNil(project.error)
    }

    @MainActor
    func testLiveAudienceUpdates() {
        let conversation = Conversation(forUserOnly: true)
        var row = TranscriptItem(agentID: "main", kind: .assistant, text: "internal", streaming: true)
        row.audience = .coordination
        row.sequence = 1
        conversation.receive([row], for: "main")
        XCTAssertTrue(conversation.isEmpty)
        XCTAssertEqual(conversation.revision, 0)
        var report = TranscriptItem(agentID: "main", kind: .report, text: "report")
        report.sequence = 2
        conversation.receive([report], for: "main")
        row.audience = .user
        row.text = "first"
        conversation.receive([row], for: "main")
        XCTAssertEqual(conversation.rows.map(\.text), ["first", "report"])
        row.text = "final"
        row.streaming = false
        conversation.receive([row], for: "main")
        XCTAssertEqual(conversation.rows.map(\.text), ["final", "report"])
        row.audience = .coordination
        conversation.receive([row, .init(agentID: "main", kind: .problem, text: "error")], for: "main")
        XCTAssertEqual(conversation.rows.map(\.text), ["report", "error"])
    }

    @MainActor
    func testNativeWindows() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let location = try makeProject(in: root)
        let tickets = [
            Ticket(id: "export", title: "Export reports", status: .inProgress),
            Ticket(id: "csv", title: "Write CSV encoder", status: .review, parentID: "export", assignee: "w1", labels: ["io"]),
            Ticket(id: "ui", title: "Add a format picker", status: .inProgress, parentID: "export", assignee: "w2"),
            Ticket(id: "tests", title: "Test round trips", parentID: "export", dependencies: ["csv"], labels: ["tests"])
        ]
        try TicketStore(root: location.root).saveBatch(tickets, commit: false)
        try seed(location)
        let engine = try await ProjectEngine.open(location)
        let options = [ModelOption(id: "model", name: "Codex default", efforts: ["low", "medium", "high"],
                                   defaultEffort: "medium", isDefault: true)]
        var mock = ProjectSnapshot(state: await engine.snapshot().state, tickets: tickets,
                                   connection: .ready, account: AccountSummary(plan: "Test"), models: options)
        var side = SideChat(title: "Message in Conductor", context: "**Check** the CSV round trip.", approvalID: nil,
                            model: .init(model: "Codex default"))
        side.messages.append(.init(isUser: true, text: "Why test **quoted fields**?"))
        side.messages.append(.init(isUser: false, text: "A comma inside quotes should stay in the same field. Try `Adam, Jr.` as a name."))
        var busy = SideChat(title: "New side chat", context: "", approvalID: nil, model: .init())
        busy.messages.append(.init(isUser: true, text: "Which edge cases are missing?"))
        busy.error = "All subagents are busy. Try again when a slot opens."
        mock.sideChats = [side, busy]
        let suite = UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let project = ProjectWindow(engine: engine, initial: mock, preferences: preferences)
        let studio = Studio()
        studio.recent = [location.id]
        studio.projects[location.id] = project
        studio.selected = location.id
        project.refreshBranch()
        let path = ProcessInfo.processInfo.environment["CONDUCTOR_CAPTURE_DIR"]
        if let path { try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true) }
        let host = NSHostingView(rootView: StudioView(studio: studio))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1220, height: 790),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.isReleasedWhenClosed = false
        defer { window.close() }
        @MainActor func render(_ name: String, width: Int = 1220, height: Int = 790, dark: Bool = false) async throws {
            host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.appearance = host.appearance
            window.setContentSize(NSSize(width: width, height: height))
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(path == nil ? 80 : 340))
            host.layoutSubtreeIfNeeded()
            let rect = host.bounds
            XCTAssertEqual(rect.width, CGFloat(width), accuracy: 2)
            XCTAssertEqual(rect.height, CGFloat(height), accuracy: 2)
            if let path {
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: rect))
                host.cacheDisplay(in: rect, to: bitmap)
                let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try data.write(to: URL(fileURLWithPath: path).appendingPathComponent(name + ".png"))
            }
        }
        project.show("w2")
        try await render("empty", width: 800, height: 585)
        project.show(Agent.mainID)
        try await waitForPage(project)
        try await render("conversation")
        XCTAssertTrue(project.conversation.rows.contains(where: { $0.kind == .assistant }))
        XCTAssertFalse(project.conversation.rows.contains(where: { $0.kind == .command }))
        project.setStreamMode(.fullStream)
        try await waitForPage(project)
        try await render("full-stream")
        XCTAssertTrue(project.conversation.rows.contains(where: { $0.kind == .command }))
        project.setStreamMode(.forYou)
        try await waitForPage(project)
        project.inspectorVisible = true
        try await render("inspector", dark: true)
        project.inspectorVisible = false
        let question = TranscriptItem(agentID: "main", kind: .user, text: "Get a second opinion on edge cases.")
        var internalMessage = TranscriptItem(agentID: "main", kind: .direct, text: "I’ll run the newline cases before handing off the encoder.")
        internalMessage.linkedAgent = "w1"
        internalMessage.audience = .conductor
        var note = TranscriptItem(agentID: "main", kind: .report, text: "I’m checking the two fixtures that contain line breaks.")
        note.linkedAgent = "c"
        note.producingModel = "gpt-6-luna"
        var answer = TranscriptItem(agentID: "main", kind: .result,
                                    text: "**One case needs a test.** Check that the exporter quotes a field containing a literal newline and preserves the newline when the file is read back.")
        answer.linkedAgent = "helper"
        answer.producingModel = "gpt-6.3-astra"
        project.conversation.receive([question, internalMessage, note, answer], for: "main")
        try await render("reports", width: 1030, height: 700)
        XCTAssertEqual(project.conversation.rows.last?.producingModel, "gpt-6-luna")
        XCTAssertFalse(project.conversation.rows.contains { $0.id == internalMessage.id })
        project.setStreamMode(.fullStream)
        try await render("full-stream-compact", width: 800, height: 580)
        project.conversation.receive([question, internalMessage, note, answer], for: "main")
        try await render("full-reports", width: 1030, height: 700)
        XCTAssertEqual(project.conversation.rows.last?.producingModel, "gpt-6.3-astra")
        project.draft.text = "Main draft"
        project.showSideChat(side.id)
        let input = try XCTUnwrap(project.sideChats.drafts[side.id])
        input.text = "What about newlines?"
        try await render("side-chat")
        XCTAssertEqual(project.unsentDraftCount, 2)
        project.showSideChat(busy.id)
        try await render("side-chat-busy", width: 800, height: 580, dark: true)
        XCTAssertFalse(studio.showingSidebar)
        project.select(.overview)
        project.show(Agent.mainID)
        project.showSideChat(side.id)
        project.toggleSideChats()
        XCTAssertNil(project.activeSideChat)
        XCTAssertTrue(studio.showingSidebar)
        project.toggleSideChats()
        XCTAssertEqual(project.activeSideChat?.messages, side.messages)
        XCTAssertEqual(project.sideChats.drafts[side.id]?.text, "What about newlines?")
        XCTAssertEqual(project.draft.text, "Main draft")
        project.toggleSideChats()
        project.draft.text = String(repeating: "Measure text input in a long multi-line prompt.\n", count: 400)
        try await render("long-draft", width: 800, height: 580)
        project.draft.text = ""
        project.select(.tickets)
        try await render("tickets", width: 924, height: 645)
        project.ticketStatuses = [.review, .todo]
        try await render("filtered-tickets", width: 800, height: 580)
        project.ticketStatuses = []
        try await render("empty-filter", width: 800, height: 580)
        project.ticketStatuses = Set(TicketStatus.allCases)
        project.select(.board)
        try await render("board", width: 880, height: 580, dark: true)
        project.select(.overview)
        try await render("overview", width: 1000, height: 690)
        var reviewing = mock
        let request = try XCTUnwrap(Approval(id: .int(7), method: Approval.Kind.command.rawValue,
                                             params: ["command": "swift test --filter CSVTests"]))
        reviewing.approvals = [PendingApproval(agentID: "main", request: request)]
        reviewing.state.agents["main"]?.run = Run(message: .init("Internal coordination", origin: .conductor))
        let pending = ProjectWindow(engine: engine, initial: reviewing, preferences: preferences)
        studio.projects[location.id] = pending
        pending.setStreamMode(.forYou)
        try await render("for-you-approval", width: 800, height: 580)
        XCTAssertEqual(pending.pending.first?.id, request.id)
        XCTAssertNil(pending.visibleConductor.run)
        XCTAssertNotNil(pending.agent.run)
        let settings = NSHostingView(rootView: SettingsSheet(project: project, page: .prompts))
        window.contentView = settings
        window.setContentSize(settings.fittingSize)
        try await Task.sleep(for: .milliseconds(path == nil ? 50 : 220))
        settings.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(settings.bounds.width, 752)
        XCTAssertLessThanOrEqual(settings.bounds.height, 564)
        if let path {
            let bitmap = try XCTUnwrap(settings.bitmapImageRepForCachingDisplay(in: settings.bounds))
            settings.cacheDisplay(in: settings.bounds, to: bitmap)
            let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try data.write(to: URL(fileURLWithPath: path).appendingPathComponent("prompts.png"))
        }
        await engine.shutdown()
    }

    private func seed(_ location: ProjectLocation) throws {
        let journal = try ProjectJournal(storage: location.storage)
        var state = ProjectState()
        state.agents["c"] = Agent(id: "c", name: "Quality review", path: "/main/quality", role: .coordinator, parentID: "main")
        state.agents["helper"] = Agent(id: "helper", name: "CSV edge cases", path: "/main/checks", role: .subagent,
                                       parentID: "main", retired: true)
        for index in 1...2 {
            let name = index == 1 ? "Export engine" : "Report options"
            let tree = Workspace(id: "wt\(index)", name: name,
                                 git: GitWorkspace(path: location.root, branch: "conductor/export-\(index)", base: "abc123", clonedFiles: 6))
            state.workspaces.append(tree)
            let worker = Agent(id: "w\(index)", name: index == 1 ? "CSV encoder" : "Format picker",
                               path: "/main/wt\(index)/worker", role: .worker, parentID: "main", workspaceID: tree.id)
            state.agents[worker.id] = worker
        }
        try journal.save(state)
        _ = try journal.post(.init(sender: "/main", tags: ["release"], text: "Please post test results here."))
        _ = try journal.post(.init(sender: "/main/wt1/worker", recipient: "/main", tags: ["csv", "tests"], text: "All six fixtures round-trip."))
        try journal.put(.init(agentID: "main", kind: .user, text: "Add a CSV export option and explain how we'll verify it."))
        try journal.put(.init(agentID: "main", kind: .update, text: "I’ll split the encoder and the format picker into separate worktrees."))
        var link = TranscriptItem(agentID: "main", kind: .notice, text: "Dispatched CSV encoder")
        link.linkedAgent = "w1"
        try journal.put(link)
        try journal.put(.init(agentID: "main", kind: .command, text: "git diff --stat", detail: "Sources/CSV.swift | 10 ++"))
        let answer = """
        **The encoder is ready for review.** The format picker is in progress.

        | Case | Rows | Result |
        | --- | --- | --- |
        | Blank fields | 120 | Passed |
        | Quoted values | 95 | Passed |

        The round-trip check compares the original values to the parsed CSV fields. With \\(n\\) rows and \\(k\\) fields, this takes $O(nk)$ time.

        ```swift
        let encoded = CSV.encode(rows)
        XCTAssertEqual(try CSV.decode(encoded), rows)
        ```

        I'll check the picker against the same fixtures once the branch is ready.
        """
        try journal.put(.init(agentID: "main", kind: .assistant, text: answer))
    }
}

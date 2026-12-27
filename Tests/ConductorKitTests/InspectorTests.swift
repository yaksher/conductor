import AppKit
import SwiftUI
import XCTest
@testable import ConductorCore
@testable import ConductorKit

final class InspectorTests: XCTestCase {
    private func fixture() -> ProjectSnapshot {
        var state = ProjectState()
        let release = Ticket(id: "release", title: "Prepare the next release", status: .inProgress, assignee: "lead")
        let build = Ticket(id: "build", title: "Build the app", status: .inProgress, assignee: "builder")
        let later = Ticket(id: "later", title: "Publish release notes", assignee: "builder")
        var lead = Agent(id: "lead", name: "Release coordinator", path: "/main/lead", role: .coordinator, parentID: "main")
        let plan = DispatchMessage("Prepare release", origin: .assignment, from: "main", ticketID: release.id)
        lead.assignment = ActiveAssignment(plan)
        lead.automaticPause = .waiting
        var worker = Agent(id: "builder", name: "Build and packaging", path: "/main/builder", role: .worker,
                           parentID: "main")
        var task = DispatchMessage("Build a universal app", origin: .assignment, from: lead.id, ticketID: build.id)
        task.parentAssignmentID = plan.id
        worker.assignment = ActiveAssignment(task)
        worker.run = Run(message: task, turnID: "turn")
        worker.queue = [DispatchMessage("Write release notes", origin: .assignment, from: lead.id, ticketID: later.id)]
        var helper = Agent(id: "helper", name: "Reviewer", path: "/main/builder/helper", role: .subagent,
                           parentID: worker.id)
        var check = DispatchMessage("Check app signatures", origin: .assignment, from: worker.id)
        check.parentAssignmentID = task.id
        helper.queue = [check]
        for agent in [lead, worker, helper] { state.agents[agent.id] = agent }
        return ProjectSnapshot(state: state, tickets: [release, build, later])
    }

    func testDispatchLineageAndQueuedWorkAreTicketSpecific() {
        let snapshot = fixture()
        let index = TicketAgents(snapshot)
        let release = index[snapshot.tickets[0]]
        XCTAssertEqual(release.map(\.id), ["lead", "builder", "helper"])
        XCTAssertEqual(release.map(\.activity), ["Waiting", "Working", "Queued"])
        XCTAssertEqual(release.map(\.detail), ["Waiting for results", "Build a universal app", "Check app signatures"])
        XCTAssertEqual(index[snapshot.tickets[1]].map(\.id), ["builder", "helper"])
        let later = index[snapshot.tickets[2]]
        XCTAssertEqual(later.map(\.id), ["builder"])
        XCTAssertEqual(later.first?.activity, "Queued")
        XCTAssertEqual(later.first?.detail, "Write release notes")
        let previous = Ticket(title: "Earlier work", status: .done, assignee: "builder")
        XCTAssertEqual(index[previous].first?.activity, "Assigned")
    }

    func testContinuationApprovalAndUnrelatedChild() throws {
        var snapshot = fixture()
        let request = try XCTUnwrap(Approval(id: .int(1), method: Approval.Kind.command.rawValue, params: .null))
        snapshot.approvals = [PendingApproval(agentID: "builder", request: request)]
        let result = DispatchMessage("A result", origin: .result, from: "helper")
        snapshot.state.agents["builder"]?.run = Run(message: result, turnID: "next")
        snapshot.state.agents["helper"]?.queue[0].parentAssignmentID = "obsolete"
        let index = TicketAgents(snapshot)
        let build = index[snapshot.tickets[1]]
        XCTAssertEqual(build.map(\.id), ["builder"])
        XCTAssertEqual(build.first?.activity, "Needs input")
        XCTAssertEqual(index[snapshot.tickets[2]].first?.activity, "Queued")
        XCTAssertTrue(index[Ticket(title: "Missing", assignee: "missing")].isEmpty)
    }

    func testRemoteOwnerReplacesOnlyInactiveLocalMembership() throws {
        var snapshot = fixture()
        var remote = try XCTUnwrap(snapshot.state.agents["builder"])
        remote.name = "Other builder"
        snapshot.multiplayer.agents = [MultiplayerAgent(remote, machine: "other", workspace: nil)]
        snapshot.multiplayer.peers = [.init(id: "other", name: "Studio Mac", connected: true, capacity: 2, active: 1)]
        let build = snapshot.tickets[1]
        XCTAssertNil(TicketAgents(snapshot)[build].first?.remote)
        snapshot.state.agents["builder"]?.multiplayerSession = "inactive"
        let index = TicketAgents(snapshot)
        XCTAssertEqual(index[snapshot.tickets[0]].map(\.id), ["lead"])
        XCTAssertEqual(index[build].map(\.id), ["builder"])
        let link = try XCTUnwrap(index[build].first)
        XCTAssertEqual(link.agent.name, "Other builder")
        XCTAssertEqual(link.activity, "Working")
        XCTAssertEqual(link.detail, remote.role.title + " · Studio Mac")
        XCTAssertNil(link.prompt)
        snapshot.multiplayer.peers[0].connected = false
        XCTAssertEqual(TicketAgents(snapshot)[build].first?.activity, "Disconnected")
        snapshot.multiplayer.agents = []
        XCTAssertTrue(TicketAgents(snapshot)[build].isEmpty)
    }

    func testArtifactSummaryKeepsNewestUnpinnedItemsAndBoundsBothLists() throws {
        let all = try (0..<30).map {
            try XCTUnwrap(ProjectArtifact(selectedFile: URL(fileURLWithPath: "/tmp/image-\($0).png")))
        }
        let pins = Array(all.prefix(8))
        let compact = ArtifactSections(pins: pins, recents: all, hasEarlier: false, expanded: false)
        XCTAssertEqual(compact.pins, Array(pins.prefix(2)))
        XCTAssertEqual(compact.recent, Array(all[8..<11]))
        XCTAssertTrue(compact.hasMore)
        let full = ArtifactSections(pins: pins, recents: all, hasEarlier: false, expanded: true)
        XCTAssertEqual(full.pins + full.recent, all)
        XCTAssertTrue(ArtifactSections(pins: [], recents: [], hasEarlier: true, expanded: false).hasMore)
    }

    func testPinUsesNewestChatSourceWithoutRepeatingFile() throws {
        let root = URL(fileURLWithPath: "/tmp/checkout", isDirectory: true)
        let app = root.appendingPathComponent("Example.app", isDirectory: true)
        let manual = try XCTUnwrap(ProjectArtifact(selectedFile: app))
        var row = TranscriptItem(agentID: Agent.mainID, kind: .assistant, text: "")
        row.files = [app]
        row.sequence = 7
        let recent = ProjectArtifact.extract(from: row, state: ProjectState(), location: ProjectLocation(root: root))
        let sections = ArtifactSections(pins: [manual], recents: recent, hasEarlier: false, expanded: false)
        XCTAssertEqual(sections.pins.first?.messageID, row.id)
        XCTAssertTrue(sections.recent.isEmpty)
        XCTAssertFalse(sections.hasMore)
    }

    @MainActor
    func testNarrowInspector() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let location = ProjectLocation(root: root.appendingPathComponent("Example", isDirectory: true),
                                       storage: root.appendingPathComponent("state", isDirectory: true))
        try FileManager.default.createDirectory(at: location.root, withIntermediateDirectories: true)
        let git = try GitCommand(root: location.root)
        try git.run(["init", "--template=", "-b", "main"])
        try git.run(["-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                     "commit", "--no-gpg-sign", "--allow-empty", "-m", "Fixture"])
        let engine = try await ProjectEngine.open(location)
        var snapshot = fixture()
        let remote = Agent(id: "peer-builder", name: "Release builder", path: "/main/remote", role: .worker)
        snapshot.multiplayer.agents = [MultiplayerAgent(remote, machine: "other", workspace: nil)]
        snapshot.multiplayer.peers = [.init(id: "other", name: "Studio Mac", connected: true, capacity: 2, active: 1)]
        snapshot.tickets[2].assignee = remote.id
        let project = ProjectWindow(engine: engine, initial: snapshot)
        let app = location.root.appendingPathComponent("Example.app", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: false)
        project.pinFile(app)
        for (offset, name) in ["Draft.txt", "Report.pdf", "Overview.html", "A long name for this release.txt"].enumerated() {
            let file = location.root.appendingPathComponent(name)
            try Data("Example".utf8).write(to: file)
            var item = TranscriptItem(agentID: "builder", kind: .assistant, text: "")
            item.sequence = Int64(offset + 1)
            item.files = [file]
            project.artifacts.receive([item], state: project.state)
        }
        project.pin(try XCTUnwrap(project.artifacts.recents.last))
        XCTAssertEqual(project.artifacts.pins.count, 2)
        let host = NSHostingView(rootView: Inspector(project: project))
        let rect = NSRect(x: 0, y: 0, width: 283, height: 680)
        let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.isReleasedWhenClosed = false
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.bounds.size, rect.size)
        if let path = ProcessInfo.processInfo.environment["CONDUCTOR_CAPTURE_DIR"] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: rect))
            host.cacheDisplay(in: rect, to: bitmap)
            let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try data.write(to: URL(fileURLWithPath: path).appendingPathComponent("narrow-inspector.png"))
        }
        let links = TicketAgents(snapshot)
        let local = try XCTUnwrap(links[snapshot.tickets[1]].first)
        local.open(in: project)
        XCTAssertEqual(project.selectedID, "builder")
        let other = try XCTUnwrap(links[snapshot.tickets[2]].first)
        other.open(in: project)
        guard case .multiplayer? = project.sheet else { return XCTFail("Expected Multiplayer") }
        XCTAssertEqual(project.selectedID, "builder")
        project.sheet = nil
        let artifact = try XCTUnwrap(project.artifacts.recents.last)
        project.unpin(artifact)
        XCTAssertFalse(project.isPinned(artifact))
        project.showSource(artifact)
        XCTAssertEqual(project.conversation.historyTarget, artifact.messageID)
        snapshot.state.agents["builder"]?.multiplayerSession = "inactive"
        let inactive = ProjectWindow(engine: engine, initial: snapshot)
        inactive.showSource(artifact)
        XCTAssertNotNil(inactive.error)
        XCTAssertNotEqual(inactive.selectedID, "builder")
        await engine.shutdown()
    }
}

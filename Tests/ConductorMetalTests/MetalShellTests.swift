import MetalKit
import XCTest
@testable import ConductorCore
@testable import ConductorMetal

final class MetalShellTests: XCTestCase {
    @MainActor private func fixture() throws -> Desktop {
        _ = NSApplication.shared
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let desktop = Desktop()
        let view = Surface(canvas: try Canvas(device))
        desktop.view = view
        view.projectName = "Test checkout"
        view.live = true
        view.snapshot.connection = .ready
        view.snapshot.state.agents[Agent.mainID]?.hasUnread = true
        view.snapshot.state.widgets = [.init(id: "test", revision: UUID(), name: "Test", icon: "folder", script: "")]
        view.threads = [view.current]
        view.input.string = "Keep this draft"
        return desktop
    }

    @MainActor private func render(_ view: Surface, width: Int) throws {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width,
                                                                   height: 720, mipmapped: false)
        descriptor.usage = .renderTarget
        let texture = try XCTUnwrap(view.canvas.device.makeTexture(descriptor: descriptor))
        let command = try XCTUnwrap(view.canvas.render(texture, scale: 1) { view.paint() })
        command.waitUntilCompleted()
        XCTAssertNil(command.error)
        view.layoutEditor()
    }

    @MainActor func testEditableComposerResizesAndSurvivesOverlay() async throws {
        let desktop = try fixture()
        let view = try XCTUnwrap(desktop.view)
        view.snapshot.state.widgets = []
        view.input.string = ""
        try render(view, width: 1440)
        XCTAssertEqual(view.scroll.frame.width, 704 - 34)
        XCTAssertFalse(view.scroll.isHidden)
        XCTAssertEqual(view.hits.filter { if case .chat(.starter) = $0.1 { return true }; return false }.count, 3)
        XCTAssertFalse(view.hits.contains { if case .send = $0.1 { return true }; return false })

        view.input.string = "Single line"
        try render(view, width: 1440)
        XCTAssertEqual(view.scroll.frame.height, 45)
        XCTAssertTrue(view.hits.contains { if case .send = $0.1 { return true }; return false })

        var submissions = [Bool]()
        view.send = { submissions.append($0) }
        for modifiers in [NSEvent.ModifierFlags(), .command] {
            let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                timestamp: 0, windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                isARepeat: false, keyCode: 36))
            view.input.keyDown(with: key)
        }
        XCTAssertEqual(submissions, [true, false])

        view.items.reset([TranscriptItem(agentID: Agent.mainID, kind: .assistant, text: "Reply")])
        let draft = "One\nTwo\nThree\nFour\nFive\nThanks!"
        view.input.string = draft
        try render(view, width: 1440)
        XCTAssertEqual(view.scroll.frame.width, 770 - 34)
        XCTAssertGreaterThan(view.scroll.frame.height, 100)
        try render(view, width: 650)
        XCTAssertTrue(view.scroll.isHidden)
        view.inspectorVisible = false
        try render(view, width: 650)
        XCTAssertFalse(view.scroll.isHidden)
        XCTAssertEqual(view.input.string, draft)
        XCTAssertEqual(view.scroll.frame, view.inputRect)
        XCTAssertTrue(view.chatFrame.contains(view.scroll.frame))
        view.input.string = String(repeating: "Line\n", count: 40)
        try render(view, width: 650)
        XCTAssertEqual(view.scroll.frame.height, 200)
        view.input.string = ""
        try render(view, width: 650)
        XCTAssertEqual(view.scroll.frame.height, 45)
    }

    @MainActor func testInspectorBreakpointAndWidgetGeometry() async throws {
        let desktop = try fixture()
        let view = try XCTUnwrap(desktop.view)
        try render(view, width: 1034)
        XCTAssertEqual(view.sideWidth, 244)
        XCTAssertEqual(view.inspectorFrame, CGRect(x: 750, y: 49, width: 284, height: 671))
        XCTAssertEqual(view.rail.frame.maxX, view.inspectorFrame.minX)
        XCTAssertEqual(view.rail.mode, .closed)
        XCTAssertEqual(view.rail.divider.minY, 49)
        XCTAssertTrue(view.showEditor)
        XCTAssertTrue(view.canMarkRead)

        try render(view, width: 1033)
        XCTAssertTrue(view.inspectorOverlay)
        XCTAssertEqual(view.inspectorFrame.width, 285)
        XCTAssertEqual(view.rail.frame.maxX, 1033)
        XCTAssertFalse(view.showEditor)
        XCTAssertFalse(view.canMarkRead)
        let covered = CGPoint(x: view.rail.frame.midX, y: 120)
        let index = try XCTUnwrap(view.target(covered))
        if case .widget = view.hits[index].1 { XCTFail("Widget accepted a click through the overlay") }

        view.inspectorVisible = false
        view.sidebarWidth = 355
        try render(view, width: 650)
        XCTAssertEqual(view.sideWidth, 221)
        XCTAssertTrue(view.inspectorFrame.isEmpty)
        XCTAssertTrue(view.showEditor)
        XCTAssertEqual(view.input.string, "Keep this draft")
    }

    @MainActor func testPageRoundTripPreservesThread() async throws {
        let desktop = try fixture()
        let view = try XCTUnwrap(desktop.view)
        view.files = [URL(fileURLWithPath: "/tmp/test-attachment")]
        view.items.reset([TranscriptItem(agentID: Agent.mainID, kind: .user, text: "Original")])
        view.inspectorScroll = 17
        for page in [MetalPage.overview, .tickets, .board] {
            desktop.showPage(page)
            try render(view, width: 1160)
            XCTAssertFalse(view.canMarkRead)
            XCTAssertFalse(view.editable)
            XCTAssertFalse(view.showEditor)
            XCTAssertTrue(view.inspectorFrame.isEmpty)
            XCTAssertTrue(view.rail.frame.isEmpty)
            XCTAssertTrue(view.chatFrame.isEmpty)
            XCTAssertTrue(view.inspectorVisible)
            XCTAssertEqual(view.inspectorScroll, 17)
            XCTAssertFalse(view.hits.contains { _, action in
                switch action {
                case .stream, .send, .attach, .inspector, .widget: return true
                default: return false
                }
            })
        }
        desktop.showPage(.thread)
        try render(view, width: 1160)
        XCTAssertTrue(view.showEditor)
        XCTAssertTrue(view.canMarkRead)
        XCTAssertFalse(view.inspectorFrame.isEmpty)
        XCTAssertFalse(view.rail.frame.isEmpty)
        XCTAssertEqual(view.items.items.first?.text, "Original")
        XCTAssertEqual(view.input.string, "Keep this draft")
        XCTAssertEqual(view.files.first?.lastPathComponent, "test-attachment")
        XCTAssertNil(view.pages.boardField.superview)
        XCTAssertNil(view.pages.ticketsField.superview)
    }

    @MainActor func testReadingPositionSurvivesOverview() async throws {
        let desktop = try fixture()
        let view = try XCTUnwrap(desktop.view)
        view.items.reset((0..<80).map {
            TranscriptItem(agentID: Agent.mainID, kind: .user, text: "Message \($0)")
        })
        try render(view, width: 1160)
        view.items.scroll(400)
        try render(view, width: 1160)
        func visibleRows() -> [String] {
            view.hits.compactMap { _, action in
                if case .message(let item) = action { return item.id }
                return nil
            }
        }
        let rows = visibleRows()
        XCTAssertFalse(rows.isEmpty)
        XCTAssertFalse(view.canMarkRead)
        desktop.showPage(.overview)
        try render(view, width: 1160)
        desktop.showPage(.thread)
        try render(view, width: 1160)
        XCTAssertEqual(visibleRows(), rows)
        XCTAssertFalse(view.canMarkRead)
    }

    func testHistoryBoardUsesCurrentSession() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let location = ProjectLocation(root: folder, storage: folder.appendingPathComponent("state"))
        let writer = try ProjectJournal(storage: location.storage)
        try writer.save(ProjectState())
        _ = try writer.post(BoardPost(sender: "main", text: "Visible"))
        _ = try writer.post(BoardPost(sender: "main", text: "Another session"), session: "other")
        let reader = try HistoryReader(location)
        let posts = try await reader.posts(before: .max, limit: 10, query: "")
        XCTAssertEqual(posts.map(\.text), ["Visible"])
    }
}

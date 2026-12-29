import MetalKit
import XCTest
@testable import ConductorCore
@testable import ConductorMetal

final class MetalShellPortTests: XCTestCase {
    @MainActor private func shell() throws -> Desktop {
        _ = NSApplication.shared
        guard let gpu = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let desktop = Desktop()
        desktop.view = Surface(canvas: try Canvas(gpu))
        desktop.view.projectName = "Offline"
        let location = ProjectLocation(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let (events, writer) = AsyncStream<ProjectEvent>.makeStream()
        let client = ProjectClient(location: location, initialSnapshot: .init(), events: events, stop: { writer.finish() }) { _ in
            XCTFail("Unexpected request from offline shell")
            return .ok
        }
        desktop.session = Session(desktop, client: client)
        return desktop
    }

    @MainActor func testParkedDraftIncludesReplyAndDelayedFile() async throws {
        let desktop = try shell()
        let view = try XCTUnwrap(desktop.view)
        let project = try XCTUnwrap(desktop.location)
        let file = project.root.appendingPathComponent("attachment.txt")
        let reply = ReplyReference(.init(agentID: Agent.mainID, kind: .user, text: "Question"), in: .main)
        view.input.string = "Answer"
        view.chatState.reply = reply
        desktop.saveDraft()
        view.selected = "next"
        desktop.restoreDraft()
        XCTAssertNil(view.chatState.reply)
        XCTAssertEqual(view.input.string, "")
        for _ in 0..<2 { desktop.addImportedFile(file, project: project.id, agent: Agent.mainID) }
        XCTAssertTrue(view.files.isEmpty)
        view.selected = Agent.mainID
        desktop.restoreDraft()
        XCTAssertEqual(desktop.unsavedCount, 1)
        XCTAssertEqual(view.input.string, "Answer")
        XCTAssertEqual(view.chatState.reply, reply)
        XCTAssertEqual(view.files, [file])
        await desktop.shutDownProject()
    }

    @MainActor func testJoiningAndRetiredMembershipBlockSubmission() async throws {
        let desktop = try shell()
        let view = try XCTUnwrap(desktop.view)
        XCTAssertTrue(view.editable)
        view.snapshot.multiplayer.mode = .joining
        XCTAssertFalse(view.editable)
        view.snapshot.multiplayer.mode = .joined
        view.snapshot.multiplayer.isRemote = true
        XCTAssertFalse(view.editable)
        var former = Agent(id: "former", name: "Former", path: "/former", role: .worker)
        former.multiplayerSession = "previous"
        view.snapshot.state.agents[former.id] = former
        view.selected = former.id
        XCTAssertFalse(view.editable)
        view.input.string = "Keep this"
        desktop.submit(steer: false)
        XCTAssertEqual(view.input.string, "Keep this")
        await desktop.shutDownProject()
    }

    func testPositionKeysSeparateScopesProjectsThreadsAndStreams() {
        func key(_ project: String, _ scope: String, _ agent: String, _ filtered: Bool = true) -> String {
            MetalShellPosition.key(project: project, scope: scope, agent: agent, filtered: filtered)
        }
        let keys = [key("P", "", "main"), key("P", "", "main", false), key("P", "", "other"),
                    key("P", "a:b", "main"), key("P:a", "b", "main"), key("Q", "", "main")]
        XCTAssertEqual(Set(keys).count, keys.count)
    }

    @MainActor func testLayoutKeepsHeaderActionsDisjointAndInspectorVisibleByDefault() async throws {
        let desktop = try shell()
        let view = try XCTUnwrap(desktop.view)
        view.live = true
        for width in [650, 780, 940, 1160, 1650] {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: 650, mipmapped: false)
            desc.usage = [.renderTarget, .shaderRead]
            let texture = try XCTUnwrap(view.canvas.device.makeTexture(descriptor: desc))
            let command = try XCTUnwrap(view.canvas.render(texture, scale: 1) { view.paint() })
            await command.completed()
            XCTAssertNil(command.error)
            XCTAssertFalse(view.inspectorFrame.isEmpty)
            XCTAssertFalse(view.usageState.anchor.isEmpty)
            let hits = view.hits.map(\.0).filter { $0.minY < 45 && $0.minX >= view.sideWidth }
            for (i, left) in hits.enumerated() {
                for right in hits.dropFirst(i+1) {
                    XCTAssertTrue(left.intersection(right).isEmpty, "width \(width): \(left) conflicts with \(right)")
                }
            }
        }
        await desktop.shutDownProject()
    }
}

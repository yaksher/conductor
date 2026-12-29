import MetalKit
import XCTest
@testable import ConductorCore
@testable import ConductorMetal

final class MetalComposerPortTests: XCTestCase {
    func testTokenAndRanking() {
        let source: NSString = "🙂 (@file"
        XCTAssertEqual(MetalMention.token(in: source, selection: NSRange(location:source.length,length:0)),
                       NSRange(location:4,length:5))
        XCTAssertNil(MetalMention.token(in:"me@example",selection:NSRange(location:10,length:0)))
        XCTAssertNil(MetalMention.token(in:source,selection:NSRange(location:6,length:2)))
        let path = MetalMention(title:"Other",reference:"files/other",icon:"doc")
        let exact = MetalMention(title:"File",reference:"My File",icon:"doc")
        let prefix = MetalMention(title:"Files",reference:"Files/",icon:"folder")
        XCTAssertEqual(MetalMention.matches([path,prefix,exact],query:"file"),[exact,prefix,path])
        XCTAssertEqual(exact.insertion,"@\"My File\" ")
    }

    @MainActor private func fixture() throws -> Surface {
        _ = NSApplication.shared
        guard let gpu = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let view = Surface(canvas:try Canvas(gpu))
        view.projectName = "Composer fixture"
        view.live = true
        view.snapshot.connection = .ready
        return view
    }

    @MainActor func testPickerRespectsGitIgnoreAndStaleSelection() async throws {
        let view = try fixture()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let git = Process()
        git.executableURL = URL(fileURLWithPath:"/usr/bin/git")
        git.arguments = ["init","-q",root.path]
        try git.run()
        git.waitUntilExit()
        XCTAssertEqual(git.terminationStatus,0)
        try "MyIgnored".write(to:root.appendingPathComponent(".gitignore"),atomically:true,encoding:.utf8)
        for name in ["My File.swift","MyIgnored"] { try Data().write(to:root.appendingPathComponent(name)) }
        view.pages.root = root
        let editor = Input(frame:.zero)
        editor.string = "See @My now"
        editor.setSelectedRange(NSRange(location:7,length:0))
        let picker = MetalMentionPicker()
        view.updateMentions(picker,editor:editor,agentID:Agent.mainID)
        for _ in 0..<200 where picker.loading { try await Task.sleep(for:.milliseconds(10)) }
        XCTAssertEqual(picker.rows.map(\.title),["My File.swift"])
        editor.setSelectedRange(NSRange(location:0,length:0))
        XCTAssertFalse(picker.isCurrent(in:editor))
        editor.setSelectedRange(NSRange(location:7,length:0))
        XCTAssertTrue(picker.handle(48))
        XCTAssertEqual(editor.string,"See @\"My File.swift\" now")
        XCTAssertNil(picker.query)
    }

    @MainActor func testReplyDoesNotOverwriteDraftOrFiles() async throws {
        let desktop = Desktop()
        let view = try fixture()
        desktop.view = view
        desktop.window = NSWindow(contentRect: NSRect(x:0,y:0,width:600,height:400),
                                  styleMask:.borderless,backing:.buffered,defer:false)
        desktop.window.isReleasedWhenClosed = false
        defer { desktop.window.close() }
        let file = FileManager.default.temporaryDirectory
        XCTAssertTrue(view.receiveAttachments([file,file]))
        _ = try XCTUnwrap(view.files.first)
        XCTAssertEqual(view.files.count,1)
        let files = view.files
        view.input.string = "My **draft**"
        let selection = NSRange(location:5,length:5)
        view.input.setSelectedRange(selection)
        MetalComposerMarkdown.refresh(view.input)
        XCTAssertEqual(view.input.selectedRange(),selection)
        let row = TranscriptItem(agentID:Agent.mainID,kind:.user,text:"Original")
        desktop.handleChat(.reply(row))
        XCTAssertEqual(view.chatState.reply?.itemID,row.id)
        desktop.handleChat(.cancelReply)
        XCTAssertNil(view.chatState.reply)
        XCTAssertEqual(view.input.string,"My **draft**")
        XCTAssertEqual(view.files,files)
        desktop.handleChat(.remove(files[0]))
        XCTAssertTrue(view.files.isEmpty)
    }

    @MainActor func testThreadControlsRouteReviewResumeAndQueue() async throws {
        let view = try fixture()
        let agent = Agent.mainID
        let request = try XCTUnwrap(Approval(id:7, method:Approval.Kind.command.rawValue, params:["command":"pwd"]))
        let pending = PendingApproval(agentID:agent, request:request)
        view.snapshot.approvals = [PendingApproval(agentID:"other", request:request),pending]
        view.snapshot.state.agents[agent]?.failure = "Interrupted"
        let item = DispatchMessage("Next task",origin:.user)
        view.snapshot.state.agents[agent]?.queue = [item]
        view.chatState.expanded = agent
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.bgra8Unorm,width:820,height:650,mipmapped:false)
        descriptor.usage = .renderTarget
        let texture = try XCTUnwrap(view.canvas.device.makeTexture(descriptor:descriptor))
        let command = try XCTUnwrap(view.canvas.render(texture,scale:1) {
            view.drawChat(Rect(x:0,y:0,width:820,height:650))
        })
        await command.completed()
        XCTAssertNil(command.error)
        let reviews = view.hits.compactMap { hit -> UUID? in
            if case .chat(.review(let approval)) = hit.1 { return approval.lifetimeID }
            return nil
        }
        XCTAssertEqual(reviews,[pending.lifetimeID])
        XCTAssertTrue(view.hits.contains { if case .chat(.resume) = $0.1 { return true }; return false })
        XCTAssertTrue(view.hits.contains { if case .chat(.editQueued(let id)) = $0.1 { return id == item.id }; return false })
        XCTAssertTrue(view.hits.contains { if case .chat(.removeQueued(let id)) = $0.1 { return id == item.id }; return false })
    }

    @MainActor func testDelayedImageImportRespectsScopeAndThread() async throws {
        let desktop = Desktop()
        let view = try fixture()
        desktop.view = view
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let location = ProjectLocation(root: root, storage: root)
        let client = ProjectClient(location: location, initialSnapshot: view.snapshot,
                                   events: AsyncStream { $0.finish() }) { _ in
            XCTFail("Unexpected request from offline composer")
            return .ok
        }
        desktop.session = Session(desktop, client: client)
        let agent = view.selected
        let image = root.appendingPathComponent("fixture.png")
        for scenario in ["thread", "scope", "error"] {
            let (started, start) = AsyncStream<Void>.makeStream()
            let (gate, release) = AsyncStream<Void>.makeStream()
            let state = view.chatState
            let task = desktop.importComposerImage(in: location) { _ in
                start.finish()
                for await _ in gate {}
                if scenario == "error" { throw InspectorMedia.Failure.unsupported }
                return image
            }
            for await _ in started {}
            XCTAssertTrue(state.pendingAttachments)
            if scenario == "thread" {
                desktop.saveDraft()
                view.selected = "other"
                desktop.restoreDraft()
            } else {
                let previous = view.snapshot
                view.snapshot.multiplayer.mode = scenario == "scope" ? .joining : .solo
                desktop.scopeChanged(from: previous)
                XCTAssertEqual(view.selected, agent)
                XCTAssertFalse(view.chatState === state)
            }
            view.status = "Current scope"
            release.finish()
            await task.value
            XCTAssertEqual(state.imports[agent], 0)
            XCTAssertEqual(view.status, "Current scope")
            XCTAssertTrue(view.files.isEmpty)
            if scenario == "thread" {
                view.selected = agent
                desktop.restoreDraft()
                XCTAssertEqual(view.files, [image])
                view.files = []
            }
        }
        await desktop.shutDownProject()
    }
}

import AppKit
import SwiftUI
import XCTest
@testable import ConductorCore
@testable import ConductorKit

final class MacImageDeliveryTests: XCTestCase {
    @MainActor
    func testImageOnlySubmissionReachesProviderInput() async throws {
        let fixture = try await MacImageFixture.make()
        addTeardownBlock {
            await fixture.project.engine.shutdown()
            await fixture.cleanUp()
        }
        let project = fixture.project
        let image = try fixture.image(named: "Only image.png")
        let source = TranscriptItem(agentID: "main", kind: .assistant, text: "Show me the screenshot")
        await project.engine.record(source)
        project.reply(to: source)
        let side = SideChat(title: "Side", context: "", approvalID: nil, model: .init())
        project.sideChats.show(side.id)
        let sideDraft = try XCTUnwrap(project.sideChats.drafts[side.id])
        sideDraft.text = "Separate question"
        let host = fixture.host(Composer(project: project))
        XCTAssertTrue(project.draft.addAttachments([image]))
        await Task.yield()
        host.layoutSubtreeIfNeeded()
        try XCTUnwrap(fixture.editor(in: host)?.submit)(false)
        try await fixture.waitForQueuedMessage()
        try await fixture.assertDelivery(text: "", files: [image])
        let queued = await project.engine.snapshot().state.conductor.queue.last
        XCTAssertEqual(queued?.reply?.itemID, source.id)
        XCTAssertNil(project.draft.reply)
        XCTAssertFalse(project.draft.canSend)
        XCTAssertEqual(sideDraft.text, "Separate question")
        XCTAssertTrue(sideDraft.files.isEmpty)
    }

    @MainActor
    func testFailedImageSubmissionRestoresOnlyItsOwnDraft() async throws {
        let fixture = try await MacImageFixture.make()
        addTeardownBlock {
            await fixture.project.engine.shutdown()
            await fixture.cleanUp()
        }
        let project = fixture.project
        let draft = project.draft
        let image = try fixture.image(named: "Retry.png")
        let source = TranscriptItem(agentID: "main", kind: .assistant, text: "Show me the screenshot")
        await project.engine.record(source)
        project.reply(to: source)
        let oversized = String(repeating: "x", count: 512 * 1024 + 1)
        draft.text = oversized
        XCTAssertTrue(draft.addAttachments([image]))

        project.submit(steer: false)
        XCTAssertFalse(draft.canSend)
        draft.text = "Typed while sending"
        let side = SideChat(title: "Side", context: "", approvalID: nil, model: .init())
        project.sideChats.show(side.id)
        let sideDraft = try XCTUnwrap(project.sideChats.drafts[side.id])
        sideDraft.text = "Separate question"

        try await fixture.wait { project.error != nil }
        XCTAssertEqual(project.error, "Attach larger inputs as files.")
        XCTAssertEqual(draft.text, oversized + "Typed while sending")
        XCTAssertEqual(draft.files, [image])
        XCTAssertEqual(draft.reply?.itemID, source.id)
        XCTAssertNil(sideDraft.reply)
        XCTAssertEqual(sideDraft.text, "Separate question")
        XCTAssertTrue(sideDraft.files.isEmpty)
        let snapshot = await project.engine.snapshot()
        let history = try await project.engine.history(Agent.mainID)
        XCTAssertTrue(snapshot.state.conductor.queue.isEmpty)
        XCTAssertFalse(history.contains(where: { $0.kind == .user }))
    }
}

@MainActor
struct MacImageFixture {
    let root: URL
    let window: NSWindow
    let project: ProjectWindow

    static func make() async throws -> Self {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        do {
            let git = try GitCommand(root: root)
            try git.run(["init", "--template=", "-b", "main"])
            try git.run(["-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                         "commit", "--no-gpg-sign", "--allow-empty", "-m", "Fixture"])
            let storage = root.appendingPathComponent("state", isDirectory: true)
            let engine = try await ProjectEngine.open(ProjectLocation(root: root, storage: storage))
            // The view can enqueue sends while the unconnected engine never starts inference.
            var snapshot = await engine.snapshot()
            snapshot.connection = .ready
            let project = ProjectWindow(engine: engine, initial: snapshot)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 500),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            return Self(root: root, window: window, project: project)
        } catch {
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    func cleanUp() {
        window.close()
        try? FileManager.default.removeItem(at: root)
    }

    func host<Content: View>(_ view: Content) -> NSHostingView<Content> {
        let host = NSHostingView(rootView: view)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return host
    }

    func editor(in view: NSView) -> ComposerEditor.Editor? {
        (view as? ComposerEditor.Editor) ?? view.subviews.lazy.compactMap { editor(in: $0) }.first
    }

    func element(named label: String, in element: any NSAccessibilityProtocol) -> (any NSAccessibilityProtocol)? {
        if element.accessibilityLabel() == label { return element }
        return (element.accessibilityChildren() ?? []).lazy
            .compactMap { $0 as? any NSAccessibilityProtocol }
            .compactMap { self.element(named: label, in: $0) }.first
    }

    func wait(_ description: String = "the attachment view to update", _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        repeat {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < deadline
        throw ConductorError("Timed out waiting for \(description).")
    }

    func waitForQueuedMessage() async throws {
        try await wait("the message to enter the offline queue") {
            let snapshot = await project.engine.snapshot()
            return !snapshot.state.conductor.queue.isEmpty
        }
    }

    func png() throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: 40, height: 24, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.25, green: 0.5, blue: 0.75, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 40, height: 24))
        let image = try XCTUnwrap(context.makeImage())
        return try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
    }

    func image(named name: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try png().write(to: url)
        return try XCTUnwrap(ProjectArtifact(selectedFile: url)).url
    }

    func assertDelivery(text: String, files: [URL], file: StaticString = #filePath, line: UInt = #line) async throws {
        let state = await project.engine.snapshot().state
        let message = try XCTUnwrap(state.conductor.queue.last, file: file, line: line)
        let history = try await project.engine.history(Agent.mainID)
        let row = try XCTUnwrap(history.last(where: { $0.kind == .user }), file: file, line: line)
        XCTAssertEqual(row.id, message.id, file: file, line: line)
        XCTAssertEqual(row.text, text, file: file, line: line)
        XCTAssertEqual(row.files, files, file: file, line: line)

        let prompt = await project.engine.prompt(for: message, agent: state.conductor).text
        let config = try await project.engine.configuration(for: state.conductor)
        let params = CodexProvider.turnParams(thread: "offline-fixture", message: message, prompt: prompt, config: config)
        let input = try XCTUnwrap(params["input"].array, file: file, line: line)
        XCTAssertEqual(input.compactMap { $0["type"].string }, ["text"] + files.map { _ in "localImage" }, file: file, line: line)
        XCTAssertEqual(input.dropFirst().compactMap { $0["path"].string }, files.map(\.path), file: file, line: line)
        if !text.isEmpty {
            XCTAssertTrue(input.first?["text"].string?.contains(text) == true, file: file, line: line)
        }
    }
}

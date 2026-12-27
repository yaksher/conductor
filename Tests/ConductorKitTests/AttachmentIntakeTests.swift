import AppKit
import SwiftUI
import XCTest
@testable import ConductorCore
@testable import ConductorKit

@MainActor
final class AttachmentIntakeTests: XCTestCase {
    private func project() async throws -> ProjectWindow {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let location = ProjectLocation(root: folder.appending(path: "fixture", directoryHint: .isDirectory),
                                       storage: folder.appending(path: "state", directoryHint: .isDirectory))
        try FileManager.default.createDirectory(at: location.root, withIntermediateDirectories: true)
        try location.requiredSetup()?.initialize()
        let engine = try await ProjectEngine.open(location)
        addTeardownBlock {
            await engine.shutdown()
            try FileManager.default.removeItem(at: folder)
        }
        return ProjectWindow(engine: engine, initial: await engine.snapshot())
    }

    private func screenshot() throws -> (URL, Data) {
        let parent = FileManager.default.temporaryDirectory
            .appending(path: "TemporaryItems/NSIRD_screencaptureui_\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: parent) }
        let file = parent.appending(path: "Screenshot 2026-12-26 at 6.12.33\u{202f}PM.png", directoryHint: .notDirectory)
        let context = try XCTUnwrap(CGContext(data: nil, width: 80, height: 40, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(gray: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 80, height: 40))
        let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
        let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try data.write(to: file)
        return (file, data)
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !condition() {
            guard ContinuousClock.now < deadline else { throw ConductorError("Timed out waiting for the draft") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testOnlyLiteralTemporaryScreenshotPathsAreRecognized() throws {
        let (url, _) = try screenshot()
        let canonical = try XCTUnwrap(ProjectArtifact(selectedFile: url))
        let short = String(canonical.id.dropFirst("/private".count))
        for path in [canonical.id, short, short.replacingOccurrences(of: "\u{202f}", with: " ")] {
            XCTAssertNotNil(AttachmentIntake.pastedScreenshot(path))
        }
        for text in ["Review " + short, short + " and this", short + "\n" + short, "`" + short + "`",
                     url.absoluteString, "/tmp/" + url.lastPathComponent, short + ".txt",
                     short.replacingOccurrences(of: "NSIRD_screencaptureui_", with: "other_"),
                     short.replacingOccurrences(of: "Screenshot", with: "../Screenshot"),
                     "/private/var/folders/other/user/T/TemporaryItems/NSIRD_screencaptureui_x/" + url.lastPathComponent] {
            XCTAssertNil(AttachmentIntake.pastedScreenshot(text))
        }
        XCTAssertNotNil(AttachmentIntake.Screenshot(canonical))
        let alias = url.deletingLastPathComponent().appending(path: "alias.png")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: url)
        XCTAssertNil(AttachmentIntake.Screenshot(try XCTUnwrap(ProjectArtifact(selectedFile: alias))))
        try Data("not a PNG".utf8).write(to: url)
        XCTAssertNil(AttachmentIntake.Screenshot(canonical))
        let file = try FileHandle(forWritingTo: url)
        try file.truncate(atOffset: UInt64(LocalMedia.imageByteLimit + 1))
        try file.close()
        XCTAssertNil(AttachmentIntake.Screenshot(canonical))
    }

    func testPickerAndDropRetainUnlinkedScreenshotAndRestoreAfterFailure() async throws {
        let project = try await project()
        let (url, data) = try screenshot()
        let stable = project.location.root.appending(path: "example.png")
        try data.write(to: stable)
        let draft = project.draft
        draft.text = "Before"
        XCTAssertTrue(draft.receiveAttachments([url, stable, url, stable], in: project))
        XCTAssertFalse(draft.canSend)
        project.submit()
        try FileManager.default.removeItem(at: url)
        draft.text += " and after"
        try await waitFor { draft.pendingAttachments == 0 }
        XCTAssertNil(project.error)
        XCTAssertEqual(draft.text, "Before and after")
        XCTAssertEqual(draft.files.count, 2)
        XCTAssertEqual(draft.files.first, ProjectArtifact(selectedFile: stable)?.url)
        let copy = try XCTUnwrap(draft.files.last)
        XCTAssertEqual(copy.deletingLastPathComponent().lastPathComponent, "Attachments")
        XCTAssertEqual(try Data(contentsOf: copy), data)
        let history = try await project.engine.history(Agent.mainID)
        XCTAssertTrue(history.isEmpty)
        draft.setReply(ReplyReference(.init(agentID: Agent.mainID, kind: .assistant, text: "Missing"), in: .main))
        project.submit()
        draft.text = " more"
        try await waitFor { project.error != nil }
        XCTAssertEqual(draft.text, "Before and after more")
        XCTAssertEqual(draft.files.last, copy)
        XCTAssertNotNil(draft.reply)
        draft.files.removeAll { $0 == copy }
        XCTAssertEqual(draft.files.count, 1)
    }

    func testPrivatePasteboardAcrossMainWorkerAndSideEditors() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        guard board.setString("fixture", forType: .string) else { throw XCTSkip("No private pasteboard service") }
        let engine = try await project().engine
        let worker = try await engine.delegate(.init(name: "Test", prompt: "", role: .worker))
        let project = ProjectWindow(engine: engine, initial: await engine.snapshot())
        let (url, data) = try screenshot()
        let path = try XCTUnwrap(AttachmentIntake.pastedScreenshot(url.path)).id
        let main = project.draft
        let host = NSHostingView(rootView: Composer(project: project))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 220),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        func find(_ view: NSView) -> ComposerEditor.Editor? {
            if let editor = view as? ComposerEditor.Editor { return editor }
            return view.subviews.lazy.compactMap(find).first
        }
        let editor = try XCTUnwrap(find(host))
        XCTAssertTrue(editor.acceptableDragTypes.contains(.fileURL))
        XCTAssertTrue(editor.registeredDraggedTypes.contains(.png))
        let text = "Keep \(path) as text"
        board.clearContents()
        board.setString(text, forType: .string)
        XCTAssertTrue(editor.readSelection(from: board))
        XCTAssertEqual(editor.string, text)
        XCTAssertTrue(main.files.isEmpty)
        board.clearContents()
        board.setString(String(path.dropFirst("/private".count)), forType: .string)
        XCTAssertTrue(editor.readSelection(from: board))
        XCTAssertEqual(editor.string, text)
        XCTAssertEqual(main.pendingAttachments, 1)
        let side = ComposerEditor.Editor(frame: .zero)
        side.isRichText = false
        XCTAssertTrue(side.readSelection(from: board))
        XCTAssertTrue(side.string.hasSuffix(url.lastPathComponent))
        project.show(worker.id)
        XCTAssertEqual(project.agent.role, .worker)
        let second = project.draft
        XCTAssertFalse(second === main)
        host.layoutSubtreeIfNeeded()
        board.clearContents()
        XCTAssertTrue(board.writeObjects([url as NSURL]))
        let drag = FixtureDrag(board)
        XCTAssertEqual(editor.dragOperation(for: drag, type: .fileURL), .copy)
        XCTAssertTrue(editor.performDragOperation(drag))
        try FileManager.default.removeItem(at: url)
        try await waitFor { main.pendingAttachments == 0 && second.pendingAttachments == 0 }
        XCTAssertNil(project.error)
        let primary = try XCTUnwrap(main.files.first)
        let other = try XCTUnwrap(second.files.first)
        XCTAssertNotEqual(primary, other)
        XCTAssertEqual(try Data(contentsOf: primary), data)
        XCTAssertEqual(try Data(contentsOf: other), data)
        board.clearContents()
        board.setData(data, forType: .png)
        XCTAssertTrue(editor.readSelection(from: board))
        try await waitFor { second.pendingAttachments == 0 }
        XCTAssertEqual(second.files.count, 2)
        XCTAssertEqual(main.files, [primary])
        try await project.engine.submit("", to: worker.id, files: second.files)
        let snapshot = await project.engine.snapshot()
        let agent = try XCTUnwrap(snapshot.state.agents[worker.id])
        let message = try XCTUnwrap(agent.queue.last)
        let config = try await project.engine.configuration(for: agent)
        let turn = CodexProvider.turnParams(thread: "fixture", message: message, prompt: "", config: config)
        XCTAssertEqual(turn["input"].array?.compactMap { $0["type"].string }, ["text", "localImage", "localImage"])
        XCTAssertEqual(turn["input"].array?.compactMap { $0["path"].string }, second.files.map(\.path))
    }
}


private final class FixtureDrag: NSObject, NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    init(_ board: NSPasteboard) { draggingPasteboard = board }
    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { [.copy, .move] }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    var draggingFormation: NSDraggingFormation = .none
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
}

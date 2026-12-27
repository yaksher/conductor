import AVKit
@testable import ConductorCore
import SwiftUI
import XCTest
@testable import ConductorKit

final class ChatMediaTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent(UUID().uuidString, isDirectory: true)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: folder) }

    private func bitmap(_ type: NSBitmapImageRep.FileType = .png) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: 900, height: 450, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.7, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 900, height: 450))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fillEllipse(in: CGRect(x: 320, y: 95, width: 260, height: 260))
        let image = try XCTUnwrap(context.makeImage())
        return try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: type, properties: [:]))
    }

    func testClipboardStorageAndThumbnailBounds() async throws {
        let data = try bitmap()
        let url = try await LocalMedia.shared.savePaste(data, in: folder)
        XCTAssertEqual(try Data(contentsOf: url), data)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o600)
        let converted = try await LocalMedia.shared.savePaste(bitmap(.tiff), in: folder)
        XCTAssertTrue(try Data(contentsOf: converted).starts(with: [137, 80, 78, 71]))
        let artifact = try XCTUnwrap(ProjectArtifact(selectedFile: url))
        let preview = await LocalMedia.shared.preview(artifact, pixels: 96)
        XCTAssertEqual(preview.image?.width, 96)
        XCTAssertEqual(preview.image?.height, 48)
        XCTAssertEqual(preview.bytes, data.count)
        try FileManager.default.removeItem(at: url)
        let missing = await LocalMedia.shared.preview(artifact, pixels: 96)
        XCTAssertEqual(missing.failure, .missing)

        try Data("corrupt".utf8).write(to: url)
        let broken = await LocalMedia.shared.preview(artifact, pixels: 96)
        XCTAssertEqual(broken.failure, .unsupported)
        let file = try FileHandle(forWritingTo: url)
        try file.truncate(atOffset: UInt64(LocalMedia.imageByteLimit + 1))
        try file.close()
        let large = await LocalMedia.shared.preview(artifact, pixels: 96)
        XCTAssertEqual(large.failure, .tooLarge)
    }

    func testClipboardRejectsSymlinkDestination() async throws {
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("Attachments"), withDestinationURL: folder)
        do {
            _ = try await LocalMedia.shared.savePaste(bitmap(), in: folder)
            XCTFail("Clipboard storage followed a symbolic link")
        } catch is ConductorError {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["Attachments"])
    }

    @MainActor
    func testAttachmentPasteRequiresOptInAndDeduplicates() throws {
        let editor = ComposerEditor.Editor(frame: .zero)
        editor.isRichText = false
        let draft = Draft()
        let url = folder.appendingPathComponent("a file.mov")
        try Data().write(to: url)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        guard board.writeObjects([url as NSURL]) else { throw XCTSkip("No pasteboard service in this sandbox") }
        XCTAssertFalse(editor.readablePasteboardTypes.contains(.png))
        editor.pasteAttachment = { board in
            let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
            return draft.addAttachments(urls as? [URL] ?? [])
        }
        XCTAssertTrue(editor.acceptableDragTypes.contains(.fileURL))
        XCTAssertTrue(editor.readSelection(from: board))
        XCTAssertTrue(draft.addAttachments([url]))
        XCTAssertFalse(draft.addAttachments([try XCTUnwrap(URL(string: "https://example.org/movie.mp4"))]))
        XCTAssertEqual(draft.files, [try XCTUnwrap(ProjectArtifact(selectedFile: url)).url])
        XCTAssertTrue(draft.canSend)
        board.clearContents()
        board.setString("Keep me as text", forType: .string)
        XCTAssertTrue(editor.readSelection(from: board))
        XCTAssertEqual(editor.string, "Keep me as text")
    }

    @MainActor
    func testLocalAudioAndVideoPlaybackRestrictions() async throws {
        let wav = folder.appendingPathComponent("silence.wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_000))
        buffer.frameLength = 4_000
        buffer.floatChannelData?[0].initialize(repeating: 0, count: Int(buffer.frameLength))
        try AVAudioFile(forWriting: wav, settings: format.settings).write(from: buffer)
        let mov = folder.appendingPathComponent("frame.mov")
        let writer = try AVAssetWriter(outputURL: mov, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.jpeg, AVVideoWidthKey: 64, AVVideoHeightKey: 64
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input)
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var frame: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &frame), kCVReturnSuccess)
        let pixels = try XCTUnwrap(frame)
        CVPixelBufferLockBaseAddress(pixels, [])
        memset(CVPixelBufferGetBaseAddress(pixels), 0, CVPixelBufferGetDataSize(pixels))
        CVPixelBufferUnlockBaseAddress(pixels, [])
        guard adaptor.append(pixels, withPresentationTime: .zero) else {
            let underlying = (writer.error as NSError?)?.userInfo[NSUnderlyingErrorKey] as? NSError
            if underlying?.code == -12903 { throw XCTSkip("No video encoder service in this sandbox") }
            return XCTFail("Could not encode fixture: \(String(describing: writer.error))")
        }
        writer.endSession(atSourceTime: CMTime(value: 1, timescale: 2))
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, "\(String(describing: writer.error))")
        for url in [wav, mov] {
            let artifact = try XCTUnwrap(ProjectArtifact(selectedFile: url))
            let asset = try await LocalMedia.shared.playableAsset(artifact)
            XCTAssertEqual(asset.referenceRestrictions, .forbidAll)
            let tracks = try await asset.loadTracks(withMediaType: url == mov ? .video : .audio)
            XCTAssertEqual(tracks.count, 1)
            let host = NSHostingView(rootView: MediaPlayback(artifact: artifact))
            let rect = NSRect(x: 0, y: 0, width: 280, height: url == mov ? 180 : 46)
            let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            func controls(_ view: NSView) -> AVPlayerView? {
                if let player = view as? AVPlayerView { return player }
                return view.subviews.lazy.compactMap(controls).first
            }
            let deadline = ContinuousClock.now.advanced(by: .seconds(4))
            while ContinuousClock.now < deadline {
                host.layoutSubtreeIfNeeded()
                if let player = controls(host)?.player, player.currentTime().seconds > 0 { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            let view = try XCTUnwrap(controls(host))
            XCTAssertEqual(view.controlsStyle, .inline)
            XCTAssertLessThanOrEqual(view.bounds.width, rect.width)
            let player = try XCTUnwrap(view.player)
            let item = try XCTUnwrap(player.currentItem)
            player.pause()
            XCTAssertEqual(item.status, .readyToPlay)
            XCTAssertGreaterThan(player.currentTime().seconds, 0)
        }
    }

    @MainActor
    func testNarrowChatRendersUserAndAssistantFiles() async throws {
        _ = NSApplication.shared
        let location = ProjectLocation(root: folder, storage: folder.appendingPathComponent("state", isDirectory: true))
        let git = try GitCommand(root: folder)
        try git.run(["init", "--template=", "-b", "main"])
        try git.run(["-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                     "commit", "--no-gpg-sign", "--allow-empty", "-m", "Fixture"])
        let engine = try await ProjectEngine.open(location)
        let project = ProjectWindow(engine: engine, initial: ProjectSnapshot(connection: .ready))
        let image = folder.appendingPathComponent("example.png")
        try bitmap().write(to: image)
        let video = folder.appendingPathComponent("cut.mov")
        try Data().write(to: video)
        var user = TranscriptItem(agentID: "main", kind: .user, text: "Review these files.")
        user.files = [image, video]
        project.draft.addAttachments([video, image])
        try await engine.submit("", files: project.draft.files)
        let history = try await engine.history(Agent.mainID)
        XCTAssertEqual(history.last?.files, project.draft.files)
        let state = await engine.snapshot().state
        let message = try XCTUnwrap(state.conductor.queue.first)
        let prompt = await engine.prompt(for: message, agent: state.conductor).text
        XCTAssertTrue(prompt.contains(project.draft.files[0].path))
        let config = try await engine.configuration(for: state.conductor)
        let turn = CodexProvider.turnParams(thread: "fixture", message: message, prompt: prompt, config: config)
        XCTAssertEqual(turn["input"].array?.compactMap { $0["type"].string }, ["text", "localImage"])
        XCTAssertEqual(turn["input"].array?.last?["path"].string, project.draft.files[1].path)
        let reply = TranscriptItem(agentID: "main", kind: .assistant,
                                   text: "![Example](example.png) and [report](a-very-long-missing-file-name.pdf)")
        XCTAssertEqual(project.artifacts(for: user).map(\.kind), [.image, .video])
        XCTAssertEqual(project.artifacts(for: reply).map(\.kind), [.image, .pdf])
        let host = NSHostingView(rootView: VStack(alignment: .leading, spacing: 12) {
            MessageRow(project: project, row: user)
            MessageRow(project: project, row: reply)
            Composer(project: project)
        }.padding(10).background(Color.canvas))
        let rect = NSRect(x: 0, y: 0, width: 350, height: 1060)
        let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(250))
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.bounds.width, rect.width, accuracy: 1)
        if let path = ProcessInfo.processInfo.environment["CONDUCTOR_CAPTURE_DIR"] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: rect))
            host.cacheDisplay(in: rect, to: bitmap)
            let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try data.write(to: URL(fileURLWithPath: path).appendingPathComponent("narrow-chat.png"))
        }
        func editor(in view: NSView) -> ComposerEditor.Editor? {
            if let field = view as? ComposerEditor.Editor { return field }
            for child in view.subviews {
                if let field = editor(in: child) { return field }
            }
            return nil
        }
        let mainEditor = try XCTUnwrap(editor(in: host))
        XCTAssertNotNil(mainEditor.pasteAttachment)
        XCTAssertTrue(mainEditor.readablePasteboardTypes.contains(.png))
        let chat = SideChat(title: "Review", context: "[Private](private.png)", approvalID: nil, model: .init())
        let side = NSHostingView(rootView: SideChatPanel(project: project, chat: chat, draft: Draft()))
        window.contentView = side
        side.layoutSubtreeIfNeeded()
        let sideEditor = try XCTUnwrap(editor(in: side))
        XCTAssertNil(sideEditor.pasteAttachment)
        XCTAssertFalse(sideEditor.readablePasteboardTypes.contains(.png))
        XCTAssertTrue(project.artifacts.recents.isEmpty)
        await engine.shutdown()
    }
}

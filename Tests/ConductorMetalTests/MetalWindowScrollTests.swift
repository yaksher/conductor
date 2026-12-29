import MetalKit
import XCTest
@testable import ConductorCore
@testable import ConductorMetal

final class MetalWindowScrollTests: XCTestCase {
    func testTrackGeometry() throws {
        let track = CGRect(x: 50, y: 20, width: 300, height: 208)
        func thumb(_ offset: CGFloat, _ total: CGFloat) -> CGRect? {
            MetalScrollIndicator(start: offset, visible: 100, total: total).frame(in: track)
        }
        XCTAssertNil(thumb(0, 100))
        XCTAssertNil(thumb(0, 50))
        XCTAssertNil(thumb(.nan, 200))
        XCTAssertEqual(thumb(-1, 400), CGRect(x: 341, y: 24, width: 4, height: 50))
        XCTAssertEqual(thumb(150, 400)?.midY, track.midY)
        XCTAssertEqual(thumb(400, 400)?.maxY, track.maxY-4)
        XCTAssertEqual(thumb(0, 100000)?.height, 24)
    }

    @MainActor func testVirtualHistory() throws {
        let history = Transcript()
        let track = CGRect(x: 0, y: 0, width: 400, height: 200)
        func row(_ id: Int, text: String = "Text") -> TranscriptItem {
            TranscriptItem(id: String(id), agentID: Agent.mainID, kind: .assistant, text: text, timestamp: .now)
        }
        func thumb() -> CGRect? {
            history.layout(in: track, height: { _ in 50 }, draw: { _,_,_ in })
            return history.scrollIndicator?.frame(in: track)
        }
        history.reset([row(0)])
        XCTAssertNil(thumb())
        history.reset((0..<10000).map { row($0) }, earlier: true)
        XCTAssertEqual(thumb()?.maxY, 196)
        XCTAssertLessThan(history.visited, 10)
        history.jump(to: "5000")
        XCTAssertEqual(try XCTUnwrap(thumb()).midY, 100, accuracy: 0.1)
        history.jump(to: "0")
        XCTAssertEqual(thumb()?.minY, 4)
        XCTAssertTrue(history.needsEarlier)
        history.prepend((-100 ..< 0).map { row($0) })
        XCTAssertGreaterThan(try XCTUnwrap(thumb()).minY, 4)
        history.latest()
        history.receive(row(10000), visible: true)
        XCTAssertEqual(thumb()?.maxY, 196)
        history.reset([row(0, text: String(repeating: "Long 🐾 paragraph\n", count: 10000))])
        XCTAssertEqual(thumb()?.maxY, 196)
        history.scroll(72)
        XCTAssertLessThan(try XCTUnwrap(thumb()).maxY, 196)
    }

    @MainActor func testFullSizeWindowAndGPUIndicators() async throws {
        _ = NSApplication.shared
        guard let gpu = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let view = Surface(canvas: try Canvas(gpu))
        let window = Desktop.makeWindow(for: view)
        defer { window.close() }
        let frame = try XCTUnwrap(view.superview)
        XCTAssertEqual(window.title, "Conductor")
        XCTAssertEqual(window.titleVisibility, .hidden)
        XCTAssertTrue(window.titlebarAppearsTransparent)
        XCTAssertEqual(window.titlebarSeparatorStyle, .none)
        XCTAssertTrue(window.styleMask.contains([.fullSizeContentView, .resizable]))
        view.loadSample()
        view.inspectorVisible = false
        view.threads += (1...32).map { Agent(id: "a\($0)", name: "Worker \($0)", path: "/w\($0)", role: .worker) }
        var chat = SideChat(title: "Questions", context: "", approvalID: nil, model: .init())
        chat.messages = (1...24).map { .init(isUser: $0.isMultiple(of: 2), text: "Message \($0)") }
        view.snapshot.sideChats = [chat]
        view.sideChat.show(chat.id, in: view)
        view.items.jump(to: "demo-4000")
        view.sideScroll = 200
        func render(_ name: String, dark: Bool, edges: [CGFloat]) throws {
            frame.layoutSubtreeIfNeeded()
            XCTAssertEqual(view.bounds.height, window.frame.height, accuracy: 1)
            let scale = dark ? 2 : 1
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                width: Int(view.bounds.width)*scale, height: Int(view.bounds.height)*scale, mipmapped: false)
            descriptor.storageMode = .shared
            descriptor.usage = .renderTarget
            let texture = try XCTUnwrap(gpu.makeTexture(descriptor: descriptor))
            let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let command = try XCTUnwrap(view.canvas.render(texture, scale: CGFloat(scale), appearance: appearance) { view.paint() })
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
            for edge in edges {
                var pixels = [UInt32](repeating: 0, count: texture.height)
                texture.getBytes(&pixels, bytesPerRow: 4, from: MTLRegionMake2D((Int(edge)-7)*scale, 0, 1, texture.height), mipmapLevel: 0)
                let color = UInt32(faint.rgb(dark: dark))
                XCTAssertGreaterThan(pixels.filter { $0 & 0xffffff == color }.count, 17*scale, "Missing thumb at \(edge)")
            }
            for (rect, _) in view.hits where rect.midY < 49 {
                let point = frame.convert(CGPoint(x: rect.midX, y: rect.midY), from: view)
                XCTAssertTrue(frame.hitTest(point) === view, "Header hit missed at \(rect)")
            }
            for kind: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
                let button = try XCTUnwrap(window.standardWindowButton(kind))
                let rect = view.convert(button.bounds, from: button)
                XCTAssertTrue(view.bounds.contains(rect))
                XCTAssertFalse(view.hits.contains { $0.0.intersects(rect) })
            }
            if let path = ProcessInfo.processInfo.environment["CONDUCTOR_CAPTURE_DIR"] {
                try capture(texture, to: URL(fileURLWithPath: path).appendingPathComponent(name+".png"))
            }
        }
        for dark in [false, true] {
            try render(dark ? "scroll-dark" : "scroll-light", dark: dark, edges: [244, 812, 1160])
            XCTAssertGreaterThan(view.sideLimit, 0)
            XCTAssertGreaterThan(view.sideChatLimit, 0)
        }
        window.setContentSize(window.contentMinSize)
        view.live = true
        view.sample = false
        try render("scroll-compact", dark: true, edges: [403, 650])
        XCTAssertEqual(view.sideWidth, 0)
        XCTAssertGreaterThan(view.windowButtonInset, 70)

        view.sideChatVisible = false
        view.page = .human
        let client = ProjectClient(location: ProjectLocation(root: FileManager.default.temporaryDirectory),
                                   initialSnapshot: ProjectSnapshot(), events: AsyncStream { $0.finish() },
                                   dispatch: { request in
            guard case .humanChat(_, let operation) = request else { throw ConductorError("Unexpected request") }
            switch operation {
            case .directory:
                let channels = ["general", "planning"].map {
                    HumanChatChannel(id: $0, name: $0, participantIDs: [], allowsAgents: false, lastSequence: 30)
                }
                return .humanChat(.directory(.init(channels: channels, people: [])))
            case .messages(let channel, _, _):
                let messages = (1...30).map { i in
                    HumanChatMessage(id: UUID(), channelID: channel, senderID: "peer", senderName: "Sam",
                                     text: "Note \(i)", date: .now, sequence: Int64(i))
                }
                return .humanChat(.messages(messages))
            default: throw ConductorError("Unexpected operation")
            }
        })
        view.snapshot.humanChat = .init(scope: "fixture", revision: 0, machineID: "me", isHost: true, canSend: true)
        view.human.update(view, client: client)
        let directory = try XCTUnwrap(view.human.directory)
        let deadline = ContinuousClock.now + .seconds(3)
        while directory.loading && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        // Finish both offline loads before making either pane visible to MTKView.
        for (id, offset) in [("general", 120), ("planning", 540)] {
            let session = try XCTUnwrap(directory.conversation(id))
            await session.load()
            XCTAssertEqual(session.messages.count, 30)
            session.loadedRevision = directory.refresh
            session.limit = 1000
            session.offset = CGFloat(offset)
        }
        view.human.primary = "general"
        view.human.split = "planning"
        for dark in [false, true] {
            try render(dark ? "scroll-people-dark" : "scroll-people-light", dark: dark, edges: [345, 650])
        }
    }

    private func capture(_ texture: MTLTexture, to url: URL) throws {
        let bytes = texture.width * 4
        let context = try XCTUnwrap(CGContext(data: nil, width: texture.width, height: texture.height,
            bitsPerComponent: 8, bytesPerRow: bytes, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue))
        texture.getBytes(try XCTUnwrap(context.data), bytesPerRow: bytes,
                         from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)
    }
}

import MetalKit
import XCTest
@testable import ConductorCore
@testable import ConductorMetal

final class MetalProjectPickerTests: XCTestCase {
    private var fixture: MetalProjectPickerModel {
        MetalProjectPickerModel(paths: ["/Projects/Atlas", "/Archive/Notes", "/Archive/Studio"],
                                history: ["/Archive/Notes", "/Archive/Studio"], current: "/Projects/Atlas",
                                live: true, widgets: [], mobile: true)
    }

    func testOrderEligibilityAndReviewOnly() {
        var model = fixture
        XCTAssertEqual(model.rows(.main).map(\.title), [
            "Atlas", "Notes  (History)", "Studio  (History)", "Open Project…", "New Project…",
            "Remove from Projects", "Show in Finder", "Project Widgets", "Project Settings…", "Mobile Control…"
        ])
        model.paths.append("/Other/Atlas")
        XCTAssertEqual(model.rows(.main)[0].detail, "/Projects")
        XCTAssertEqual(model.rows(.main)[3].detail, "/Other")
        XCTAssertEqual(model.rows(.main)[0].icon, "checkmark")
        XCTAssertEqual(model.rows(.main)[3].help, "/Other/Atlas")
        model.widgets = [ProjectWidget(id: "id", revision: UUID(), name: "Install App", icon: "app", script: "echo")]
        XCTAssertNil(model.rows(.widgets)[1].command)
        guard case .review = model.rows(.widgets).last?.command else { return XCTFail("Widget must open review") }
        model.widgets = nil
        XCTAssertFalse(model.rows(.main).contains { $0.title == "Project Widgets" })
        model.live = false
        model.mobile = false
        XCTAssertEqual(model.rows(.main).last?.title, "Show in Finder")
    }

    @MainActor func testForgetKeepsSessionAndReopenRestoresListing() async throws {
        _ = NSApplication.shared
        guard let gpu = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Requires Metal") }
        let desktop = Desktop()
        let suite = UUID().uuidString
        desktop.preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { desktop.preferences.removePersistentDomain(forName: suite) }
        desktop.view = Surface(canvas: try Canvas(gpu))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let location = ProjectLocation(root: root)
        let (events, writer) = AsyncStream<ProjectEvent>.makeStream()
        let client = ProjectClient(location: location, initialSnapshot: .init(), events: events, stop: { writer.finish() }) { _ in
            XCTFail("Unexpected request from offline picker")
            return .ok
        }
        let session = Session(desktop, client: client)
        desktop.session = session
        desktop.view.projectName = location.name
        desktop.view.input.string = "Unsaved draft"
        desktop.view.recent = [location.id]
        XCTAssertNotNil(desktop.pickerModel.widgets)
        desktop.view.snapshot.multiplayer.mode = .joining
        XCTAssertNil(desktop.pickerModel.widgets)
        desktop.forgetProject(location.id)
        XCTAssertTrue(desktop.pickerModel.paths.isEmpty)
        XCTAssertEqual(desktop.preferences.stringArray(forKey: "hiddenProjects"), [location.id])
        XCTAssertTrue(desktop.session === session)
        XCTAssertEqual(desktop.view.input.string, "Unsaved draft")
        desktop.openFolder(root, history: false)
        XCTAssertEqual(desktop.pickerModel.paths, [location.id])
        XCTAssertEqual(desktop.preferences.stringArray(forKey: "hiddenProjects"), [])
        await desktop.shutDownProject()
    }

    @MainActor func testAccessibilityActionsAndDismissal() async throws {
        _ = NSApplication.shared
        guard let gpu = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Requires Metal") }
        let view = Surface(canvas: try Canvas(gpu))
        var model = fixture
        model.widgets = [ProjectWidget(id: "id", revision: UUID(), name: "Install App", icon: "app", script: "echo")]
        var chosen: MetalProjectPickerModel.Command?
        let picker = MetalProjectPicker(model: model) { chosen = $0 }
        picker.present(on: view)
        func item(_ label: String) throws -> NSAccessibilityElement {
            let children = try XCTUnwrap(picker.accessibilityChildren() as? [NSAccessibilityElement])
            return try XCTUnwrap(children.first { $0.accessibilityLabel() == label })
        }
        let current = try item("Atlas")
        XCTAssertTrue(current.isAccessibilitySelected())
        XCTAssertEqual(current.accessibilityHelp(), fixture.current)
        XCTAssertTrue(try item("Remove from Projects").accessibilityPerformPress())
        XCTAssertFalse(current.accessibilityPerformPress())
        XCTAssertTrue(try item("/Archive/Studio").isAccessibilityEnabled())
        XCTAssertEqual((picker.accessibilitySelectedChildren()?.first as? NSAccessibilityElement)?.accessibilityLabel(), fixture.current)
        XCTAssertTrue(try item("Back to Switch Project").accessibilityPerformPress())
        XCTAssertTrue(try item("Project Widgets").accessibilityPerformPress())
        let install = try item("Add Install App Widget")
        XCTAssertFalse(install.isAccessibilityEnabled())
        XCTAssertFalse(install.accessibilityPerformPress())
        let review = try item("Install App")
        XCTAssertTrue(review.accessibilityPerformPress())
        guard case .review = chosen else { return XCTFail("Expected widget review") }
        XCTAssertTrue(picker.accessibilityChildren()?.isEmpty == true)
        XCTAssertFalse(review.accessibilityPerformPress())
    }

    @MainActor func testDurationMenuRenderingAndKeyboard() async throws {
        _ = NSApplication.shared
        guard let canvas = MetalChrome.canvas else { throw XCTSkip("Requires Metal") }
        let rows = MetalMenuRows(MobileSessionDuration.allCases.map(\.renewalLabel),
                                 checked: [0], disabled: [1], separators: [])
        let list = MetalMenuList(frame: CGRect(x: 0, y: 0, width: 200, height: rows.height), device: canvas.device)
        list.isPaused = true
        list.rows = rows
        list.canvas = canvas
        list.prepare()
        func key(_ code: UInt16) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                isARepeat: false, keyCode: code))
            XCTAssertTrue(list.handle(event))
        }
        try key(125)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: 400, height: Int(rows.height * 2), mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .renderTarget
        let texture = try XCTUnwrap(canvas.device.makeTexture(descriptor: descriptor))
        for mode in ["dark", "light"] {
            let appearance = NSAppearance(named: mode == "dark" ? .darkAqua : .aqua)
            let command = try XCTUnwrap(canvas.render(texture, scale: 2, appearance: appearance) { list.paint() })
            await command.completed()
            XCTAssertNil(command.error)
            if let path = ProcessInfo.processInfo.environment["CONDUCTOR_CAPTURE_DIR"] {
                let folder = URL(fileURLWithPath: path)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try capture(texture, to: folder.appending(path: "mobile-menu-\(mode).png"))
            }
        }
        try key(36)
        XCTAssertEqual(list.result, 2)
    }

    @MainActor func testOfflinePicker() async throws {
        _ = NSApplication.shared
        guard let gpu = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Requires Metal") }
        let view = Surface(canvas: try Canvas(gpu))
        let window = NSWindow(contentRect: view.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        window.makeFirstResponder(view)
        view.projectName = "Atlas"
        view.live = true
        view.hover = CGPoint(x: 200, y: 60)
        let picker = MetalProjectPicker(model: fixture) { _ in XCTFail("Unexpected command") }
        picker.present(on: view)
        func draw(_ mode: String, captureName: String? = nil) throws {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                width: Int(view.bounds.width)*2, height: Int(view.bounds.height)*2, mipmapped: false)
            descriptor.storageMode = .shared
            descriptor.usage = .renderTarget
            let texture = try XCTUnwrap(gpu.makeTexture(descriptor: descriptor))
            let appearance = NSAppearance(named: mode == "dark" ? .darkAqua : .aqua)
            let command = try XCTUnwrap(view.canvas.render(texture, scale: 2, appearance: appearance) { view.paint() })
            command.waitUntilCompleted()
            XCTAssertNil(command.error)
            if let captureName, let path = ProcessInfo.processInfo.environment["CONDUCTOR_CAPTURE_DIR"] {
                let folder = URL(fileURLWithPath: path)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try capture(texture, to: folder.appending(path: "\(captureName)-\(mode).png"))
            }
        }
        func key(_ code: UInt16) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "",
                isARepeat: false, keyCode: code))
            view.projectPicker?.keyDown(with: event)
        }
        for mode in ["light", "dark"] {
            try draw(mode, captureName: "picker")
            let anchor = MetalProjectPicker.anchor(view.sideWidth)
            let mouse = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: view.convert(CGPoint(x: 80, y: 105), to: nil),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 0, pressure: 0))
            picker.mouseMoved(with: mouse)
            XCTAssertEqual(picker.toolTip, fixture.current)
            picker.mouseExited(with: mouse)
            XCTAssertEqual(picker.panel.minX, anchor.minX)
            XCTAssertEqual(picker.panel.width, anchor.width)
            XCTAssertEqual(picker.panel.minY, anchor.maxY+2)
        }
        for _ in 0..<6 { try key(125) }
        try key(124)
        XCTAssertEqual(picker.page, .remove)
        try key(123)
        XCTAssertEqual(picker.selected, 5)
        try key(53)
        XCTAssertNil(view.projectPicker)
        XCTAssertTrue(window.firstResponder === view)
        var many = fixture
        many.paths += (1...50).map { "/Projects/Project \($0)" }
        let long = MetalProjectPicker(model: many) { _ in XCTFail("Unexpected command") }
        long.present(on: view)
        view.sidebar = false
        window.setContentSize(NSSize(width: 650, height: 560))
        try draw("dark")
        XCTAssertEqual(long.panel.minY, 10)
        XCTAssertLessThanOrEqual(long.panel.maxY, 550)
        try key(126)
        XCTAssertGreaterThan(long.offset, 0)
        long.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: CGPoint(x: 500, y: 200),
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
        XCTAssertNil(view.projectPicker)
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

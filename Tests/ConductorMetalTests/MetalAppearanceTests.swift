import MetalKit
import XCTest
@testable import ConductorCore
@testable import ConductorMetal

final class MetalAppearanceTests: XCTestCase {
    @MainActor func testLiveAppearanceAndCachedRichText() async throws {
        let app = NSApplication.shared
        guard let gpu = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let original = app.appearance
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            app.appearance = original
            defaults.removePersistentDomain(forName: suite)
        }
        let canvas = try Canvas(gpu)
        let surface = Surface(canvas: try Canvas(gpu))
        let window = NSWindow(contentRect: surface.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = surface
        window.alphaValue = 0
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        let dialog = Dialog("Appearance", "Switching themes keeps your draft.")
        let field = dialog.text("Example draft", edit: true)
        dialog.present(["Done"], parent: window) { _ in }
        defer { dialog.dismiss() }
        let text = """
        A **formatted** [link](https://example.org) with `inline code`

        ```swift
        let value = "Hello"
        ```
        """
        surface.input.string = text
        MetalComposerMarkdown.refresh(surface.input)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 900, height: 360, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .renderTarget
        let texture = try XCTUnwrap(gpu.makeTexture(descriptor: descriptor))
        func draw() throws -> [UInt32] {
            let command = try XCTUnwrap(canvas.render(texture, scale: 2, appearance: surface.effectiveAppearance) {
                canvas.label(text, 16, 12, 420, 15, wrap: true, style: .prose)
                canvas.box(Rect(x: 10, y: 140, width: 400, height: 34), .message, 10)
                canvas.label("A message", 20, 148, 360, 15)
            })
            command.waitUntilCompleted()
            XCTAssertNil(command.error)
            var pixels = [UInt32](repeating: 0, count: texture.width * texture.height)
            texture.getBytes(&pixels, bytesPerRow: texture.width * 4,
                             from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
            return pixels
        }
        var first: [UInt32]?
        for mode in ["light", "dark", "light", "system"] {
            defaults.set(mode, forKey: "appAppearance")
            MetalSettingsDefaults.applyAppearance(defaults: defaults)
            try await Task.sleep(for: .milliseconds(100))
            if mode == "system" { XCTAssertNil(app.appearance) }
            let night = mode == "system" ? app.effectiveAppearance.isDark : mode == "dark"
            XCTAssertTrue(dialog.panel === window.attachedSheet)
            XCTAssertEqual(dialog.panel.contentView?.bounds.width, dialog.width + 48)
            XCTAssertEqual(field.effectiveAppearance.isDark, night)
            XCTAssertEqual(surface.input.effectiveAppearance.isDark, night)
            XCTAssertEqual(surface.input.string, text)
            let before = canvas.misses
            let pixels = try draw()
            XCTAssertEqual(pixels[0] & 0xffffff, night ? 0x232325 : 0xffffff)
            XCTAssertEqual(pixels[315 * texture.width + 680] & 0xffffff, night ? 0x26364a : 0xeaf3ff)
            if mode != "system" { XCTAssertGreaterThan(canvas.misses, before) }
            let warm = canvas.misses
            XCTAssertTrue(try draw() == pixels)
            XCTAssertEqual(canvas.misses, warm)
            if let folder = ProcessInfo.processInfo.environment["CONDUCTOR_CAPTURE_DIR"] {
                let url = URL(fileURLWithPath: folder)
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                try capture(texture, to: url.appending(path: "rich-\(mode).png"))
                try captureSheet(dialog.panel, to: url.appending(path: "sheet-\(mode).png"))
            }
            if mode == "light" {
                if let first { XCTAssertTrue(first == pixels) }
                first = pixels
            }
        }
    }

    @MainActor private func captureSheet(_ panel: NSPanel, to url: URL) throws {
        let content = try XCTUnwrap(panel.contentView)
        let size = content.bounds.size
        XCTAssertGreaterThan(size.width, 0)
        XCTAssertGreaterThan(size.height, 0)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2),
            pixelsHigh: Int(size.height * 2), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 32))
        bitmap.size = size
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        content.effectiveAppearance.performAsCurrentDrawingAppearance {
            NSColor.windowBackgroundColor.setFill()
            content.bounds.fill()
            content.displayIgnoringOpacity(content.bounds, in: context)
        }
        NSGraphicsContext.restoreGraphicsState()
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)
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

    @MainActor func testWelcomeRecentContextAtMinimumSize() async throws {
        _ = NSApplication.shared
        guard let gpu = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let surface = Surface(canvas: try Canvas(gpu))
        let frame = CGRect(x: 0, y: 0, width: 650, height: 560)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = surface
        surface.frame = frame
        let paths = ["Studio", "An unusually long project name to truncate", "Music", "Notes", "Demo", "Hidden"]
        surface.recent = paths.map { "/Users/example/Documents/Projects/Long directory name/Workspace/" + $0 }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1300, height: 1120, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .renderTarget
        let texture = try XCTUnwrap(gpu.makeTexture(descriptor: descriptor))
        var contextClick: NSEvent?
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = try XCTUnwrap(NSAppearance(named: name))
            let command = try XCTUnwrap(surface.canvas.render(texture, scale: 2, appearance: appearance) { surface.paint() })
            await command.completed()
            XCTAssertNil(command.error)
            let rows = surface.hits.filter { if case .recent = $0.1 { true } else { false } }
            XCTAssertEqual(rows.count, 5)
            XCTAssertTrue(rows.allSatisfy { $0.0.width == 440 && frame.contains($0.0) })
            if let folder = ProcessInfo.processInfo.environment["CONDUCTOR_CAPTURE_DIR"] {
                let url = URL(fileURLWithPath: folder)
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                try capture(texture, to: url.appending(path: appearance.isDark ? "recent-dark.png" : "recent-light.png"))
            }
            var selected: String?
            surface.workspaceContext = { if case .recent(let path) = $0 { selected = path } }
            let row = try XCTUnwrap(rows.last).0
            let point = surface.convert(CGPoint(x: row.midX, y: row.midY), to: nil)
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            contextClick = event
            surface.rightMouseDown(with: event)
            XCTAssertEqual(selected, surface.recent[4])
        }
        let desktop = Desktop()
        desktop.view = surface
        let suite = UUID().uuidString
        desktop.preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { desktop.preferences.removePersistentDomain(forName: suite) }
        let removed = surface.recent[4]
        desktop.historyPaths.insert(removed)
        surface.workspaceContext = { desktop.workspaceMenu($0) }
        defer { surface.workspaceContext = nil }
        let observer = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification,
            object: nil, queue: .main) { note in
            MainActor.assumeIsolated {
                guard let menu = note.object as? NSMenu else { return }
                let index = menu.indexOfItem(withTitle: "Remove from Recent")
                guard index >= 0 else { return }
                let timer = Timer(timeInterval: 0.1, repeats: false) { _ in
                    MainActor.assumeIsolated {
                        menu.performActionForItem(at: index)
                        menu.cancelTracking()
                    }
                }
                RunLoop.main.add(timer, forMode: .eventTracking)
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let event = try XCTUnwrap(contextClick)
        surface.rightMouseDown(with: event)
        XCTAssertFalse(surface.recent.contains(removed))
        XCTAssertFalse(desktop.historyPaths.contains(removed))
        XCTAssertEqual(desktop.preferences.stringArray(forKey: "metal.recent"), surface.recent)
    }
}

extension MetalAppearanceTests {
    @MainActor func testPromptSheetConfirmationsAndDiscard() async throws {
        _ = NSApplication.shared
        guard let gpu = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let desktop = Desktop()
        desktop.view = Surface(canvas: try Canvas(gpu))
        let parent = NSWindow(contentRect: .init(x: 0, y: 0, width: 650, height: 560),
                              styleMask: [.titled], backing: .buffered, defer: false)
        desktop.window = parent
        parent.center()
        parent.alphaValue = 0
        parent.orderFront(nil)
        defer { parent.orderOut(nil) }
        let location = ProjectLocation(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let client = ProjectClient(location: location, initialSnapshot: .init(), events: AsyncStream { $0.finish() },
                                   stop: {}) { _ in XCTFail("Discard must not write settings"); return .ok }
        desktop.session = Session(desktop, client: client)
        let settings = MetalSettings(desktop, try XCTUnwrap(desktop.engine), .prompts)
        let panel = settings.dialog.panel
        settings.present()
        defer { settings.dialog.dismiss() }
        func find<T: NSView>(_ type: T.Type, in view: NSView?) -> T? {
            guard let view else { return nil }
            if let item = view as? T { return item }
            for child in view.subviews {
                if let item = find(type, in: child) { return item }
            }
            return nil
        }
        let editor = try XCTUnwrap(find(MetalPromptEditor.self, in: panel.contentView))
        func click(_ title: String) throws {
            try XCTUnwrap(editor.subviews.compactMap { $0 as? NSButton }.first { $0.title == title }).performClick(nil)
        }
        func confirm(_ title: String, perform: () throws -> Void) throws {
            let timer = Timer(timeInterval: 0.25, repeats: false) { _ in
                MainActor.assumeIsolated {
                    guard let child = panel.attachedSheet,
                          let button = child.contentView?.subviews.compactMap({ $0 as? NSButton }).first(where: { $0.title == title })
                    else { XCTFail("Missing confirmation"); NSApp.abortModal(); return }
                    XCTAssertNil(child.defaultButtonCell)
                    button.performClick(nil)
                }
            }
            let timeout = Timer(timeInterval: 5, repeats: false) { _ in
                MainActor.assumeIsolated { XCTFail("Confirmation did not close"); NSApp.abortModal() }
            }
            RunLoop.main.add(timer, forMode: .modalPanel)
            RunLoop.main.add(timeout, forMode: .modalPanel)
            defer { timer.invalidate(); timeout.invalidate() }
            try perform()
            XCTAssertFalse(timer.isValid)
        }
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertTrue(parent.attachedSheet === panel)
        for button in settings.dialog.buttons {
            XCTAssertTrue(try XCTUnwrap(panel.screen).visibleFrame.contains(panel.convertToScreen(button.convert(button.bounds, to: nil))))
        }
        for mode in ["light", "dark"] {
            panel.appearance = NSAppearance(named: mode == "light" ? .aqua : .darkAqua)
            if let folder = ProcessInfo.processInfo.environment["CONDUCTOR_CAPTURE_DIR"] {
                try captureSheet(panel, to: URL(fileURLWithPath: folder).appending(path: "prompts-\(mode).png"))
            }
        }
        try click("Duplicate prompt")
        let edit = settings.draft.settings.prompts
        XCTAssertTrue(settings.draft.isProtected)
        try confirm("Cancel") { try click("Delete prompt") }
        XCTAssertEqual(settings.draft.settings.prompts, edit)
        try confirm("Delete prompt") { try click("Delete prompt") }
        XCTAssertEqual(settings.draft.settings.prompts, settings.draft.initial.prompts)
        try click("New prompt")
        let defaults = try XCTUnwrap(editor.subviews.compactMap { $0 as? NSPopUpButton }.first)
        defaults.selectItem(at: 2)
        try confirm("Replace prompts") { XCTAssertTrue(defaults.sendAction(defaults.action, to: defaults.target)) }
        XCTAssertEqual(settings.draft.settings.prompts, .defaults)
        try click("New prompt")
        for title in ["Keep editing", "Discard changes"] {
            settings.dialog.buttons.last?.performClick(nil)
            let child = try XCTUnwrap(panel.attachedSheet)
            let button = try XCTUnwrap(child.contentView?.subviews.compactMap { $0 as? NSButton }.first { $0.title == title })
            button.performClick(nil)
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertEqual(parent.attachedSheet === panel, title == "Keep editing")
        }
        XCTAssertEqual(desktop.view.snapshot.state.settings, settings.draft.initial)
    }
}

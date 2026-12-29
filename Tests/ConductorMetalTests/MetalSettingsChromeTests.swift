import MetalKit
import ServiceManagement
import XCTest
@testable import ConductorCore
@testable import ConductorMetal

final class MetalSettingsChromeTests: XCTestCase {
    private struct Registration: BackgroundRegistration {
        let status = SMAppService.Status.notFound
        let isPackaged = false
        func startIfNeeded() { XCTFail() }
        func startFallback() { XCTFail() }
        func restartMenu() async throws { XCTFail() }
        func register() throws { XCTFail() }
        func unregister() async throws { XCTFail() }
    }

    @MainActor private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants($0) }
    }

    @MainActor private func capture(_ dialog: Dialog, page: String) throws {
        let panel = dialog.panel
        let root = try XCTUnwrap(panel.contentView)
        for button in dialog.buttons {
            XCTAssertTrue(root.bounds.contains(button.convert(button.bounds, to: root)))
        }
        var first: Data?
        for mode in ["dark", "light"] {
            panel.appearance = NSAppearance(named: mode == "dark" ? .darkAqua : .aqua)
            root.layoutSubtreeIfNeeded()
            let pixels = try XCTUnwrap(MetalChrome.snapshot(in: root))
            let png = try XCTUnwrap(pixels.representation(using: .png, properties: [:]))
            if let first { XCTAssertFalse(first == png) }
            first = png
            if let path = ProcessInfo.processInfo.environment["CONDUCTOR_CAPTURE_DIR"] {
                let directory = URL(fileURLWithPath: path)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let file = "settings-\(page)-\(mode)"
                try png.write(to: directory.appending(path: file + ".png"))
                // The field editor and multiline text views stay native for IME and selection.
                let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: pixels))
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = context
                root.effectiveAppearance.performAsCurrentDrawingAppearance {
                    root.displayIgnoringOpacity(root.bounds, in: context)
                }
                NSGraphicsContext.restoreGraphicsState()
                let composite = try XCTUnwrap(pixels.representation(using: .png, properties: [:]))
                try composite.write(to: directory.appending(path: file + "-composite.png"))
            }
        }
    }

    @MainActor func testSettingsPagesRenderWithIsolatedPreferences() async throws {
        _ = NSApplication.shared
        guard let gpu = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let suite = UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let parent = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 650, height: 560),
                              styleMask: [.titled], backing: .buffered, defer: false)
        parent.center()
        parent.alphaValue = 0
        parent.orderFront(nil)
        defer { parent.orderOut(nil) }
        let desktop = Desktop()
        desktop.preferences = preferences
        desktop.window = parent
        desktop.view = Surface(canvas: try Canvas(gpu))
        let root = FileManager.default.temporaryDirectory.appending(path: "Studio")
        let client = ProjectClient(location: ProjectLocation(root: root), initialSnapshot: .init(),
                                   events: AsyncStream { $0.finish() }, stop: {}) { _ in
            XCTFail("Rendering must not modify the project")
            return .ok
        }
        desktop.session = Session(desktop, client: client)
        let settings = MetalSettings(desktop, try XCTUnwrap(desktop.engine), .project)
        settings.present()
        defer { settings.dialog.dismiss() }
        try await Task.sleep(for: .milliseconds(350))
        try capture(settings.dialog, page: "project")
        let modelChoice = try XCTUnwrap(settings.form.subviews.compactMap { $0 as? MetalPicker }.last)
        XCTAssertFalse(modelChoice.isEnabled)
        XCTAssertTrue(settings.form.scrollToVisible(modelChoice.frame))
        XCTAssertTrue(settings.form.visibleRect.intersects(modelChoice.frame))
        try capture(settings.dialog, page: "models")
        let content = try XCTUnwrap(settings.dialog.panel.contentView)
        let tabs = try XCTUnwrap(descendants(content).compactMap { $0 as? MetalSegments }.first)
        for page in [MetalSettingsPage.permissions, .prompts, .context] {
            tabs.selectedSegment = try XCTUnwrap(MetalSettingsPage.allCases.firstIndex(of: page))
            XCTAssertTrue(tabs.sendAction(tabs.action, to: tabs.target))
            try capture(settings.dialog, page: page.rawValue.lowercased())
            if page == .permissions {
                let modes = try XCTUnwrap(settings.form.subviews.compactMap { $0 as? MetalSegments }.last)
                modes.selectedSegment = try XCTUnwrap(ApprovalMode.allCases.firstIndex(of: .granular))
                XCTAssertTrue(modes.sendAction(modes.action, to: modes.target))
                XCTAssertEqual(settings.draft.settings.permissions.mode, .granular)
                XCTAssertEqual(settings.form.subviews.compactMap { $0 as? MetalButton }.count, 6)
                try capture(settings.dialog, page: "custom-permissions")
            }
            if page == .prompts {
                XCTAssertTrue(descendants(content).contains { $0 is MetalPromptEditor })
            }
        }
        let editor = try XCTUnwrap(settings.form.subviews.compactMap { ($0 as? NSScrollView)?.documentView as? NSTextView }.first)
        editor.string = "Project instructions"
        editor.didChangeText()
        XCTAssertEqual(settings.draft.settings.instructions, editor.string)
        settings.dialog.dismiss()
        try await Task.sleep(for: .milliseconds(500))
        let background = BackgroundMode(service: Registration(), menuConnected: { false }, appConnected: { false })
        let global = MetalSettingsGlobal(background: background, preferences: preferences)
        global.present(parent)
        defer { global.dialog.dismiss() }
        try await Task.sleep(for: .milliseconds(350))
        try capture(global.dialog, page: "global")
        let globalRoot = try XCTUnwrap(global.dialog.panel.contentView)
        let appearance = try XCTUnwrap(descendants(globalRoot).compactMap { $0 as? MetalSegments }.first)
        XCTAssertEqual(appearance.label(forSegment: appearance.selectedSegment), "Dark")
        XCTAssertEqual(global.dialog.buttons.first?.isEnabled, false)
    }
}

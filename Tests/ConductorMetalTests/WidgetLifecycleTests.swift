import AppKit
import XCTest
@testable import ConductorCore
@testable import ConductorMetal

final class WidgetLifecycleTests: XCTestCase {
    @MainActor func testShutdownWaitsForWidgetEvenAfterSheetDismissal() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = folder.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let location = ProjectLocation(root: root, storage: folder.appendingPathComponent("data"))
        try location.requiredSetup()?.initialize()
        let engine = try await ConductorCore.ProjectEngine.open(location)
        addTeardownBlock {
            await engine.shutdown()
            try FileManager.default.removeItem(at: folder)
        }
        let desktop = Desktop()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let script = "print $$ > child.pid\nexec /bin/sleep 30"
        _ = try await engine.widgetTool(["action": "install", "name": "Wait", "icon": "clock", "script": .string(script)], agent: .main)
        let snapshot = await engine.snapshot()
        let widget = try XCTUnwrap(snapshot.state.widgets?.first)
        let marker = location.root.appendingPathComponent("child.pid")
        for dismissed in [false, true] {
            do {
                let panel = WidgetPanel(widget: widget, file: nil, engine: MetalProject(direct: engine))
                desktop.widgetPanel = panel
                panel.show(in: window, review: true) { true }
                panel.run.performClick(nil)
                XCTAssertNotNil(panel.job, panel.caption.stringValue)
            }
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !FileManager.default.fileExists(atPath: marker.path), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            let pid = try XCTUnwrap(Int32(try String(contentsOf: marker).trimmingCharacters(in: .whitespacesAndNewlines)))
            let active = await engine.widgetRuns
            XCTAssertEqual(active.count, 1)
            if dismissed { window.endSheet(try XCTUnwrap(window.attachedSheet)) }
            await desktop.shutDownProject()
            let remaining = await engine.widgetRuns
            XCTAssertTrue(remaining.isEmpty)
            let timeout = ContinuousClock.now.advanced(by: .seconds(2))
            while kill(pid, 0) == 0, ContinuousClock.now < timeout {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(kill(pid, 0), -1)
            try FileManager.default.removeItem(at: marker)
        }
    }
}

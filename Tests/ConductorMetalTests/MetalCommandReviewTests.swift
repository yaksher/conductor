import AppKit
import XCTest
@testable import ConductorCore
@testable import ConductorMetal

final class MetalCommandReviewTests: XCTestCase {
    func testDirectoryMustBeLocalReadableAsOneLineAndStillExist() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        XCTAssertEqual(MetalCommand.checkedDirectory(root), root.resolvingSymlinksInPath())
        XCTAssertNil(MetalCommand.checkedDirectory(URL(string: "https://example.invalid")!))
        let file = root.appendingPathComponent("file")
        try Data().write(to: file)
        XCTAssertNil(MetalCommand.checkedDirectory(file))
        for suffix in ["missing", "line\nbreak", "tab\there", "hidden\u{202e}"] {
            let directory = root.appendingPathComponent(suffix, isDirectory: true)
            if suffix != "missing" { try manager.createDirectory(at: directory, withIntermediateDirectories: false) }
            XCTAssertNil(MetalCommand.checkedDirectory(directory))
        }
    }

    @MainActor func testNoImplicitRunAndStaleConfirmationDenied() async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let command = LocalCommand(source: "print example", directory: root, agentID: nil)
        let sheet = WidgetPanel(command: command)
        sheet.show(in: window, review: false) { false }
        XCTAssertNil(sheet.job)
        XCTAssertEqual(sheet.text.string, command.source)
        XCTAssertFalse(sheet.text.isEditable)
        XCTAssertEqual(sheet.run.keyEquivalent, "")
        sheet.run.performClick(nil)
        XCTAssertNil(sheet.job)
        XCTAssertFalse(sheet.run.isEnabled)
        XCTAssertTrue(sheet.caption.stringValue.contains("no longer available"))
        await sheet.cancelAndWait()
    }

    @MainActor func testPlainCommandUsesBoundedOutputAndReportsExitStatus() async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let command = LocalCommand(source: "printf '%070000d' 1; exit 7", directory: root, agentID: nil)
        let sheet = WidgetPanel(command: command)
        sheet.show(in: window, review: true) { true }
        sheet.run.performClick(nil)
        let job = try XCTUnwrap(sheet.job)
        await job.value
        XCTAssertTrue(sheet.text.string.contains("first 64 KiB"))
        XCTAssertEqual(sheet.caption.stringValue, "Exited with status 7")
        await sheet.cancelAndWait()
    }

    @MainActor func testShutdownCancelsAndWaitsForPlainCommand() async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let command = LocalCommand(source: "exec /bin/sleep 10", directory: root, agentID: nil)
        let sheet = WidgetPanel(command: command)
        sheet.show(in: window, review: true) { true }
        sheet.run.performClick(nil)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNotNil(sheet.job)
        await sheet.cancelAndWait()
        XCTAssertNil(sheet.job)
        XCTAssertEqual(sheet.caption.stringValue, "Cancelled")
    }

    @MainActor func testDiffHighlightPreservesUnicodeAndLineBoundaries() {
        let diff = "📦 résumé\r\n+🟢\n-minus\n@@ hunk"
        let highlighted = MetalInspectorChanges.highlight(diff)
        XCTAssertEqual(highlighted.string, diff)
        for (marker, color) in [("+", NSColor.systemGreen), ("-", .systemRed), ("@@", .systemTeal)] {
            let index = (diff as NSString).range(of: marker).location
            XCTAssertEqual(highlighted.attribute(.foregroundColor, at: index, effectiveRange: nil) as? NSColor, color)
        }
    }
}

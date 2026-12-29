import AppKit
import Metal
import XCTest
@testable import ConductorMetal

final class MetalSheetTests: XCTestCase {
    @MainActor func testAttachedSheetAndNestedConfirmation() async throws {
        _ = NSApplication.shared
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal unavailable") }
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 800, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.alphaValue = 0
        window.orderFront(nil)
        defer { window.orderOut(nil) }

        let form = Dialog("Edit schedule", "Review your changes before saving.", icon: "clock")
        let field = form.field("Title", "Weekly review")
        let editor = form.text("Summarize completed tasks.", edit: true, height: 80)
        let date = form.date(Date(timeIntervalSince1970: 1_800_000_000))
        let enabled = form.check("Enabled", on: true)
        let schedule = form.picker(["Daily", "Weekly"], selected: 1)
        let ended = expectation(description: "outer sheet dismissed")
        form.present(["Save"], parent: window) { choice in
            XCTAssertNil(choice)
            ended.fulfill()
        }
        defer { form.dismiss() }
        XCTAssertTrue(window.attachedSheet === form.panel)
        XCTAssertTrue(field is MetalField)
        XCTAssertTrue(enabled is MetalButton)
        XCTAssertTrue(schedule is MetalPicker)
        XCTAssertFalse(editor.drawsBackground)
        let stepper = try XCTUnwrap(date.superview?.subviews.compactMap { $0 as? MetalStepper }.first)
        let before = date.dateValue
        stepper.integerValue = 1
        XCTAssertTrue(stepper.sendAction(stepper.action, to: stepper.target))
        XCTAssertNotEqual(date.dateValue, before)
        XCTAssertTrue(form.panel.makeFirstResponder(editor))
        editor.insertText(" Draft", replacementRange: NSRange(location: editor.string.utf16.count, length: 0))
        for mode in [NSAppearance.Name.darkAqua, .aqua] {
            form.panel.appearance = NSAppearance(named: mode)
            try capture(form, name: mode == .darkAqua ? "form-dark" : "form-light")
        }

        let child = Dialog("Discard changes?", "This will clear the draft.", icon: "exclamationmark.triangle")
        let returned = expectation(description: "nested sheet dismissed")
        child.present(["Discard"], close: "Keep editing", cautious: true, parent: window) { choice in
            XCTAssertNil(choice)
            returned.fulfill()
        }
        defer { child.dismiss() }
        XCTAssertTrue(form.panel.attachedSheet === child.panel)
        XCTAssertNil(child.panel.defaultButtonCell)
        try capture(child, name: "confirmation")
        form.buttons.first?.performClick(nil)
        form.panel.cancelOperation(nil)
        XCTAssertTrue(window.attachedSheet === form.panel)
        child.buttons.last?.performClick(nil)
        await fulfillment(of: [returned], timeout: 3)
        XCTAssertTrue(window.attachedSheet === form.panel)
        XCTAssertEqual(editor.string, "Summarize completed tasks. Draft")
        XCTAssertEqual(schedule.indexOfSelectedItem, 1)
        form.buttons.last?.performClick(nil)
        await fulfillment(of: [ended], timeout: 3)
    }

    @MainActor private func capture(_ dialog: Dialog, name: String) throws {
        let root = try XCTUnwrap(dialog.panel.contentView as? MetalSheetBackground)
        root.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(MetalChrome.snapshot(in: root))
        let primary = try XCTUnwrap(dialog.buttons.first)
        XCTAssertTrue(primary.superview === root)
        XCTAssertTrue(root.bounds.contains(primary.frame))
        // Sample well inside the button, clear of its rounded corner and label.
        let scale = CGFloat(bitmap.pixelsWide) / root.bounds.width
        let x = Int((primary.frame.minX + 6) * scale)
        let y = Int(primary.frame.midY * scale)
        let bytes = try XCTUnwrap(bitmap.bitmapData)
        let pixel = bytes.advanced(by: y * bitmap.bytesPerRow + x * 4)
        let rgb = Int(pixel[0]) << 16 | Int(pixel[1]) << 8 | Int(pixel[2])
        let night = root.effectiveAppearance.isDark
        XCTAssertTrue([accent, MetalColor.hover].contains { $0.rgb(dark: night) == rgb },
                      "Missing primary button in GPU readback (RGB \(String(rgb, radix: 16)))")

        if let folder = ProcessInfo.processInfo.environment["CONDUCTOR_CAPTURE_DIR"] {
            let url = URL(fileURLWithPath: folder)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                .write(to: url.appending(path: "sheet-\(name)-gpu.png"))
        }
    }
}

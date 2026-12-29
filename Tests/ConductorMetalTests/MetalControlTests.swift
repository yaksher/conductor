import MetalKit
import XCTest
@testable import ConductorMetal

final class MetalControlTests: XCTestCase {
    @MainActor func testSharedDrawableAndControlStateAtBothScales() async throws {
        _ = NSApplication.shared
        guard let canvas = MetalChrome.canvas else { throw XCTSkip("Metal unavailable") }
        let window = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 360, height: 160),
                             styleMask: [.titled], backing: .buffered, defer: false)
        let root = try XCTUnwrap(window.contentView)
        let check = MetalButton(checkboxWithTitle: "Enable", target: nil, action: nil)
        check.frame = CGRect(x: 10, y: 120, width: 110, height: 26)
        root.addSubview(check)
        let slider = MetalSlider(frame: CGRect(x: 10, y: 70, width: 170, height: 24))
        slider.doubleValue = 0.5
        root.addSubview(slider)
        let field = MetalSecureField(frame: CGRect(x: 10, y: 20, width: 170, height: 28))
        root.addSubview(field)
        MetalChrome.install(in: root)
        MetalChrome.install(in: root)
        let surfaces = root.subviews.compactMap { $0 as? MetalChrome }
        XCTAssertEqual(surfaces.count, 1)
        let surface = try XCTUnwrap(surfaces.first)
        XCTAssertTrue(surface.isPaused)
        XCTAssertNil(surface.hitTest(.zero))
        window.alphaValue = 0
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        let before = canvas.frame
        surface.draw()
        XCTAssertGreaterThan(canvas.frame, before)
        for scale: CGFloat in [1, 2] {
            func capture() throws -> Data {
                let bitmap = try XCTUnwrap(MetalChrome.snapshot(in: root, scale: scale))
                XCTAssertEqual(bitmap.pixelsWide, Int(root.bounds.width * scale))
                return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            }
            check.isEnabled = true
            check.state = .off
            let unchecked = try capture()
            check.performClick(nil)
            XCTAssertEqual(check.state, .on)
            let checked = try capture()
            XCTAssertFalse(checked == unchecked)
            check.isEnabled = false
            let disabled = try capture()
            XCTAssertFalse(checked == disabled)
            field.stringValue += "private"
            XCTAssertTrue(try capture() == disabled, "Secure input must never reach the shared label cache")
        }
        window.setContentSize(CGSize(width: 410, height: 200))
        XCTAssertEqual(surface.frame.size, root.bounds.size)
    }
}

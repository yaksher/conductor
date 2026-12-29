import AppKit
import XCTest
@testable import ConductorMetal

final class MetalMenuTests: XCTestCase {
    @MainActor func testSearchSkipsUnavailableRowsAndWraps() {
        let rows = MetalMenuRows(["✓  Éclair", "", "Eagle", "East"], checked: [], disabled: [1, 2], separators: [1])
        XCTAssertEqual(rows.next(after: nil, direction: 1, matching: "ec"), 0)
        XCTAssertEqual(rows.next(after: 0, direction: 1, matching: "ea"), 3)
        XCTAssertEqual(rows.next(after: 0, direction: -1), 3)
        XCTAssertEqual(rows.next(after: 3, direction: 1), 0)
        XCTAssertNil(rows.next(after: nil, direction: 1, matching: "eag"))
        XCTAssertEqual(rows.offsets[2] - rows.offsets[1], 9)
    }

    @MainActor func testLongListPlacementOnSecondaryDisplay() {
        let rows = MetalMenuRows(Array(repeating: "Example", count: 100), checked: [], disabled: [], separators: [])
        let visible = CGRect(x: -980, y: -50, width: 980, height: 600)
        let anchor = CGRect(x: -110, y: 100, width: 100, height: 28)
        let frame = MetalMenu.placement(for: rows, anchor: anchor, visible: visible)
        XCTAssertTrue(visible.contains(frame))
        XCTAssertGreaterThan(frame.minY, anchor.maxY)
        XCTAssertLessThan(frame.height, rows.height)
    }

    @MainActor func testKeyboardSelectionAndDismissal() async throws {
        _ = NSApplication.shared
        guard let canvas = MetalChrome.canvas else { throw XCTSkip("Metal unavailable") }
        func track(_ keys: [(UInt16, String)]) throws -> Int? {
            let list = MetalMenuList(frame: CGRect(x: 0, y: 0, width: 200, height: 70), device: canvas.device)
            list.isPaused = true
            list.rows = MetalMenuRows(["Default", "Unavailable", "Low", "High"],
                                      checked: [0], disabled: [1], separators: [])
            list.canvas = canvas
            list.prepare()
            for (code, text) in keys {
                let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                    timestamp: 1, windowNumber: 0, context: nil, characters: text,
                    charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
                XCTAssertTrue(list.handle(event))
            }
            XCTAssertTrue(list.finished)
            return list.result
        }
        XCTAssertEqual(try track([(125, ""), (36, "")]), 2)
        XCTAssertEqual(try track([(4, "h"), (34, "i"), (36, "")]), 3)
        XCTAssertEqual(try track([(119, ""), (49, "")]), 3)
        XCTAssertNil(try track([(126, ""), (53, "")]))
    }
}

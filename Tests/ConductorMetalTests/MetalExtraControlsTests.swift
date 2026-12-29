import AppKit
import XCTest
@testable import ConductorMetal

final class MetalExtraControlsTests: XCTestCase {
    @MainActor func testSetupControlsRetainFileSelection() async throws {
        _ = NSApplication.shared
        let paths = ["Sources/main.swift", "Documentation/Notes.md"]
        let files = MetalSetupFiles(paths)
        let bulk = files.subviews.compactMap { $0 as? MetalButton }
        XCTAssertEqual(bulk.map(\.title), ["Select all", "Clear"])
        let scroll = try XCTUnwrap(files.subviews.compactMap { $0 as? NSScrollView }.first)
        XCTAssertFalse(scroll.drawsBackground)
        let table = try XCTUnwrap(scroll.documentView as? NSTableView)
        XCTAssertEqual(table.backgroundColor, NSColor.clear)
        try XCTUnwrap(bulk.first).performClick(nil)
        XCTAssertEqual(files.selected, Set(paths))
        let row = try XCTUnwrap(files.tableView(table, viewFor: nil, row: 0) as? MetalButton)
        XCTAssertEqual(row.toolTip, paths[0])
        XCTAssertEqual(row.state, .on)
        row.performClick(nil)
        XCTAssertEqual(files.selected, [paths[1]])
        try XCTUnwrap(bulk.last).performClick(nil)
        XCTAssertTrue(files.selected.isEmpty)
    }

    @MainActor func testPageSearchKeepsEditorAndCancelButtons() async throws {
        _ = NSApplication.shared
        let pages = MetalPages()
        for field in [pages.boardField, pages.ticketsField] {
            XCTAssertTrue(field.delegate === pages)
            XCTAssertTrue(field.isEditable)
            XCTAssertFalse(field.isBezeled)
            XCTAssertFalse(field.drawsBackground)
            field.frame = NSRect(x: 0, y: 0, width: 270, height: 32)
            field.stringValue = "Example"
            let cell = try XCTUnwrap(field.cell as? NSSearchFieldCell)
            XCTAssertNotNil(cell.cancelButtonCell?.action)
            XCTAssertFalse(field.cancelButtonBounds.isEmpty)
            XCTAssertFalse(field.searchButtonBounds.isEmpty)
            XCTAssertFalse(field.searchTextBounds.intersects(field.cancelButtonBounds))
        }
    }
}

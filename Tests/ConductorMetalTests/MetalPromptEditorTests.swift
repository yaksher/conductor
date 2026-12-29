import AppKit
import ConductorCore
import XCTest
@testable import ConductorMetal

final class MetalPromptEditorTests: XCTestCase {
    func testIndependentOrderSharedTextAndUnassignedSelection() throws {
        var library = PromptLibrary()
        library.add(.init(id: "a", name: "Same", text: "  first"), to: [.worker, .coordinator])
        library.add(.init(id: "b", name: "Same", text: "second"), to: [.worker, .coordinator])
        var page = MetalPromptDraft(library: library, role: .worker, selectedID: "b")
        page.move("b", by: -1)
        XCTAssertEqual(page.assigned.map(\.id), ["b", "a"])
        XCTAssertEqual(page.library.assigned(to: .coordinator).map(\.id), ["a", "b"])
        var edited = try XCTUnwrap(page.selected)
        edited.text = "edited"
        page.update(edited)
        XCTAssertEqual(page.library.systemPrompt(for: .worker, standingInstructions: "standing"),
                       "edited\n\n  first\n\nstanding")
        XCTAssertEqual(page.library.systemPrompt(for: .coordinator), "  first\n\nedited")
        page.assign("b", to: .worker, enabled: false)
        XCTAssertEqual(page.selected, edited)
        XCTAssertEqual(page.others, [edited])
        page.previewing = true
        page.assignToCurrentRole("b")
        XCTAssertTrue(page.previewing)
        XCTAssertEqual(page.assigned.map(\.id), ["a", "b"])
        page.remove("b")
        XCTAssertEqual(page.selectedID, "a")
        XCTAssertEqual(page.library.assigned(to: .coordinator).map(\.id), ["a"])
        XCTAssertEqual(library.prompt("b")?.text, "second")
    }

    func testDuplicateAndReplaceWhilePreviewing() throws {
        var page = MetalPromptDraft(library: .defaults, role: .conductor, selectedID: "missing")
        let source = try XCTUnwrap(page.selected)
        page.previewing = true
        page.choose(.worker)
        XCTAssertTrue(page.previewing)
        XCTAssertEqual(page.library, .defaults)
        page.create(copying: source)
        let copy = try XCTUnwrap(page.selected)
        XCTAssertFalse(page.previewing)
        XCTAssertNotEqual(source.id, copy.id)
        XCTAssertEqual(copy.name, source.name + " copy")
        XCTAssertEqual(copy.text, source.text)
        XCTAssertEqual(page.library.roles(for: copy.id), [.worker])
        page.previewing = true
        page.replace(with: PromptLibrary())
        XCTAssertFalse(page.previewing)
        XCTAssertNil(page.selected)
        page.create()
        XCTAssertEqual(page.selected?.name, "New prompt")
        XCTAssertThrowsError(try page.library.validate())
        page.remove(try XCTUnwrap(page.selectedID))
        XCTAssertNil(page.selected)
    }

    func testDefaultsRejectInvalidEditsAndCorruption() throws {
        let suite = "MetalPromptEditorTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var page = MetalPromptDraft(library: .defaults, role: .worker)
        try MetalPromptDefaults.save(page.library, to: defaults)
        page.create()
        XCTAssertThrowsError(try MetalPromptDefaults.save(page.library, to: defaults))
        XCTAssertEqual(MetalPromptDefaults.load(from: defaults), .defaults)
        defaults.set(try JSONEncoder().encode(page.library), forKey: "newProjectPrompts")
        XCTAssertNil(MetalPromptDefaults.load(from: defaults))
        defaults.set(Data([0xff]), forKey: "newProjectPrompts")
        XCTAssertNil(MetalPromptDefaults.load(from: defaults))
    }

    @MainActor func testControlsReportEditsAndPreviewWithoutExtraWrites() throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var changes: [PromptLibrary] = []
        let page = MetalPromptEditor(library: PromptLibrary(), standing: "standing", role: .worker,
                                     savedDefaults: nil, pasteboard: board) { changes.append($0) }
        func click(_ title: String) throws {
            let button = try XCTUnwrap(page.subviews.compactMap { $0 as? NSButton }.first { $0.title == title })
            button.performClick(nil)
        }
        try click("New prompt")
        XCTAssertEqual(changes.count, 1)
        let body = try XCTUnwrap(page.subviews.compactMap { ($0 as? NSScrollView)?.documentView as? NSTextView }.first)
        body.string = "instructions"
        body.didChangeText()
        try click("Coordinator")
        XCTAssertEqual(changes.last?.assigned(to: .coordinator).first?.text, "instructions")
        let count = changes.count
        try click("Preview prompt")
        let preview = try XCTUnwrap(page.subviews.compactMap { ($0 as? NSScrollView)?.documentView as? NSTextView }.first)
        XCTAssertFalse(preview.isEditable)
        XCTAssertEqual(preview.string, "instructions\n\nstanding")
        try click("Copy")
        XCTAssertEqual(board.string(forType: .string), preview.string)
        let tabs = try XCTUnwrap(page.subviews.compactMap { $0 as? NSSegmentedControl }.first)
        tabs.selectedSegment = try XCTUnwrap(AgentRole.allCases.firstIndex(of: .subagent))
        XCTAssertTrue(tabs.sendAction(tabs.action, to: tabs.target))
        let unassigned = try XCTUnwrap(page.subviews.compactMap { ($0 as? NSScrollView)?.documentView as? NSTextView }.first)
        XCTAssertEqual(unassigned.string, "standing")
        try click("Edit prompts")
        XCTAssertEqual(changes.count, count)
    }
}

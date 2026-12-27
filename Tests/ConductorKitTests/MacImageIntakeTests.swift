import AppKit
import SwiftUI
import XCTest
@testable import ConductorCore
@testable import ConductorKit

final class MacImageIntakeTests: XCTestCase {
    @MainActor
    func testPastedImageReachesImageOnlyProviderInputAndStaysOutOfSideChat() async throws {
        let fixture = try await MacImageFixture.make()
        addTeardownBlock {
            await fixture.project.engine.shutdown()
            await fixture.cleanUp()
        }
        let project = fixture.project
        let bytes = try fixture.png()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.declareTypes([.png], owner: nil)
        guard board.setData(bytes, forType: .png) else { throw XCTSkip("No pasteboard service in this sandbox") }
        XCTAssertEqual(board.data(forType: .png), bytes)

        let chat = SideChat(title: "Separate chat", context: "", approvalID: nil, model: .init())
        project.sideChats.show(chat.id)
        let sideDraft = try XCTUnwrap(project.sideChats.drafts[chat.id])
        sideDraft.text = "Private side draft"
        let side = fixture.host(SideChatPanel(project: project, chat: chat, draft: sideDraft))
        let sideEditor = try XCTUnwrap(fixture.editor(in: side))
        XCTAssertFalse(sideEditor.readSelection(from: board))
        XCTAssertEqual(sideDraft.text, "Private side draft")
        XCTAssertTrue(sideDraft.files.isEmpty)
        XCTAssertTrue(project.draft.files.isEmpty)

        let main = fixture.host(Composer(project: project))
        let mainEditor = try XCTUnwrap(fixture.editor(in: main))
        XCTAssertTrue(mainEditor.readSelection(from: board))
        try await fixture.wait("the pasted PNG to attach") {
            project.draft.files.count == 1 || project.error != nil
        }
        XCTAssertNil(project.error)
        let pasted = try XCTUnwrap(project.draft.files.first)
        XCTAssertEqual(pasted.deletingLastPathComponent().lastPathComponent, "Attachments")
        XCTAssertEqual(try Data(contentsOf: pasted), bytes)
        XCTAssertTrue(project.draft.text.isEmpty)
        await Task.yield()
        main.layoutSubtreeIfNeeded()
        try XCTUnwrap(fixture.editor(in: main)?.submit)(false)
        try await fixture.waitForQueuedMessage()
        try await fixture.assertDelivery(text: "", files: [pasted])
        XCTAssertFalse(project.draft.canSend)
        XCTAssertEqual(sideDraft.text, "Private side draft")
        XCTAssertTrue(sideDraft.files.isEmpty)
    }

    @MainActor
    func testPickerSelectionPreviewsAndSendsImageWithText() async throws {
        let fixture = try await MacImageFixture.make()
        addTeardownBlock {
            await fixture.project.engine.shutdown()
            await fixture.cleanUp()
        }
        let project = fixture.project
        let image = try fixture.image(named: "Selected image.png")
        let host = fixture.host(Composer(project: project))
        // NSOpenPanel hands its URL selection to this draft entry point.
        XCTAssertTrue(project.draft.addAttachments([image]))
        let artifact = try XCTUnwrap(ProjectArtifact(selectedFile: image))
        let preview = await LocalMedia.shared.preview(artifact, pixels: 80)
        XCTAssertNotNil(preview.image)
        XCTAssertNil(preview.failure)

        project.draft.text = "Compare the colors"
        await Task.yield()
        host.layoutSubtreeIfNeeded()
        try XCTUnwrap(fixture.editor(in: host)?.submit)(false)
        try await fixture.waitForQueuedMessage()
        try await fixture.assertDelivery(text: "Compare the colors", files: [image])
        XCTAssertFalse(project.draft.canSend)
    }

    @MainActor
    func testAttachmentPreviewAndRemoveControls() async throws {
        let fixture = try await MacImageFixture.make()
        addTeardownBlock {
            await fixture.project.engine.shutdown()
            await fixture.cleanUp()
        }
        let project = fixture.project
        let keep = try fixture.image(named: "Keep this.png")
        let remove = try fixture.image(named: "Remove this.png")
        let host = fixture.host(Composer(project: project))
        fixture.window.makeKeyAndOrderFront(nil)
        do {
            try await fixture.wait { !(host.accessibilityChildren() ?? []).isEmpty }
        } catch is ConductorError {
            throw XCTSkip("SwiftUI accessibility tree is unavailable in this session")
        }
        XCTAssertTrue(project.draft.addAttachments([keep, remove]))
        let expandLabel = "Expand \(remove.lastPathComponent)"
        try await fixture.wait {
            host.layoutSubtreeIfNeeded()
            return fixture.element(named: expandLabel, in: host)?.isAccessibilityEnabled() == true
        }
        let preview = try XCTUnwrap(fixture.element(named: expandLabel, in: host))
        XCTAssertTrue(preview.accessibilityPerformPress())
        try await fixture.wait {
            guard let sheet = fixture.window.attachedSheet else { return false }
            return sheet.isVisible && sheet.sheetParent === fixture.window
        }
        let sheet = try XCTUnwrap(fixture.window.attachedSheet)
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: sheet.windowNumber,
            context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        sheet.sendEvent(escape)
        try await fixture.wait { fixture.window.sheets.isEmpty }
        let removeButton = try XCTUnwrap(fixture.element(named: "Remove \(remove.lastPathComponent)", in: host))
        XCTAssertTrue(removeButton.accessibilityPerformPress())
        try await fixture.wait { project.draft.files == [keep] }
        try XCTUnwrap(fixture.editor(in: host)?.submit)(false)
        try await fixture.waitForQueuedMessage()
        try await fixture.assertDelivery(text: "", files: [keep])
    }
}

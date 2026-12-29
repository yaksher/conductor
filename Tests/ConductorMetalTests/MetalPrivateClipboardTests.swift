import AppKit
import XCTest
@testable import ConductorMetal

@MainActor
final class MetalPrivateClipboardTests: XCTestCase {
    func testTerminationClearsOnlyAnUnchangedPrivateCopy() throws {
        guard let board = NSPasteboard.withUniqueName() as NSPasteboard? else { throw XCTSkip("No private pasteboard service") }
        defer { board.releaseGlobally() }
        let center = NotificationCenter()
        let clipboard = MetalPrivateClipboard(board: board, notifications: center)
        guard clipboard.copy("fixture invite") else { throw XCTSkip("No private pasteboard service") }
        XCTAssertEqual(board.string(forType: .string), "fixture invite")
        XCTAssertTrue(board.types?.contains(.init("org.nspasteboard.ConcealedType")) == true)
        XCTAssertTrue(board.types?.contains(.init("org.nspasteboard.TransientType")) == true)
        center.post(name: NSApplication.willTerminateNotification, object: nil)
        XCTAssertNil(board.string(forType: .string))

        XCTAssertTrue(clipboard.copy("fixture code"))
        board.clearContents()
        XCTAssertTrue(board.setString("newer copy", forType: .string))
        center.post(name: NSApplication.willTerminateNotification, object: nil)
        XCTAssertEqual(board.string(forType: .string), "newer copy")
    }

    func testPrivateCopyStillExpiresWhileRunning() async throws {
        guard let board = NSPasteboard.withUniqueName() as NSPasteboard? else { throw XCTSkip("No private pasteboard service") }
        defer { board.releaseGlobally() }
        let clipboard = MetalPrivateClipboard(board: board, notifications: NotificationCenter(), lifetime: .milliseconds(30))
        defer { withExtendedLifetime(clipboard) {} }
        guard clipboard.copy("fixture invite") else { throw XCTSkip("No private pasteboard service") }
        let deadline = ContinuousClock.now + .seconds(3)
        while board.string(forType: .string) != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(board.string(forType: .string))
    }
}

extension MetalPrivateClipboardTests {
    private final class MemoryBoard: MetalPrivatePasteboard {
        var changeCount = 0
        var item: NSPasteboardItem?

        @discardableResult func clearContents() -> Int {
            item = nil
            changeCount += 1
            return changeCount
        }

        func writeObjects(_ objects: [NSPasteboardWriting]) -> Bool {
            item = objects.first as? NSPasteboardItem
            return item != nil
        }
    }

    func testPrivateItemExpiryAndReplacementWithoutPasteboardService() async throws {
        let board = MemoryBoard()
        let center = NotificationCenter()
        let clipboard = MetalPrivateClipboard(board: board, notifications: center, lifetime: .milliseconds(20))
        XCTAssertTrue(clipboard.copy("fixture"))
        XCTAssertEqual(board.item?.string(forType: .string), "fixture")
        XCTAssertNotNil(board.item?.data(forType: .init("org.nspasteboard.TransientType")))
        XCTAssertNotNil(board.item?.data(forType: .init("org.nspasteboard.ConcealedType")))
        let deadline = ContinuousClock.now + .seconds(2)
        while board.item != nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(board.item)
        XCTAssertTrue(clipboard.copy("fixture 2"))
        center.post(name: NSApplication.willTerminateNotification, object: nil)
        XCTAssertNil(board.item)
        XCTAssertTrue(clipboard.copy("fixture 3"))
        let newer = NSPasteboardItem()
        board.clearContents()
        XCTAssertTrue(board.writeObjects([newer]))
        try await Task.sleep(for: .milliseconds(50))
        center.post(name: NSApplication.willTerminateNotification, object: nil)
        XCTAssertTrue(board.item === newer)
    }
}

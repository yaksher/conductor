import AppKit
import XCTest
@testable import ConductorKit

@MainActor
final class PrivateClipboardTests: XCTestCase {
    func testTerminationClearsOnlyAnUnchangedPrivateCopy() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let center = NotificationCenter()
        let clipboard = PrivateClipboard(board: board, notifications: center)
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
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let clipboard = PrivateClipboard(board: board, notifications: NotificationCenter(), lifetime: .milliseconds(30))
        defer { withExtendedLifetime(clipboard) {} }
        guard clipboard.copy("fixture invite") else { throw XCTSkip("No private pasteboard service") }
        let deadline = ContinuousClock.now + .seconds(3)
        while board.string(forType: .string) != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(board.string(forType: .string))
    }
}

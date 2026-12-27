import AppKit
import SwiftUI
import XCTest
@testable import ConductorKit

final class TranscriptScrollTests: XCTestCase {
    @MainActor func testFollowingUsesFinalLayoutAndRespectsReadingPosition() async {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let document = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 800))
        scroll.documentView = document
        let observer = ScrollObserver.Observer()
        var following = true
        let binding = Binding(get: { following }, set: { following = $0 })
        observer.update(binding)
        observer.observe(scroll)
        func settle() async {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        await settle()
        XCTAssertEqual(scroll.contentView.bounds.maxY, 800, accuracy: 0.5)
        document.setFrameSize(NSSize(width: 400, height: 900))
        document.setFrameSize(NSSize(width: 400, height: 1050))
        await settle()
        XCTAssertEqual(scroll.contentView.bounds.maxY, 1050, accuracy: 0.5)
        scroll.contentView.setFrameSize(NSSize(width: 400, height: 240))
        await settle()
        XCTAssertEqual(scroll.contentView.bounds.maxY, 1050, accuracy: 0.5)
        document.setFrameSize(NSSize(width: 400, height: 1200))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 200))
        observer.scrolled()
        observer.update(binding)
        await settle()
        XCTAssertFalse(following)
        XCTAssertEqual(scroll.contentView.bounds.minY, 200, accuracy: 0.5)
        following = true
        observer.update(binding)
        await settle()
        XCTAssertEqual(scroll.contentView.bounds.maxY, 1200, accuracy: 0.5)
    }
}

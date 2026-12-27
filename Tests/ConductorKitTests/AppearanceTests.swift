import AppKit
import SwiftUI
import XCTest
@testable import ConductorKit

final class AppearanceTests: XCTestCase {
    @MainActor
    func testAppearanceUpdatesAnExistingWindow() async throws {
        let app = NSApplication.shared
        let original = app.appearance
        defer { app.appearance = original }

        var schemes: [ColorScheme] = []
        let view = NSHostingView(rootView: AppearanceProbe { schemes.append($0) })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }

        for (mode, expected) in [(AppAppearance.dark, ColorScheme.dark), (.light, .light)] {
            app.appearance = mode.nativeAppearance
            for _ in 0..<20 {
                view.layoutSubtreeIfNeeded()
                if schemes.last == expected { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertEqual(window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]),
                           expected == .dark ? .darkAqua : .aqua)
            XCTAssertEqual(schemes.last, expected)
        }

        app.appearance = AppAppearance.system.nativeAppearance
        XCTAssertNil(app.appearance)
    }
}

private struct AppearanceProbe: View {
    @Environment(\.colorScheme) private var scheme
    let report: (ColorScheme) -> Void

    var body: some View {
        Color.canvas.onChange(of: scheme, initial: true) { _, value in report(value) }
    }
}

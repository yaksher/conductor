import AppKit
import SwiftUI
import XCTest
@testable import ConductorCore
@testable import ConductorKit

final class UsageRenderingTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1800000000)

    private var example: AccountSummary {
        var account = AccountSummary()
        account.windows = CodexEventDecoder.windows([
            "primary": ["usedPercent": 78, "windowDurationMins": 300, "resetsAt": 1800001800],
            "secondary": ["usedPercent": 52, "windowDurationMins": 10080, "resetsAt": 1800300000]
        ])
        for i in 0..<12 {
            let date = now.addingTimeInterval(Double(i - 11) * 1200)
            account.windows[0].samples.append(.init(date: date, used: 12 + i * 6, resets: now.addingTimeInterval(1800)))
        }
        return account
    }

    func testChartSplitsAtResetAndGaps() {
        var window = example.windows[0]
        window.samples.append(.init(date: now.addingTimeInterval(1800), used: 3, resets: nil))
        window.samples.append(.init(date: now.addingTimeInterval(86400), used: 10, resets: nil))
        let chart = UsageChart(window: window)
        XCTAssertEqual(chart.points.suffix(3).map(\.segment), [0, 1, 2])
        XCTAssertEqual(window.period, "5h")
        XCTAssertEqual(example.windows.last?.period, "7d")
        XCTAssertTrue(window.resetText(at: now.addingTimeInterval(1801)).contains("awaiting update"))
    }

    @MainActor
    func testNarrowGaugeAndNativeCharts() async throws {
        _ = NSApplication.shared
        let path = ProcessInfo.processInfo.environment["CONDUCTOR_CAPTURE_DIR"]
        var tokens = example
        tokens.tokens = .loaded([16, 0, 21, 9, 6, 14, 4, 12, 8, 3, 2, 21, 23, 13].enumerated().map {
            .init(id: Date(timeIntervalSince1970: Double(20820 + $0.offset) * 86400), count: $0.element * 12345)
        })
        var unavailable = AccountSummary()
        unavailable.tokens = .unavailable
        for (index, account) in [example, tokens, unavailable].enumerated() {
            let content = VStack {
                UsagePanel(account: account, now: now, refresh: {}, settings: {})
                UsageGauge(account: account, now: now).frame(width: 158).background(Color.panel)
            }
            let host = NSHostingView(rootView: content)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 530),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: index == 1 ? .darkAqua : .aqua)
            window.contentView = host
            defer { window.close() }
            window.setContentSize(host.fittingSize)
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.bounds.width, 360, accuracy: 2)
            XCTAssertLessThan(host.bounds.height, 565)
            XCTAssertGreaterThan(host.bounds.height, 300)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            XCTAssertGreaterThan(data.count, 5000)
            if let path {
                try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
                try data.write(to: URL(fileURLWithPath: path).appending(path: "usage-\(index).png"))
            }
        }
    }
}

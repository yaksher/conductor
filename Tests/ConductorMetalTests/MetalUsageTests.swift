import AppKit
import Metal
import XCTest
@testable import ConductorCore
@testable import ConductorMetal

final class MetalUsageTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1800000000)

    private var example: AccountSummary {
        var account = AccountSummary()
        account.limitsUpdated = now
        account.windows = CodexEventDecoder.windows([
            "primary": ["usedPercent": 78, "windowDurationMins": 300, "resetsAt": 1800001800],
            "secondary": ["usedPercent": 52, "windowDurationMins": 10080, "resetsAt": 1800300000]
        ])
        for index in 0..<12 {
            let date = now.addingTimeInterval(Double(index-11)*1200)
            account.windows[0].samples.append(.init(date: date, used: 12+index*6, resets: now.addingTimeInterval(1800)))
        }
        return account
    }

    private var tokens: AccountSummary {
        var account = example
        account.tokens = .loaded([16, 0, 21, 9, 6, 14, 4, 12, 8, 3, 2, 21, 23, 13].enumerated().map {
            .init(id: Date(timeIntervalSince1970: Double(20820+$0.offset)*86400), count: $0.element*12345)
        })
        return account
    }

    func testLimitBoundariesAndLabels() {
        var window = example.windows[0]
        window.samples.append(.init(date: now.addingTimeInterval(1800), used: 3, resets: nil))
        window.samples.append(.init(date: now.addingTimeInterval(86400), used: 10, resets: nil))
        window.samples.append(.init(date: now.addingTimeInterval(86500), used: 4, resets: .distantFuture))
        let chart = MetalUsageChart(window: window)
        XCTAssertEqual(chart.points.suffix(4).map(\.segment), [0, 1, 2, 3])
        XCTAssertEqual(chart.maximum, 100)
        XCTAssertEqual(chart.title, "Codex · 5h")
        XCTAssertEqual(example.windows.last?.usagePeriod, "7d")
        XCTAssertEqual(window.usageReset(now.addingTimeInterval(1800)), "Reset time passed · awaiting update")
        XCTAssertEqual(chart.focus(nil), 14)
        XCTAssertEqual(chart.focus(0), 0)
    }

    func testSelectionAndDayCenters() throws {
        var panel = MetalUsagePanel(account: tokens, now: now)
        XCTAssertTrue(panel.daily)
        let days = try XCTUnwrap(panel.chart)
        XCTAssertEqual(days.fraction(days.points[0]), 0.5/14, accuracy: 0.0001)
        XCTAssertEqual(days.focus(1.1/14), 1)
        panel.move(-1)
        XCTAssertEqual(days.focus(panel.cursor), 12)
        panel.select(.row(tokens.windows[1].id))
        XCTAssertNil(panel.cursor)
        XCTAssertFalse(panel.daily)
        XCTAssertEqual(panel.placeholder, "Waiting for a current limit reading.")
        panel.select(.mode(true))
        panel.select(.mode(false))
        XCTAssertEqual(panel.selected?.id, tokens.windows[1].id)
        panel.account.windows = []
        XCTAssertTrue(panel.daily)
        panel.account.tokens = .loaded([])
        XCTAssertNil(panel.chart)
        XCTAssertEqual(panel.placeholder, "No daily token usage reported yet.")
    }

    @MainActor func testPopupTracksGaugeAndDismissesWithSidebar() async throws {
        _ = NSApplication.shared
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let surface = try Surface(canvas: Canvas(device))
        surface.live = true
        surface.projectName = "Offline fixture"
        surface.sideWidth = 220
        surface.snapshot.account = example
        surface.usageState.anchor = CGRect(x: 10, y: 600, width: 168, height: 30)
        let popup = MetalUsagePopup(surface: surface, account: example)
        var requests = [Bool]()
        popup.reload = { requests.append($0) }
        surface.usageState.popup = popup
        surface.layoutUsagePopup()
        XCTAssertTrue(popup.superview === surface)
        XCTAssertEqual(popup.frame.maxY, 593)
        XCTAssertEqual(popup.frame.width, 360)
        surface.usageState.anchor.origin.y += 30
        surface.layoutUsagePopup()
        XCTAssertEqual(popup.frame.maxY, 623)
        XCTAssertEqual(requests, [false])
        surface.snapshot.account?.loadingLimits = true
        surface.layoutUsagePopup()
        surface.snapshot.account?.loadingLimits = false
        surface.layoutUsagePopup()
        XCTAssertEqual(requests, [false, false])
        surface.sideWidth = 0
        surface.layoutUsagePopup()
        XCTAssertNil(popup.superview)
        XCTAssertNil(surface.usageState.popup)
    }

    @MainActor func testUsageVisualFixtures() async throws {
        _ = NSApplication.shared
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let canvas = try Canvas(device)
        var unavailable = AccountSummary()
        unavailable.tokens = .unavailable
        unavailable.limitsFailed = true
        var overflow = example
        overflow.windows += CodexEventDecoder.windows(["primary": ["usedPercent": 99, "resetsAt": 1799999999]], bucket: "other")
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = try XCTUnwrap(NSAppearance(named: name))
            for (index, account) in [example, tokens, unavailable, overflow].enumerated() {
                try await checkPanel(account, index: index, device: device, canvas: canvas, appearance: appearance)
            }
        }
    }

    @MainActor private func checkPanel(_ account: AccountSummary, index: Int, device: MTLDevice,
                                       canvas: Canvas, appearance: NSAppearance) async throws {
        var panel = MetalUsagePanel(account: account, now: now)
        if index == 3 { panel.offset = panel.limit }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 720,
                                                                 height: Int(panel.height)*2, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = [.renderTarget, .shaderRead]
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let command = try XCTUnwrap(canvas.render(texture, scale: 2, appearance: appearance) { panel.draw(canvas) })
        await command.completed()
        XCTAssertNil(command.error)
        XCTAssertEqual(panel.plot.isEmpty, index == 2)
        XCTAssertTrue(panel.hits.contains { $0.1 == .settings })
        XCTAssertEqual(panel.hits.contains { $0.1 == .mode(false) }, index != 2)
        if index == 3 {
            XCTAssertEqual(panel.rows.height, 150)
            XCTAssertTrue(panel.hits.contains { $0.1 == .row(account.windows[2].id) })
        }
        let theme = appearance.isDark ? "dark-" : ""
        try save(texture, name: "metal-usage-\(theme)\(index)")
        guard index < 2 else { return }

        // Render the same two layers as the MTKViews, using the frame computed by the sidebar.
        let desktop = Desktop()
        let surface = Surface(canvas: canvas)
        desktop.view = surface
        surface.frame.size = NSSize(width: 650, height: 560)
        surface.projectName = "Offline fixture"
        surface.live = true
        surface.sidebar = true
        surface.snapshot.account = account
        surface.sideWidth = 220
        let popup = MetalUsagePopup(surface: surface, account: account)
        surface.usageState.popup = popup
        descriptor.width = 1300
        descriptor.height = 1120
        let scene = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let frame = try XCTUnwrap(canvas.render(scene, scale: 2, appearance: appearance) {
            surface.paint()
            canvas.clip = surface.bounds
            canvas.box(popup.frame, .white, 12, image: texture)
        })
        await frame.completed()
        XCTAssertNil(frame.error)
        XCTAssertTrue(popup.superview === surface)
        XCTAssertTrue(surface.bounds.contains(popup.frame))
        XCTAssertEqual(popup.frame.minX, surface.usageState.anchor.minX)
        XCTAssertEqual(popup.frame.maxY + 7, surface.usageState.anchor.minY)
        try save(scene, name: "anchored-\(theme)\(index)")
        popup.panel = panel
        var reloads = [Bool]()
        popup.reload = { reloads.append($0) }
        let refresh = try XCTUnwrap(panel.hits.first { $0.1 == .refresh }?.0)
        let point = popup.convert(CGPoint(x: refresh.midX, y: refresh.midY), to: nil)
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: point,
            modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0,
            clickCount: 1, pressure: 1))
        popup.mouseDown(with: click)
        XCTAssertEqual(reloads, [true])
        await desktop.shutDownProject()
        XCTAssertNil(surface.usageState.popup)
        XCTAssertNil(popup.superview)
    }

    private func save(_ texture: MTLTexture, name: String) throws {
        let bytes = texture.width * 4
        let context = try XCTUnwrap(CGContext(data: nil, width: texture.width, height: texture.height, bitsPerComponent: 8,
                                               bytesPerRow: bytes, space: CGColorSpaceCreateDeviceRGB(),
                                               bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue |
                                                   CGImageAlphaInfo.premultipliedFirst.rawValue))
        texture.getBytes(try XCTUnwrap(context.data), bytesPerRow: bytes, from: MTLRegionMake2D(0,0,texture.width,texture.height), mipmapLevel: 0)
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, 5000)
        if let path = ProcessInfo.processInfo.environment["CONDUCTOR_CAPTURE_DIR"] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            try png.write(to: URL(fileURLWithPath: path).appending(path: "\(name).png"))
        }
    }
}

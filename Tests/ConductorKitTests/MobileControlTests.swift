import AppKit
@testable import ConductorCore
import SwiftUI
import XCTest
@testable import ConductorKit

final class MobileControlTests: XCTestCase {
    @MainActor
    func testProjectListenerAndPrivatePairingSheet() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let location = ProjectLocation(root: root.appendingPathComponent("Orbit"), storage: root.appendingPathComponent("state"))
        try FileManager.default.createDirectory(at: location.root, withIntermediateDirectories: true)
        for arguments in [["init", "-b", "main"], ["commit", "--allow-empty", "-m", "Fixture"]] {
            let git = Process()
            git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            git.currentDirectoryURL = location.root
            git.arguments = ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                             "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgSign=false"] + arguments
            git.standardOutput = FileHandle.nullDevice
            try git.run()
            git.waitUntilExit()
            XCTAssertEqual(git.terminationStatus, 0)
        }
        let engine = try await ProjectEngine.open(location)
        var snapshot = await engine.snapshot()
        let chat = SideChat(title: "Side chat", context: "", approvalID: nil, model: .init())
        snapshot.sideChats = [chat]
        snapshot.state.agents["main"]?.run = Run(message: .init("Review", origin: .conductor))
        let project = ProjectWindow(engine: engine, initial: snapshot)
        let mobile = project.mobile
        defer { mobile.stop() }
        XCTAssertFalse(mobile.running)
        XCTAssertFalse(mobile.allowsApprovals)
        mobile.beginPairing()
        XCTAssertNil(mobile.pairing)

        let sheet = NSHostingView(rootView: MobileControlSheet(project: project))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: sheet.fittingSize),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = sheet
        defer { window.close() }
        @MainActor func render(_ name: String) async throws {
            try await Task.sleep(for: .milliseconds(100))
            sheet.layoutSubtreeIfNeeded()
            XCTAssertLessThanOrEqual(sheet.bounds.width, 752)
            XCTAssertLessThanOrEqual(sheet.bounds.height, 564)
            if let path = ProcessInfo.processInfo.environment["CONDUCTOR_CAPTURE_DIR"] {
                let bitmap = try XCTUnwrap(sheet.bitmapImageRepForCachingDisplay(in: sheet.bounds))
                sheet.cacheDisplay(in: sheet.bounds, to: bitmap)
                let directory = URL(fileURLWithPath: path)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    .write(to: directory.appendingPathComponent(name + ".png"))
            }
        }
        try await render("mobile-setup")
        let address = "https://orbit.example.invalid/"
        await mobile.start(address: address, proxyPort: "0", approvals: true)
        XCTAssertNotNil(mobile.error)
        XCTAssertFalse(mobile.starting)
        XCTAssertFalse(mobile.running)
        XCTAssertFalse(mobile.allowsApprovals)
        // Use only the IPv4 loopback proxy backend. No provider, public host or Keychain is contacted.
        for _ in 0..<3 where !mobile.running {
            await mobile.start(address: address,
                               proxyPort: String(UInt16.random(in: 49152...65535)), approvals: true)
        }
        XCTAssertTrue(mobile.running, mobile.error ?? "")
        XCTAssertTrue(mobile.allowsApprovals)
        XCTAssertEqual(mobile.origin, "https://orbit.example.invalid")
        XCTAssertTrue(mobile.devices.isEmpty)
        try await render("mobile-running")
        // Keep the stream selector, multiplayer and mobile controls reachable
        // at the minimum window width with a side chat open.
        let studio = Studio()
        studio.recent = [location.id]
        studio.projects[location.id] = project
        studio.selected = location.id
        project.showSideChat(chat.id)
        let host = NSHostingView(rootView: StudioView(studio: studio))
        window.contentView = host
        window.setContentSize(NSSize(width: 800, height: 580))
        try await Task.sleep(for: .milliseconds(150))
        host.layoutSubtreeIfNeeded()
        XCTAssertFalse(studio.showingSidebar)
        XCTAssertLessThanOrEqual(host.bounds.width, 800)
        if let path = ProcessInfo.processInfo.environment["CONDUCTOR_CAPTURE_DIR"] {
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: path).appendingPathComponent("side-chat-mobile.png"))
        }
        window.contentView = sheet
        mobile.beginPairing()
        XCTAssertNotNil(mobile.pairing)
        NotificationCenter.default.post(name: NSApplication.willResignActiveNotification, object: NSApp)
        XCTAssertNil(mobile.pairing)
        mobile.beginPairing()
        XCTAssertNotNil(mobile.pairing)
        await engine.disconnectMultiplayer()
        mobile.beginPairing()
        XCTAssertFalse(mobile.running)
        XCTAssertNil(mobile.pairing)
        XCTAssertNotNil(mobile.error)
        mobile.stop()
        XCTAssertFalse(mobile.running)
        XCTAssertFalse(mobile.allowsApprovals)
        XCTAssertNil(mobile.pairing)
        XCTAssertNil(mobile.localPort)
        XCTAssertTrue(mobile.origin.isEmpty)
        await engine.shutdown()
        await mobile.start(address: address, proxyPort: "8787", approvals: false)
        XCTAssertFalse(mobile.running)
        XCTAssertNotNil(mobile.error)
    }
}

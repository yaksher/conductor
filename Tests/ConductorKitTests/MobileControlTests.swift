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
        let client = MobileClient(local: engine)
        let project = ProjectWindow(engine: engine, initial: snapshot, mobileClient: client)
        let mobile = project.mobile
        addTeardownBlock { try? await client.stop() }
        XCTAssertFalse(mobile.running)
        XCTAssertFalse(mobile.allowsApprovals)
        await mobile.beginPairing()?.value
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
        await mobile.beginPairing()?.value
        XCTAssertNotNil(mobile.pairing)
        NotificationCenter.default.post(name: NSApplication.willResignActiveNotification, object: NSApp)
        XCTAssertNil(mobile.pairing)
        let deadline = ContinuousClock.now + .seconds(3)
        while mobile.busy, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let cancelled = try await client.status()
        XCTAssertNil(cancelled.pairingExpiresAt)

        // Detach while issuance is in flight. The code must be revoked even
        // when the management service replies after the window disappears.
        let issuing = try XCTUnwrap(mobile.beginPairing())
        let timedOut = await studio.prepareToDetach(timeout: .zero)
        XCTAssertFalse(timedOut)
        let prepared = await studio.prepareToDetach()
        XCTAssertTrue(prepared)
        await issuing.value
        XCTAssertNil(mobile.pairing)
        // A declined handoff must leave the window usable.
        await mobile.beginPairing()?.value
        XCTAssertNotNil(mobile.pairing)
        let ready = await studio.prepareToDetach()
        XCTAssertTrue(ready)
        studio.detach()
        let detached = try await client.status()
        XCTAssertTrue(detached.running)
        XCTAssertNil(detached.pairingExpiresAt)
        let resumed = ProjectMobileControl(client: client)
        await resumed.refresh()
        XCTAssertTrue(resumed.running)
        XCTAssertTrue(resumed.allowsApprovals)
        XCTAssertEqual(resumed.origin, mobile.origin)
        XCTAssertEqual(resumed.localPort, mobile.localPort)
        await resumed.beginPairing()?.value
        XCTAssertNotNil(resumed.pairing)
        await engine.disconnectMultiplayer()
        await resumed.beginPairing()?.value
        XCTAssertFalse(resumed.running)
        XCTAssertNil(resumed.pairing)
        XCTAssertNotNil(resumed.error)
        await resumed.stop()
        XCTAssertFalse(resumed.running)
        XCTAssertFalse(resumed.allowsApprovals)
        XCTAssertNil(resumed.pairing)
        XCTAssertNil(resumed.localPort)
        XCTAssertTrue(resumed.origin.isEmpty)
        await engine.shutdown()
        await resumed.start(address: address, proxyPort: "8787", approvals: false)
        XCTAssertFalse(resumed.running)
        XCTAssertNotNil(resumed.error)
    }
}

import MetalKit
import XCTest
@testable import ConductorCore
@testable import ConductorMetal

final class DesktopTests: XCTestCase {
    @MainActor private func makeDesktop() throws -> Desktop {
        _ = NSApplication.shared
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let desktop = Desktop()
        desktop.view = Surface(canvas: try Canvas(device))
        return desktop
    }

    @MainActor private func waitForQuitUI(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(ready())
    }

    @MainActor func testQuitAndWindowCloseProtectDraftAndAllowRetry() async throws {
        let desktop = try makeDesktop()
        let window = Desktop.makeWindow(for: desktop.view)
        desktop.window = window
        window.alphaValue = 0
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        desktop.view.input.string = "unsent"
        for close in [false, true] {
            if close { XCTAssertFalse(desktop.windowShouldClose(window)) }
            else { desktop.requestQuit(nil) }
            XCTAssertEqual(desktop.applicationShouldTerminate(.shared), .terminateCancel)
            try await waitForQuitUI { window.attachedSheet != nil }
            let sheet = try XCTUnwrap(window.attachedSheet)
            XCTAssertEqual(sheet.title, "Discard unsent messages?")
            XCTAssertNil(sheet.defaultButtonCell)
            XCTAssertFalse(desktop.view.input.isEditable)
            if close { sheet.performClose(nil) }
            else { sheet.cancelOperation(nil) }
            try await waitForQuitUI { !desktop.view.loading && window.attachedSheet == nil }
            XCTAssertTrue(desktop.view.input.isEditable)
            XCTAssertEqual(desktop.view.input.string, "unsent")
        }

        let finished = expectation(description: "approved quit")
        XCTAssertEqual(desktop.beginQuit { approved in
            XCTAssertTrue(approved)
            finished.fulfill()
        }, .terminateLater)
        try await waitForQuitUI { window.attachedSheet != nil }
        let buttons = window.attachedSheet?.contentView?.subviews.compactMap { $0 as? NSButton }
        try XCTUnwrap(buttons?.first { $0.title == "Discard and Quit" }).performClick(nil)
        await fulfillment(of: [finished], timeout: 3)
        XCTAssertEqual(desktop.applicationShouldTerminate(.shared), .terminateNow)
    }

    @MainActor func testInterruptionChoicesRemainAccessible() async throws {
        let desktop = try makeDesktop()
        let window = Desktop.makeWindow(for: desktop.view)
        desktop.window = window
        window.alphaValue = 0
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        for choice in [Desktop.InterruptionChoice.register, .loginItems, .stop] {
            let finished = expectation(description: "interruption response")
            Task {
                let selected = await desktop.reviewInterruption(needsApproval: choice == .loginItems,
                                                                canRegister: choice == .register, explanation: nil)
                XCTAssertEqual(selected, choice)
                finished.fulfill()
            }
            try await waitForQuitUI { window.attachedSheet != nil }
            let sheet = try XCTUnwrap(window.attachedSheet)
            let buttons = try XCTUnwrap(sheet.contentView).subviews.compactMap { $0 as? NSButton }
            XCTAssertTrue(buttons.contains { $0.title == "Cancel" })
            XCTAssertTrue(buttons.contains { $0.title == "Stop and Quit" })
            XCTAssertNil(sheet.defaultButtonCell)
            try XCTUnwrap(buttons.first { $0.title == choice.rawValue }).performClick(nil)
            await fulfillment(of: [finished], timeout: 3)
        }
    }

    @MainActor func testCreationBlocksQuitBeforeAndDuringAsyncWork() async throws {
        let desktop = try makeDesktop()
        let (gate, release) = AsyncStream<Void>.makeStream()
        let started = expectation(description: "Creating worktree")
        let completed = expectation(description: "Finishing creation")
        defer { release.finish() }
        desktop.run(creatingAgent: true) {
            started.fulfill()
            for await _ in gate {}
            completed.fulfill()
            throw ConductorError("Creation failed")
        }
        XCTAssertEqual(desktop.applicationShouldTerminate(.shared), .terminateCancel)
        await fulfillment(of: [started], timeout: 3)
        XCTAssertEqual(desktop.applicationShouldTerminate(.shared), .terminateCancel)
        release.finish()
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertEqual(desktop.applicationShouldTerminate(.shared), .terminateNow)
    }

    @MainActor func testLocalSessionReleasesWriterWithoutConnectingProvider() async throws {
        let desktop = try makeDesktop()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let root = folder.appendingPathComponent("checkout")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let location = ProjectLocation(root: root, storage: folder.appendingPathComponent("state"))
        try location.requiredSetup()?.initialize()
        do {
            let live = Session(desktop, direct: try await ConductorCore.ProjectEngine.open(location))
            XCTAssertNotNil(live.engine)
            XCTAssertThrowsError(try ProjectJournal(storage: location.storage))
            let reader = try await Session(desktop, location: location, history: true)
            let state = try await reader.snapshot()
            XCTAssertEqual(state.state.conductor.id, Agent.mainID)
            await reader.shutdown()
            await live.shutdown()
        }
        let reopened = Session(desktop, direct: try await ConductorCore.ProjectEngine.open(location))
        await reopened.shutdown()
    }

    @MainActor func testDemoAndReadOnlyPagesBesideWriter() async throws {
        let desktop = try makeDesktop()
        let view = try XCTUnwrap(desktop.view)
        view.loadSample()
        XCTAssertEqual(view.items.items.count, 10_000)
        XCTAssertFalse(view.editable)
        view.sample = false
        view.preview = true
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let location = ProjectLocation(root: folder, storage: folder.appendingPathComponent("state"))
        let writer = try ProjectJournal(storage: location.storage)
        try writer.save(ProjectState())
        for i in 1...110 {
            try writer.put(TranscriptItem(id: "row-\(i)", agentID: Agent.mainID, kind: .user, text: "Message \(i)"))
        }
        let hidden = try writer.put(TranscriptItem(id: "tool", agentID: Agent.mainID, kind: .tool, text: "Tool"))
        let session = try await Session(desktop, location: location, history: true)
        XCTAssertNil(session.engine)
        XCTAssertFalse(view.editable)
        func waitForRows(_ count: Int) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while view.items.items.count != count, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(view.items.items.count, count)
        }
        session.start(try await session.snapshot())
        try await waitForRows(100)
        XCTAssertEqual(view.items.items.last?.id, "row-110")
        session.loadPage(earlier: true)
        try await waitForRows(110)
        XCTAssertEqual(view.items.items.first?.id, "row-1")
        view.filtered = false
        session.reload()
        try await waitForRows(100)
        XCTAssertEqual(view.items.items.last?.id, hidden.id)
        try writer.deleteMessage(hidden)
        session.reload()
        try await waitForRows(100)
        XCTAssertEqual(view.items.items.last?.id, "row-110")
        await session.shutdown()
    }
}

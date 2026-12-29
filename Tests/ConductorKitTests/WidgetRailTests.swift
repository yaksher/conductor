import Foundation
import XCTest
@testable import ConductorCore
@testable import ConductorKit

private actor WidgetLog {
    var text = ""
    func accept(_ output: LocalCommand.Output) { text = String(decoding: output.bytes, as: UTF8.self) }
}

final class WidgetRailTests: XCTestCase {
    func testRailSnapAndFit() {
        XCTAssertEqual(RailMode.fitted(400, requested: nil), .closed)
        XCTAssertEqual(RailMode.fitted(620, requested: nil), .icons)
        XCTAssertEqual(RailMode.fitted(820, requested: nil), .labels)
        XCTAssertEqual(RailMode.fitted(400, requested: .labels), .icons)
        XCTAssertEqual(RailMode.fitted(900, requested: .closed), .closed)
        XCTAssertEqual(RailMode.snap(25), .closed)
        XCTAssertEqual(RailMode.snap(55), .icons)
        XCTAssertEqual(RailMode.snap(120), .labels)
    }

    func testAppInstallerStagesSignedBundleAndRetainsPreviousCopy() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        let apps = root.appendingPathComponent("Applications")
        try manager.createDirectory(at: apps, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let bundle = root.appendingPathComponent("Widget Fixture.app")
        let binary = bundle.appendingPathComponent("Contents/MacOS")
        try manager.createDirectory(at: binary, withIntermediateDirectories: true)
        try manager.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: binary.appendingPathComponent("Fixture"))
        let plist = bundle.appendingPathComponent("Contents/Info.plist")
        let values = ["CFBundleIdentifier": "local.test.widgetfixture", "CFBundleExecutable": "Fixture",
                      "CFBundlePackageType": "APPL", "CFBundleVersion": "1"]
        try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0).write(to: plist)
        let signer = LocalCommand(source: "/usr/bin/codesign -f -s - 'Widget Fixture.app'", directory: root, agentID: nil)
        let signed = try await signer.execute { _ in }
        XCTAssertEqual(signed, 0)
        let source = ProjectWidget.appInstaller.replacingOccurrences(of: "applications=/Applications", with: "applications=$PWD/Applications")
        guard !source.contains("=/Applications") && source.contains("applications=$PWD/Applications") else {
            XCTFail("Expected an isolated destination")
            return
        }
        let command = LocalCommand(source: source, directory: root, agentID: nil)
        let log = WidgetLog()
        let installed = apps.appendingPathComponent(bundle.lastPathComponent)
        for _ in 0..<2 {
            let bridge = WidgetBridge(file: bundle) { _, _ in throw ConductorError("Unexpected tool") }
            let result = try await command.execute(bridge: bridge) { await log.accept($0) }
            let output = await log.text
            XCTAssertEqual(result, 0, output)
            XCTAssertTrue(manager.fileExists(atPath: installed.path))
        }
        let entries = try manager.contentsOfDirectory(at: apps, includingPropertiesForKeys: nil)
        XCTAssertTrue(entries.contains { manager.fileExists(atPath: $0.appendingPathComponent("previous.app").path) })
        let bad = WidgetBridge(file: root) { _, _ in "" }
        let rejected = try await command.execute(bridge: bad) { _ in }
        XCTAssertNotEqual(rejected, 0)
        XCTAssertTrue(manager.fileExists(atPath: installed.path))
    }

    func testScriptBridgeWithDropAndIdleProject() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let location = ProjectLocation(root: folder.appendingPathComponent("checkout"), storage: folder.appendingPathComponent("state"))
        try FileManager.default.createDirectory(at: location.root, withIntermediateDirectories: true)
        try location.requiredSetup()?.initialize()
        let engine = try await ProjectEngine.open(location)
        addTeardownBlock {
            await engine.shutdown()
            try FileManager.default.removeItem(at: folder)
        }
        let script = #"""
        set -e
        print -r -- "$WIDGET_FILE"
        conductor project_memory '{"action":"append","text":"from widget"}'
        if conductor bogus '{}'; then exit 5; fi
        conductor project_memory '{"action":"read"}'
        """#
        _ = try await engine.widgetTool(["action": "install", "name": "Test", "icon": "bolt", "script": .string(script)], agent: .main)
        let snapshot = await engine.snapshot()
        let widget = try XCTUnwrap(snapshot.state.widgets?.first)
        let client = ProjectClient(location: location, initialSnapshot: snapshot, events: engine.events) {
            try await $0.execute(on: engine)
        }
        let command = LocalCommand(source: script, directory: location.root, agentID: nil)
        let log = WidgetLog()
        let file = folder.appendingPathComponent("Build $(echo bad).app")
        let job = Task { try await client.executeWidget(widget, file: file, command: command) { await log.accept($0) } }
        let timeout = Task { try await Task.sleep(for: .seconds(10)); job.cancel() }
        defer { timeout.cancel() }
        let exit = try await job.value
        let output = await log.text
        XCTAssertEqual(exit, 0, output)
        XCTAssertTrue(output.contains(file.path), output)
        XCTAssertTrue(output.contains("from widget"), output)
        let grants = await engine.widgetRuns
        XCTAssertTrue(grants.isEmpty)
    }

    func testDirectEngineWidgetRevokesGrantOnCancellation() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let location = ProjectLocation(root: folder.appendingPathComponent("checkout"), storage: folder.appendingPathComponent("state"))
        try FileManager.default.createDirectory(at: location.root, withIntermediateDirectories: true)
        try location.requiredSetup()?.initialize()
        let engine = try await ProjectEngine.open(location)
        addTeardownBlock {
            await engine.shutdown()
            try FileManager.default.removeItem(at: folder)
        }
        let script = #"""
        set -e
        conductor project_memory '{"action":"read"}'
        print -r -- "$WIDGET_FILE"
        exec /bin/sleep 30
        """#
        _ = try await engine.widgetTool(["action": "install", "name": "Wait", "icon": "clock", "script": .string(script)], agent: .main)
        let snapshot = await engine.snapshot()
        let widget = try XCTUnwrap(snapshot.state.widgets?.first)
        let command = LocalCommand(source: script, directory: location.root, agentID: nil)
        let file = folder.appendingPathComponent("Build $(echo bad).app")
        let log = WidgetLog()
        let job = Task { try await engine.executeWidget(widget, file: file, command: command) { await log.accept($0) } }
        defer { job.cancel() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline {
            if await log.text.contains(file.path) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let output = await log.text
        XCTAssertTrue(output.contains(file.path), output)
        let active = await engine.widgetRuns
        let grant = try XCTUnwrap(active.keys.first)
        job.cancel()
        do {
            _ = try await job.value
            XCTFail("The widget should be cancelled")
        } catch is CancellationError {}
        let remaining = await engine.widgetRuns
        XCTAssertTrue(remaining.isEmpty)
        do {
            _ = try await engine.widgetCall(grant, name: "project_memory", args: ["action": "read"])
            XCTFail("A cancelled widget must lose tool access")
        } catch is ConductorError {}
    }
}

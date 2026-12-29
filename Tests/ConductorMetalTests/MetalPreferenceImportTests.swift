import MetalKit
import XCTest
@testable import ConductorCore
@testable import ConductorMetal

final class MetalPreferenceImportTests: XCTestCase {
    private let source = "test.source." + UUID().uuidString
    private let destination = "test.destination." + UUID().uuidString
    private lazy var defaults = UserDefaults(suiteName: destination)!
    private let project = "/Projects/Atlas.v2 🐾"
    private let other = "/Projects/Other"

    override func tearDown() {
        defaults.removePersistentDomain(forName: source)
        defaults.removePersistentDomain(forName: destination)
        super.tearDown()
    }

    private func launch(_ args: [String] = [], id: String? = "local.conductor.metal") {
        MetalPreferenceImport.onLaunch(bundleID: id, arguments: args, defaults: defaults, sourceDomain: source)
    }

    func testImportAndNoResurrection() throws {
        let cursor = "humanChatRead." + [project, "scope:team", "host", "general"].map { "\($0.utf8.count):\($0)" }.joined()
        let frame = "660 295 1240 820 0 0 2560 1410 "
        var library = PromptLibrary()
        library.add(.init(name: "Planning", text: "Review the requirements."), to: [.conductor])
        let values: [String: Any] = [
            "appAppearance": "light", "newProjectPrompts": try JSONEncoder().encode(library),
            "defaultMaxWorkers": 18, "defaultMaxCoordinators": 6, "defaultMaxSubagents": 11,
            "sidebarWidth": 274.25, "humanChatExpanded": false, cursor: 72, "widgetRail."+project: 2,
            "NSWindow Frame project": frame, "recentProjects": [project, other, "/Hidden", "/Removed", project],
            "hiddenProjects": ["/Hidden"], "conductorStream."+project: "fullStream",
            "backgroundEnabled": true, "mobileGrants": ["example"], "widgetTrust."+project: true,
            "unknown": "private"
        ]
        defaults.setPersistentDomain(values, forName: source)
        defaults.set([other], forKey: "metal.recent")
        defaults.set([other], forKey: "metal.history")
        defaults.set(["/Removed"], forKey: "hiddenProjects")
        defaults.set(4, forKey: "defaultMaxCoordinators")
        for flag in ["--demo", "--benchmark"] { launch([flag]) }
        launch(id: nil)
        launch(id: "local.conductor.desktop")
        XCTAssertNil(defaults.object(forKey: MetalPreferenceImport.versionKey))
        launch()
        XCTAssertEqual(defaults.integer(forKey: MetalPreferenceImport.versionKey), 1)
        XCTAssertEqual(MetalSettingsDefaults.appearance(defaults: defaults), "light")
        XCTAssertEqual(MetalPromptDefaults.load(from: defaults), library)
        let limits = MetalSettingsDefaults.limits(defaults: defaults)
        XCTAssertEqual([limits.workers, limits.coordinators, limits.subagents], [18, 4, 11])
        XCTAssertEqual(defaults.double(forKey: "metal.sidebarWidth"), 274.25)
        XCTAssertEqual(defaults.object(forKey: "humanChatExpanded") as? Bool, false)
        XCTAssertEqual(defaults.integer(forKey: cursor), 72)
        XCTAssertEqual(defaults.integer(forKey: "widgetRail."+project), 2)
        XCTAssertEqual(defaults.string(forKey: MetalPreferenceImport.frameKey), frame)
        XCTAssertEqual(defaults.stringArray(forKey: "metal.recent"), [other, project])
        XCTAssertEqual(defaults.stringArray(forKey: "metal.history"), [other])
        XCTAssertEqual(defaults.stringArray(forKey: "hiddenProjects"), ["/Hidden", "/Removed"])
        XCTAssertFalse(MetalPreferenceImport.filtered(project: project, defaults: defaults))
        XCTAssertTrue(MetalPreferenceImport.filtered(project: other, defaults: defaults))
        for key in ["backgroundEnabled", "mobileGrants", "widgetTrust."+project, "unknown", "recentProjects"] {
            XCTAssertNil(defaults.object(forKey: key))
        }
        XCTAssertTrue(try XCTUnwrap(defaults.persistentDomain(forName: source)) as NSDictionary == values as NSDictionary)
        defaults.set([], forKey: "metal.recent")
        defaults.removeObject(forKey: "newProjectPrompts")
        defaults.setPersistentDomain(["recentProjects": ["/Later"], "appAppearance": "dark"], forName: source)
        launch()
        XCTAssertEqual(defaults.stringArray(forKey: "metal.recent"), [])
        XCTAssertNil(MetalPromptDefaults.load(from: defaults))
        XCTAssertEqual(MetalSettingsDefaults.appearance(defaults: defaults), "light")
    }

    func testMalformedValuesAndPriorOverrides() throws {
        var invalid = PromptLibrary()
        invalid.add(.init(name: "", text: ""))
        defaults.setPersistentDomain([
            "appAppearance": "unknown", "defaultMaxWorkers": true, "defaultMaxCoordinators": 1.5,
            "defaultMaxSubagents": 65, "newProjectPrompts": try JSONEncoder().encode(invalid),
            "sidebarWidth": 900, "humanChatExpanded": 1, "humanChatRead.1:a1:b": 4,
            "widgetRail."+project: 3, "widgetRail.relative": 2, "NSWindow Frame project": "1 2 3",
            "recentProjects": ["/a/../b", "/", "relative", "/ok", 4] as [Any],
            "conductorStream."+project: "fullStream"
        ], forName: source)
        defaults.set(false, forKey: "metal.fullStream")
        launch()
        let imported = try XCTUnwrap(defaults.persistentDomain(forName: destination))
        XCTAssertEqual(Set(imported.keys), [MetalPreferenceImport.versionKey, "metal.fullStream", "metal.recent"])
        XCTAssertEqual(defaults.stringArray(forKey: "metal.recent"), ["/ok"])
        XCTAssertTrue(MetalPreferenceImport.filtered(project: project, defaults: defaults))
    }

    func testLocalAnchorsKeepThreadAndFilter() throws {
        func position(_ id: String, visible: Bool) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["offset": -18.5,
                "message": ["id": id, "sequence": 76, "isForUser": visible]])
        }
        let user = try position("answer", visible: true)
        let internalRow = try position("tool", visible: false)
        defaults.setPersistentDomain([
            "readPosition.true.main."+project: user, "readPosition.false.main."+project: internalRow,
            "readPosition.false.worker-1."+project: internalRow, "readPosition.true.worker-1."+project: user,
            "readPosition.true.main."+other: internalRow, "readPosition.false.main."+other+".latest": user,
            "readPosition.false.main."+other: Data()
        ], forName: source)
        launch()
        func anchor(_ agent: String, _ filtered: Bool, scope: String = "") -> MetalShellPosition? {
            let key = MetalShellPosition.key(project: project, scope: scope, agent: agent, filtered: filtered)
            return defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(MetalShellPosition.self, from: $0) }
        }
        XCTAssertEqual(anchor("main", true), MetalShellPosition(id: "answer", sequence: 76))
        XCTAssertEqual(anchor("main", false)?.id, "tool")
        XCTAssertEqual(anchor("worker-1", false)?.id, "tool")
        XCTAssertNil(anchor("worker-1", true))
        XCTAssertNil(anchor("main", true, scope: "remote.host"))
        XCTAssertEqual(defaults.persistentDomain(forName: destination)?.keys.filter { $0.hasPrefix("metal.position.") }.count, 3)
    }

    @MainActor func testSwitchBetweenOfflineHistories() async throws {
        _ = NSApplication.shared
        guard let gpu = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Requires Metal") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(destination)
        defer { try? FileManager.default.removeItem(at: root) }
        func fixture(_ name: String) throws -> ProjectLocation {
            let folder = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let location = ProjectLocation(root: folder, storage: folder.appendingPathComponent("store"))
            let journal = try ProjectJournal(storage: location.storage)
            try journal.save(ProjectState())
            return location
        }
        let first = try fixture("one"), second = try fixture("two")
        defaults.setPersistentDomain(["conductorStream."+first.id: "fullStream", "conductorStream."+second.id: "forYou",
                                      "recentProjects": [first.id, second.id]], forName: source)
        launch()
        XCTAssertEqual(MetalSettingsDefaults.appearance(defaults: defaults), "system")
        let desktop = Desktop()
        desktop.preferences = defaults
        desktop.view = Surface(canvas: try Canvas(gpu))
        desktop.window = Desktop.makeWindow(for: desktop.view)
        defer { desktop.window.close() }
        func select(_ folder: ProjectLocation, filtered: Bool) async throws {
            desktop.switchProject(folder, history: true)
            let deadline = ContinuousClock.now + .seconds(4)
            while desktop.view.loading && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(desktop.location, folder)
            XCTAssertEqual(desktop.view.filtered, filtered)
            XCTAssertTrue(desktop.view.preview)
        }
        try await select(first, filtered: false)
        try await select(second, filtered: true)
        desktop.handle(.stream)
        try await select(first, filtered: false)
        try await select(second, filtered: false)
        XCTAssertNil(defaults.object(forKey: "metal.fullStream"))
        await desktop.shutDownProject()
    }
}

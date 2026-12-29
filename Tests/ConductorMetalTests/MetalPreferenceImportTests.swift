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

    func testSharedPreferencesRemainLiveAfterMigration() throws {
        let standard = try XCTUnwrap(UserDefaults(suiteName: source))
        let shared = MetalPreferenceImport.sharedDefaults(bundleID: "local.conductor.metal", arguments: [], domain: source)
        for flag in ["--demo", "--benchmark"] {
            XCTAssertTrue(MetalPreferenceImport.sharedDefaults(bundleID: "local.conductor.metal",
                                                               arguments: [flag], domain: source) === UserDefaults.standard)
            launch([flag])
        }
        launch(id: nil)
        launch(id: "local.conductor.desktop")
        XCTAssertNil(defaults.object(forKey: MetalPreferenceImport.versionKey))
        let frame = "660 295 1240 820 0 0 2560 1410 "
        standard.set(frame, forKey: "NSWindow Frame project")
        standard.set("light", forKey: "appAppearance")
        standard.set(18, forKey: "defaultMaxWorkers")
        standard.set(true, forKey: "widgetTrust."+project)
        defaults.set("dark", forKey: "appAppearance")
        launch()
        XCTAssertEqual(defaults.string(forKey: MetalPreferenceImport.frameKey), frame)
        XCTAssertNil(defaults.object(forKey: "widgetTrust."+project))
        XCTAssertEqual(MetalSettingsDefaults.appearance(defaults: shared), "light")
        XCTAssertEqual(MetalSettingsDefaults.limits(defaults: shared).workers, 18)
        standard.set("system", forKey: "appAppearance")
        standard.set(12, forKey: "defaultMaxWorkers")
        XCTAssertEqual(MetalSettingsDefaults.appearance(defaults: shared), "system")
        XCTAssertEqual(MetalSettingsDefaults.limits(defaults: shared).workers, 12)
        var library = PromptLibrary()
        library.add(.init(name: "Planning", text: "Review the requirements."), to: [.conductor])
        try MetalPromptDefaults.save(library, to: shared)
        XCTAssertEqual(MetalPromptDefaults.load(from: standard), library)
        standard.removeObject(forKey: "newProjectPrompts")
        XCTAssertNil(MetalPromptDefaults.load(from: shared))
        XCTAssertEqual(defaults.string(forKey: "appAppearance"), "dark")
    }

    func testStandardListOverridesLegacyHistoryAndTracksRemovals() throws {
        let standard = try XCTUnwrap(UserDefaults(suiteName: source))
        defaults.set(1, forKey: MetalPreferenceImport.versionKey)
        defaults.set([other, project, "/Archive", "/Hidden"], forKey: "metal.recent")
        defaults.set([other, project, "/Archive"], forKey: "metal.history")
        standard.set([project, "/New", project, "relative", "/a/../b"], forKey: "recentProjects")
        standard.set(["/Hidden"], forKey: "hiddenProjects")
        func list() -> MetalPreferenceImport.Listing {
            MetalPreferenceImport.listing(shared: standard, local: defaults, sessions: [other, "/Hidden", "/Open"])
        }
        XCTAssertEqual(list().recent, [project, "/New", other, "/Archive", "/Open"])
        XCTAssertEqual(list().history, ["/Archive"])
        XCTAssertEqual(defaults.stringArray(forKey: "metal.history"), [other, project, "/Archive"])
        standard.set(["/Later"], forKey: "recentProjects")
        XCTAssertEqual(list().recent, ["/Later", other, "/Archive", "/Open"])
        XCTAssertEqual(standard.stringArray(forKey: "recentProjects"), ["/Later"])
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
                                      "recentProjects": [first.id, second.id]], forName: destination)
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
        XCTAssertEqual(defaults.stringArray(forKey: "recentProjects"), [first.id, second.id])
        XCTAssertEqual(Set(defaults.stringArray(forKey: "metal.history") ?? []), [first.id, second.id])
        XCTAssertTrue(desktop.pickerModel.history.isEmpty, "Standard recents offer live selection")
        let projects = MetalProjects(attach: { _, _ in
            XCTFail("Restore should not subscribe to a project browsed as history")
            throw CancellationError()
        })
        projects.restore(desktop) { [first.id, second.id] }
        let deadline = ContinuousClock.now + .seconds(4)
        while projects.restoring && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(projects.restoring)
        XCTAssertTrue(projects.sessions.isEmpty)
        XCTAssertTrue(desktop.view.preview)
        await projects.shutdown()
        XCTAssertNil(defaults.object(forKey: "metal.fullStream"))
        await desktop.shutDownProject()
    }
}

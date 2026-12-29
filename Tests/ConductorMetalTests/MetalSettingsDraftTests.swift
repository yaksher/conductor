import AppKit
import XCTest
import ConductorCore
@testable import ConductorMetal

final class MetalSettingsDraftTests: XCTestCase {
    @MainActor func testDarkDefaultPreservesExplicitAppearance() throws {
        let app = NSApplication.shared
        let original = app.appearance
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            app.appearance = original
            defaults.removePersistentDomain(forName: suite)
        }
        MetalSettingsDefaults.applyAppearance(defaults: defaults)
        XCTAssertEqual(app.appearance?.name, .darkAqua)
        XCTAssertNil(defaults.string(forKey: "appAppearance"))
        for mode in ["system", "light", "dark"] {
            defaults.set(mode, forKey: "appAppearance")
            MetalSettingsDefaults.applyAppearance(defaults: defaults)
            XCTAssertEqual(MetalSettingsDefaults.appearance(defaults: defaults), mode)
            XCTAssertEqual(app.appearance?.name, mode == "system" ? nil : (mode == "light" ? .aqua : .darkAqua))
        }
    }

    @MainActor func testLimitsAndProtection() async throws {
        let draft = MetalSettingsDraft(.init())
        XCTAssertFalse(draft.isProtected)
        for invalid in ["", "-1", "0", "65", "3.5", "one"] {
            draft.subagentLimitText = invalid
            XCTAssertTrue(draft.isProtected)
            XCTAssertFalse(draft.hasValidLimits)
            do {
                _ = try await draft.save { _, _ in XCTFail("Invalid limits reached the dispatcher") }
                XCTFail("Accepted invalid limit")
            } catch {}
        }
        draft.workerLimitText = " 1 "
        draft.coordinatorLimitText = "64"
        draft.subagentLimitText = "9"
        XCTAssertTrue(draft.hasValidLimits)
        XCTAssertEqual(draft.settings.maxWorkers, 1)
        XCTAssertEqual(draft.settings.maxCoordinators, 64)
        XCTAssertEqual(draft.settings.maxSubagents, 9)
    }

    @MainActor func testConflictsAndLateEditsKeepDraftOpen() async throws {
        let initial = ProjectSettings()
        let draft = MetalSettingsDraft(initial)
        draft.settings.memory = "proposal"
        let proposal = draft.settings
        do {
            _ = try await draft.save { _, _ in throw ConductorError("Changed elsewhere") }
            XCTFail("Ignored a settings conflict")
        } catch {}
        XCTAssertEqual(draft.initial, initial)
        XCTAssertEqual(draft.settings, proposal)
        XCTAssertFalse(draft.saving)
        let done = try await draft.save { edit, baseline in
            XCTAssertEqual(edit, proposal)
            XCTAssertEqual(baseline, initial)
            XCTAssertTrue(draft.saving)
            draft.settings.memory = "late change"
        }
        XCTAssertFalse(done)
        XCTAssertEqual(draft.initial, proposal)
        XCTAssertTrue(draft.isProtected)
        let saved = try await draft.save { edit, baseline in
            XCTAssertEqual(edit.memory, "late change")
            XCTAssertEqual(baseline, proposal)
        }
        XCTAssertTrue(saved)
        XCTAssertFalse(draft.isProtected)
        draft.useForNewProjects = true
        XCTAssertTrue(draft.isProtected)
    }

    @MainActor func testModelChangesKeepOneAndClearOnlyDisabledDefaults() async {
        let catalog = ["a", "b"].map { ModelOption(id: $0, name: $0, efforts: ["low"]) }
        var settings = ProjectSettings()
        settings.defaultWorker = .init(model: "a", effort: "low")
        settings.defaultSubagent = .init(model: "b", effort: "low")
        let draft = MetalSettingsDraft(settings)
        draft.setModel("a", enabled: false, catalog: catalog)
        XCTAssertEqual(draft.settings.defaultWorker, .init())
        XCTAssertEqual(draft.settings.defaultSubagent, settings.defaultSubagent)
        draft.setModel("b", enabled: false, catalog: catalog)
        XCTAssertEqual(draft.settings.enabledModels(from: catalog).map(\.id), ["b"])
        draft.resetModels(catalog: catalog)
        XCTAssertTrue(draft.settings.modelOverrides.isEmpty)
    }

    func testSharedFilesExcludeSiblingAndEscapingSymlink() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = base.appendingPathComponent("repo")
        let sibling = base.appendingPathComponent("repo-other")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        try fm.createDirectory(at: sibling, withIntermediateDirectories: false)
        let link = root.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: sibling)
        XCTAssertNil(MetalSettingsDefaults.relativePath(root, root: root))
        XCTAssertNil(MetalSettingsDefaults.relativePath(sibling, root: root))
        XCTAssertNil(MetalSettingsDefaults.relativePath(link, root: root))
        let child = root.appendingPathComponent("child")
        try fm.createDirectory(at: child, withIntermediateDirectories: false)
        XCTAssertEqual(MetalSettingsDefaults.relativePath(child, root: root), "child")
    }
}

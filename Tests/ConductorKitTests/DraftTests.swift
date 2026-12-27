import XCTest
import ConductorCore
@testable import ConductorKit

final class DraftTests: XCTestCase {
    func testSlotDefaultsPreserveWorkerPreferenceAndValidateIndependently() {
        XCTAssertEqual(SlotPreference.workers.key, "defaultMaxWorkers")
        XCTAssertNotEqual(SlotPreference.workers.key, SlotPreference.subagents.key)
        XCTAssertEqual(SlotPreference.workers.checked(12), 12)
        XCTAssertEqual(SlotPreference.subagents.checked(0), 4)
        XCTAssertEqual(SlotPreference.subagents.checked(65), 4)
        XCTAssertEqual(SlotPreference.subagents.checked(1), 1)
        XCTAssertEqual(SlotPreference.subagents.checked(64), 64)
    }

    @MainActor
    func testTypedWorkerLimitSavesAndRejectsOutOfRangeOrIncompleteInput() async throws {
        let draft = SettingsDraft(ProjectSettings())
        for invalid in ["", "0", "65", "2.5", "workers"] {
            draft.workerLimitText = invalid
            XCTAssertFalse(draft.hasValidLimits)
            XCTAssertTrue(draft.isProtected)
            do {
                _ = try await draft.save { _, _ in XCTFail("An invalid limit reached the dispatcher.") }
                XCTFail("Expected an invalid limit error.")
            } catch is ConductorError {}
        }
        draft.workerLimitText = "12"
        draft.coordinatorLimitText = "0"
        XCTAssertFalse(draft.hasValidLimits)
        draft.coordinatorLimitText = "7"
        draft.subagentLimitText = "65"
        XCTAssertFalse(draft.hasValidLimits)
        do {
            _ = try await draft.save { _, _ in XCTFail("An invalid subagent limit reached the dispatcher.") }
            XCTFail("Expected an invalid limit error.")
        } catch is ConductorError {}
        draft.subagentLimitText = "64"
        let saved = try await draft.save { proposal, baseline in
            XCTAssertEqual(proposal.maxWorkers, 12)
            XCTAssertEqual(proposal.maxCoordinators, 7)
            XCTAssertEqual(proposal.maxSubagents, 64)
            XCTAssertEqual(baseline.maxSubagents, 4)
            XCTAssertEqual(baseline.maxWorkers, ProjectSettings.defaultMaxWorkers)
        }
        XCTAssertTrue(saved)
        XCTAssertFalse(draft.isProtected)
    }

    @MainActor
    func testProtectsPromptChangesUntilReverted() {
        let draft = SettingsDraft(ProjectSettings())
        XCTAssertFalse(draft.isProtected)
        draft.settings.prompts.add(InstructionPrompt(name: "Checks", text: "Verify the build."), to: [.worker])
        XCTAssertTrue(draft.isProtected)
        draft.settings = draft.initial
        XCTAssertFalse(draft.isProtected)
        draft.useForNewProjects = true
        XCTAssertTrue(draft.isProtected)
    }

    @MainActor
    func testFailedSavePreservesEditsForRetry() async throws {
        let initial = ProjectSettings()
        let draft = SettingsDraft(initial)
        draft.settings.instructions = "Check before merging."
        let edited = draft.settings
        do {
            _ = try await draft.save { _, _ in throw ConductorError("Busy") }
            XCTFail("A failed save must not close the editor.")
        } catch is ConductorError {}
        XCTAssertFalse(draft.saving)
        XCTAssertTrue(draft.isProtected)
        let saved = try await draft.save { proposal, baseline in
            XCTAssertEqual(baseline, initial)
            XCTAssertEqual(proposal, edited)
        }
        XCTAssertTrue(saved)
        XCTAssertFalse(draft.isProtected)
    }

    @MainActor
    func testLateEditAndConcurrentSaveCannotDismissSettings() async throws {
        let draft = SettingsDraft(ProjectSettings())
        draft.settings.memory = "First"
        let close = try await draft.save { _, _ in
            XCTAssertTrue(draft.saving)
            let second = try await draft.save { _, _ in XCTFail("Duplicate save") }
            XCTAssertFalse(second)
            draft.settings.memory = "Second"
        }
        XCTAssertFalse(close)
        XCTAssertTrue(draft.isProtected)
        XCTAssertEqual(draft.initial.memory, "First")
        XCTAssertEqual(draft.settings.memory, "Second")
    }

    @MainActor
    func testQuitWarningsIncludeFileOnlyDraftsAndSettingsWithoutRunningTurns() throws {
        let draft = Draft()
        draft.text = "    \n"
        XCTAssertFalse(draft.canSend)
        draft.files = [URL(fileURLWithPath: "/sample.txt")]
        XCTAssertTrue(draft.canSend)
        XCTAssertNil(quitWarning(active: 0, drafts: 0, settings: false))
        XCTAssertNotNil(quitWarning(active: 0, drafts: 1, settings: false))
        XCTAssertNotNil(quitWarning(active: 0, drafts: 0, settings: true))
        let message = try XCTUnwrap(quitWarning(active: 1, drafts: 3, settings: true))
        XCTAssertTrue(message.contains("1 active turn."))
        XCTAssertTrue(message.contains("3 unsent drafts"))
        XCTAssertTrue(message.contains("project settings"))
    }
}

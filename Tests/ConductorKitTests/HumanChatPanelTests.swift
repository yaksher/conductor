import XCTest
@testable import ConductorCore
@testable import ConductorKit

@MainActor final class HumanChatPanelTests: XCTestCase {
    private func window() -> ProjectWindow {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let client = ProjectClient(location: ProjectLocation(root: root), initialSnapshot: ProjectSnapshot(),
                                   events: AsyncStream { $0.finish() }, dispatch: { _ in .ok })
        return ProjectWindow(client: client)
    }

    func testDistinctPanesAndIndependentNavigation() async {
        let project = window()
        project.select(.humanChat("general"))
        project.openChatBeside("general")
        XCTAssertNil(project.splitChannelID)
        project.openChatBeside("dm")
        project.select(.humanChat("release"))
        XCTAssertEqual(project.splitChannelID, "dm")
        project.openChatBeside("general")
        XCTAssertEqual(project.page, .humanChat("release"))
        XCTAssertEqual(project.splitChannelID, "general")
        project.select(.humanChat("general"))
        XCTAssertNil(project.splitChannelID)
        project.openChatBeside("dm")
        project.select(.overview)
        XCTAssertNil(project.splitChannelID)
        XCTAssertFalse(project.canSplitChat("general"))
    }

    func testAgentDraftAndUtilityPanels() async {
        let project = window()
        project.draft.text = "agent draft"
        project.openChatBeside("general")
        XCTAssertEqual(project.selectedID, Agent.mainID)
        XCTAssertFalse(project.inspectorVisible)
        XCTAssertEqual(project.splitChannelID, "general")
        project.inspectorVisible = true
        XCTAssertNil(project.splitChannelID)
        project.openChatBeside("general")
        project.showSideChat(UUID())
        XCTAssertNil(project.splitChannelID)
        project.openChatBeside("dm")
        XCTAssertFalse(project.sideChats.visible)
        XCTAssertEqual(project.draft.text, "agent draft")
    }
}

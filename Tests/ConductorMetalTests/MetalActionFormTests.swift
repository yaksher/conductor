import AppKit
import XCTest
import MetalKit
@testable import ConductorCore
@testable import ConductorMetal

final class MetalActionFormTests: XCTestCase {
    @MainActor func testPageActionsRespectJoinAndReconnectionState() async throws {
        _ = NSApplication.shared
        guard let gpu = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let view = Surface(canvas: try Canvas(gpu))
        view.live = true
        XCTAssertTrue(view.canPost)
        XCTAssertTrue(view.canManagePages)
        view.snapshot.multiplayer.mode = .joining
        XCTAssertFalse(view.canPost)
        XCTAssertFalse(view.canManagePages)
        view.snapshot.multiplayer.isRemote = true
        view.snapshot.multiplayer.mode = .joined
        XCTAssertTrue(view.canPost)
        XCTAssertFalse(view.canManagePages)
        view.reconnecting = true
        XCTAssertFalse(view.canPost)
        view.snapshot.multiplayer = .init()
        XCTAssertFalse(view.canManagePages)
    }

    func testDispatchRequiresAnActionableTaskAndOpenTicket() {
        let machine = ActionDestination.machine("peer")
        let worker = ActionDestination.worker("worker")
        let ticket = Ticket(title: "Review implementation")
        XCTAssertNil(machine.problem(role: .worker, name: "", prompt: "", ticket: ticket))
        XCTAssertNil(worker.problem(role: .worker, name: "", prompt: "", ticket: ticket))
        XCTAssertNotNil(worker.problem(role: .worker, name: "", prompt: "", ticket: nil))
        XCTAssertNotNil(machine.problem(role: .worker, name: "Worker", prompt: "  ", ticket: nil))
        XCTAssertNil(machine.problem(role: .worker, name: "Worker", prompt: "Review", ticket: nil))
        XCTAssertNotNil(machine.problem(role: .worker, name: "", prompt: "", ticket: Ticket(title: "Done", status: .done)))
        let local = ActionDestination.local
        XCTAssertNil(local.problem(role: .worker, name: "Worker", prompt: "", ticket: nil))
        XCTAssertNotNil(local.problem(role: .subagent, name: "Inspect", prompt: "\n", ticket: nil))
        XCTAssertNotNil(local.problem(role: .worker, name: String(repeating: "x", count: 101), prompt: "", ticket: nil))
    }

    @MainActor func testChangingModelDropsUnsupportedEffortAndSpeed() async {
        _ = NSApplication.shared
        let dialog = Dialog("Model")
        let models = [
            ModelOption(id: "a", name: "Model", efforts: ["low", "high"], supportsFast: true),
            ModelOption(id: "b", name: "Model", efforts: ["medium"], supportsFast: false)
        ]
        let original = ModelSelection(model: "a", effort: "high", fastMode: true)
        let fields = ActionModelFields(dialog, models: models, current: original, fallback: "Default", useAutomatic: false)
        XCTAssertEqual(fields.selection, original)
        fields.model.selectItem(at: 2)
        fields.model.sendAction(fields.model.action, to: fields.model.target)
        XCTAssertEqual(fields.selection, ModelSelection(model: "b"))
        XCTAssertFalse(fields.speed.isEnabled)
        XCTAssertEqual(fields.effort.numberOfItems, 2)
        fields.model.selectItem(at: 0)
        fields.model.sendAction(fields.model.action, to: fields.model.target)
        XCTAssertEqual(fields.selection, ModelSelection())
        XCTAssertFalse(fields.effort.isEnabled)
    }
}

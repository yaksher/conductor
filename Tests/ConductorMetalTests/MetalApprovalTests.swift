import MetalKit
import XCTest
@testable import ConductorCore
@testable import ConductorMetal

final class MetalApprovalTests: XCTestCase {
    private func pending(_ params: JSONValue, kind: Approval.Kind = .command) throws -> PendingApproval {
        let request = try XCTUnwrap(Approval(id: 7, method: kind.rawValue, params: params))
        return PendingApproval(agentID: Agent.mainID, request: request)
    }

    @MainActor func testClippedCommandRequiresExpandedReview() async throws {
        let card = MetalApprovalCard(try pending(["command": "pwd", "availableDecisions": [
            "accept", "acceptForSession", "decline", "cancel"
        ]]))
        XCTAssertEqual(card.decisions(fullyVisible: true), card.pending.request.options)
        XCTAssertEqual(card.decisions(fullyVisible: false).map(\.title), ["Decline", "Stop turn"])
        let long = MetalApprovalCard(try pending(["command": .string(String(repeating: "a", count: 1400))]))
        XCTAssertTrue(long.needsDetails)
        XCTAssertFalse(long.decisions(fullyVisible: true).contains { $0.effect == .once })
        let missing = MetalApprovalCard(try pending(["kind": "writeStdin"]))
        XCTAssertTrue(missing.needsDetails)
        XCTAssertFalse(missing.decisions(fullyVisible: true).contains { $0.effect == .once })
    }

    @MainActor func testEscapedNetworkAndPatchSummaries() async throws {
        let network = MetalApprovalCard(try pending([
            "networkApprovalContext": ["protocol": "https", "host": "test\u{202e}.invalid"],
            "command": "parent", "cwd": "/tmp", "environmentId": "fixture"
        ]))
        XCTAssertTrue(network.summary.contains("https • test\\u{202e}.invalid"))
        XCTAssertTrue(network.summary.contains("multiple pending connections"))
        XCTAssertFalse(network.summary.contains("parent"))
        XCTAssertFalse(network.pending.request.canAskAboutCommand)
        let patch = MetalApprovalCard(try pending(["fileChanges": [
            "one": ["type": "add", "content": "first"],
            "two": ["type": "add", "content": "second"]
        ]], kind: .legacyPatch))
        XCTAssertTrue(patch.needsDetails)
        XCTAssertTrue(patch.summary.contains("Review all 2 changes"))
        XCTAssertFalse(patch.decisions(fullyVisible: true).contains { $0.effect == .once })
    }

    @MainActor func testCardHitsFollowLifetimeAndDisableWhileReviewing() async throws {
        _ = NSApplication.shared
        guard let gpu = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let view = Surface(canvas: try Canvas(gpu))
        view.projectName = "Approval fixture"
        view.live = true
        view.snapshot.connection = .ready
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 820,
                                                                   height: 620, mipmapped: false)
        descriptor.usage = .renderTarget
        let texture = try XCTUnwrap(gpu.makeTexture(descriptor: descriptor))
        func render() async throws -> MetalApprovalCard {
            view.hits.removeAll()
            let buffer = try XCTUnwrap(view.canvas.render(texture, scale: 1) {
                view.drawChat(Rect(x: 0, y: 0, width: 820, height: 620))
            })
            await buffer.completed()
            XCTAssertNil(buffer.error)
            return try XCTUnwrap(view.chatState.approvalCard)
        }
        let original = try pending(["command": "pwd"])
        view.snapshot.approvals = [original]
        let first = try await render()
        XCTAssertTrue(first.actions.contains(.ask(chooseModel: false)))
        let once = try XCTUnwrap(original.request.options.first { $0.effect == .once })
        XCTAssertTrue(first.actions.contains(.respond(once)))
        view.chatState.reviewing.insert(original.lifetimeID)
        let busy = try await render()
        XCTAssertTrue(busy.actions.isEmpty)
        let replacement = try pending(["command": "pwd"])
        view.snapshot.approvals = [replacement]
        let second = try await render()
        XCTAssertFalse(first === second)
        XCTAssertTrue(second.actions.contains(.respond(once)))
        XCTAssertEqual(second.pending.lifetimeID, replacement.lifetimeID)
        view.reconnecting = true
        let offline = try await render()
        XCTAssertTrue(offline.actions.isEmpty)
    }
}

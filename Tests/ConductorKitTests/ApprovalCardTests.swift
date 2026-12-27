import ConductorCore
import ConductorKit
import SwiftUI
import XCTest

final class ApprovalCardTests: XCTestCase {
    @MainActor
    func testLongPrefixWrapsInNarrowCard() throws {
        func renderHeight(argument: String) throws -> CGFloat {
            let approval = try XCTUnwrap(Approval(
                id: "approval",
                method: Approval.Kind.command.rawValue,
                params: [
                    "command": "tool --run",
                    "availableDecisions": [
                        "accept",
                        ["acceptWithExecpolicyAmendment": [
                            "execpolicy_amendment": ["tool", .string(argument)]
                        ]],
                        "decline"
                    ]
                ]
            ))
            let renderer = ImageRenderer(content: ApprovalCard(approval: approval) { _ in
                XCTFail("Rendering an approval card must not submit a decision")
            }.frame(width: 220))
            return try XCTUnwrap(renderer.nsImage).size.height
        }

        let shortCard = try renderHeight(argument: "value")
        let longCard = try renderHeight(argument: String(repeating: "x", count: 180))
        XCTAssertGreaterThan(longCard, shortCard + 40)
    }
}

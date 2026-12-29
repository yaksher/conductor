import XCTest
@testable import ConductorCore

final class ConductorPromptTemplateTests: XCTestCase {
    func testRoleEditsPreserveInterveningAndNestedInstructions() {
        let style = "## Writing style\r\nKeep {{style}}.\r\n### Examples\r\nYou are Codex."
        let template = "You are Codex, an agent based on GPT-6. Keep this.\r\n# Rules\r\nStay.\r\n"
            + "# Personality\r\n\r\nOld intro.\r\n\r\nMore intro.\r\n" + style
        for role in AgentRole.allCases {
            let result = ConductorPromptTemplate.transform(template, role: role)
            XCTAssertTrue(result.hasPrefix("You are the \(role.title) in the local Conductor app. Keep this."))
            XCTAssertTrue(result.contains("# Rules\r\nStay.\r\n# Personality\r\n\r\n"))
            XCTAssertFalse(result.contains("intro."))
            XCTAssertTrue(result.hasSuffix(style))
            XCTAssertEqual(ConductorPromptTemplate.transform(result, role: role), result)
        }
    }

    func testWorkerOnlyChangesUpdateCadence() {
        let wait = "Sleep between checks (generally 60 seconds by default).\n# Rules\nLimit blocking waits to 60 seconds."
        for cadence in ["commentary update roughly every 60 seconds", "commentary update for more than 60 seconds",
                        "Prefer sending consistent, frequent communication to the user during your turn."] {
            let template = "## Intermediate commentary\n\(cadence)\n\(wait)"
            for role in AgentRole.allCases {
                let result = ConductorPromptTemplate.transform(template, role: role)
                XCTAssertEqual(result.contains("5 minutes"), role == .worker)
                if role != .worker { XCTAssertEqual(template, result) }
                XCTAssertTrue(result.hasSuffix(wait))
                XCTAssertEqual(ConductorPromptTemplate.transform(result, role: role), result)
            }
        }
    }

    func testFrontendIncludesChildrenAndStopsAtSiblingOrParent() {
        let section = "## Frontend Design Guidance\nDesign.\n### Examples\n```\n# Example\n```"
        for tail in ["# Coding Style\nPrivate", "## Next\nPrivate", ""] {
            let original = "# Rules\n\n" + section + "\n\n" + tail
            XCTAssertEqual(ConductorPromptTemplate.frontend(in: original), section)
            let result = ConductorPromptTemplate.transform(original, role: .worker)
            XCTAssertEqual(result, "# Rules\n\n" + tail)
            XCTAssertNil(ConductorPromptTemplate.frontend(in: result))
        }
    }

    func testMissingAndMalformedSections() {
        for original in ["", "You are Codex-like.", "# Personality\n## Writing style\nStay.",
                         "# Frontend Design Guidance\n~~~\n# Rules\nPrivate",
                         "# Frontend Design Guidance\n~~~~\n~~~\n# Rules\nPrivate",
                         "# Frontend Design Guidance notes\nStay.", "~~~\n# Frontend Design Guidance\nStay.\n~~~"] {
            XCTAssertEqual(ConductorPromptTemplate.transform(original, role: .conductor), original)
            XCTAssertNil(ConductorPromptTemplate.frontend(in: original))
        }
        XCTAssertNil(ConductorPromptTemplate.frontend(in: "# Frontend Design Guidance\n\n# Rules\nPrivate"))
    }
}

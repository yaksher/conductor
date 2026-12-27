import AppKit
import XCTest
@testable import ConductorCore
@testable import ConductorKit

@MainActor final class ResourceMentionTests: XCTestCase {
    func testMentionRanges() {
        func token(_ text: NSString) -> NSRange? {
            ResourceMention.token(in: text, selection: NSRange(location: text.length, length: 0))
        }
        XCTAssertNil(token("me@example.com"))
        XCTAssertNil(token("hello @file "))
        XCTAssertEqual(token("😀 @file"), NSRange(location: 3, length: 5))
        XCTAssertEqual(token("@"), NSRange(location: 0, length: 1))
    }

    func testCheckoutSearchAndInsertion() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let git = Process()
        git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        git.arguments = ["init", "-q", root.path]
        try git.run()
        git.waitUntilExit()
        try "ignored.txt".write(to: root.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try Data().write(to: root.appendingPathComponent("ignored.txt"))
        try Data().write(to: root.appendingPathComponent("My File.swift"))
        let client = ProjectClient(location: ProjectLocation(root: root), initialSnapshot: ProjectSnapshot(),
                                   events: AsyncStream { $0.finish() }, dispatch: { _ in .ok })
        let project = ProjectWindow(client: client)
        let view = ComposerEditor.Editor(frame: .zero)
        view.string = "See @My now"
        view.setSelectedRange(NSRange(location: 7, length: 0))
        let picker = project.draft.mentions
        picker.update(view, project: project, agentID: Agent.mainID)
        for _ in 0..<200 where picker.loading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(try ResourceMention.files(in: root).contains { $0.reference == "ignored.txt" })
        XCTAssertEqual(picker.rows.first?.title, "My File.swift")
        XCTAssertTrue(picker.handle(48))
        XCTAssertEqual(view.string, "See @\"My File.swift\" now")
        XCTAssertNil(picker.query)
    }
}

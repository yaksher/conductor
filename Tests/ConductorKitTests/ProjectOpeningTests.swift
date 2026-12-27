import ConductorCore
import Foundation
import XCTest
@testable import ConductorKit

final class ProjectOpeningTests: XCTestCase {
    @MainActor
    func testOpeningAndCancellingAreReadOnly() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("preserve".utf8).write(to: root.appendingPathComponent("original.txt"))
        let studio = Studio()
        let recents = studio.recent
        studio.open(root)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while studio.opening != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(studio.error)
        let plan = try XCTUnwrap(studio.setup)
        XCTAssertEqual(plan.location.root, ProjectLocation(root: root).root)
        XCTAssertTrue(plan.createsRepository)
        XCTAssertFalse(FileManager.default.fileExists(atPath: plan.location.storage.path))
        studio.setup = nil
        XCTAssertNil(studio.selected)
        XCTAssertTrue(studio.projects.isEmpty)
        XCTAssertEqual(studio.recent, recents)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["original.txt"])
    }
}

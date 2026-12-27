import Foundation
import XCTest
@testable import ConductorCore
@testable import ConductorKit

@MainActor
final class ArtifactIndexTests: XCTestCase {
    private func withStorage(_ body: (ProjectLocation) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let location = ProjectLocation(root: folder.appending(path: "checkout", directoryHint: .isDirectory),
                                       storage: folder.appending(path: "private", directoryHint: .isDirectory))
        try FileManager.default.createDirectory(at: location.storage, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await body(location)
    }

    func testPinSurvivesRebuildAndIsLocalToProject() async throws {
        try await withStorage { location in
            let app = location.storage.deletingLastPathComponent().appending(path: "Build.app", directoryHint: .isDirectory)
            let file = try XCTUnwrap(ProjectArtifact(selectedFile: app))
            XCTAssertEqual(file.kind, .app)
            let index = ProjectArtifacts(location: location)
            try index.restore()
            XCTAssertTrue(index.pins.isEmpty)
            try FileManager.default.createDirectory(at: app, withIntermediateDirectories: false)
            XCTAssertNotNil(file.availableURL)
            try index.setPinned(file, true)
            try index.setPinned(file, true)
            XCTAssertEqual(index.pins, [file])
            try FileManager.default.removeItem(at: app)
            let restored = ProjectArtifacts(location: location)
            try restored.restore()
            let pin = try XCTUnwrap(restored.pins.first)
            XCTAssertEqual(pin.id, file.id)
            XCTAssertNil(pin.availableURL)
            try FileManager.default.createDirectory(at: app, withIntermediateDirectories: false)
            XCTAssertNotNil(pin.availableURL)
            let other = ProjectArtifacts(location: ProjectLocation(root: app, storage: app))
            try other.restore()
            XCTAssertTrue(other.pins.isEmpty)
            try restored.setPinned(file, false)
            try index.restore()
            XCTAssertTrue(index.pins.isEmpty)
        }
    }

    func testLiveAndHistoricalEntriesMergeAcrossPageBoundary() async throws {
        try await withStorage { location in
            let journal = try ProjectJournal(storage: location.storage)
            let state = ProjectState()
            let index = ProjectArtifacts(location: location)
            try journal.transaction {
                for i in 0..<120 {
                    try journal.put(.init(agentID: "main", kind: .assistant, text: "[File](\(i).pdf)"))
                }
            }
            try await index.load(state: state)
            XCTAssertEqual(index.recents.count, 40)
            XCTAssertTrue(index.hasEarlier)
            var incoming = TranscriptItem(agentID: "main", kind: .assistant, text: "[File](0.pdf)", streaming: true)
            incoming = try journal.put(incoming)
            index.receive([incoming], state: state)
            XCTAssertEqual(index.recents.first?.name, "119.pdf")
            incoming.streaming = false
            incoming = try journal.put(incoming)
            index.receive([incoming, incoming], state: state)
            XCTAssertEqual(index.recents.first?.name, "0.pdf")
            XCTAssertEqual(index.recents.first?.messageID, incoming.id)
            XCTAssertEqual(index.recents.count, 41)
            while index.hasEarlier { try await index.load(state: state) }
            XCTAssertEqual(index.recents.count, 120)
            XCTAssertEqual(index.recents.last?.name, "1.pdf")
            let unique = Set(index.recents.map(\.id))
            XCTAssertEqual(unique.count, 120)
            for i in 0..<125 {
                let row = try journal.put(.init(agentID: "main", kind: .assistant, text: "[New](new-\(i).png)"))
                index.receive([row], state: state)
            }
            XCTAssertEqual(index.recents.count, 120)
            XCTAssertTrue(index.hasEarlier)
            while index.hasEarlier { try await index.load(state: state) }
            XCTAssertEqual(index.recents.count, 245)
            XCTAssertEqual(index.recents.last?.name, "1.pdf")
        }
    }
}

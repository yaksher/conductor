import Foundation
import XCTest
@testable import ConductorCore

final class TranscriptPagingTests: XCTestCase {
    func testForwardPrefetchDoesNotCountAsAnUnfinishedProjectChange() async throws {
        let requested = expectation(description: "Forward history request")
        let (gate, release) = AsyncStream<Void>.makeStream()
        let location = ProjectLocation(root: FileManager.default.temporaryDirectory)
        let client = ProjectClient(location: location, initialSnapshot: .init(), events: AsyncStream { $0.finish() }) { request in
            guard case .historyAfter = request else { throw ConductorError("Expected a forward read.") }
            requested.fulfill()
            for await _ in gate {}
            return .items([])
        }
        let read = Task { try await client.history("main", after: 123) }
        await fulfillment(of: [requested], timeout: 5)
        XCTAssertFalse(client.hasPendingActivity)
        release.finish()
        _ = try await read.value
    }

    func testLargeSparseHistoryTraversesEveryMatchingRowInBothDirections() throws {
        let storage = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: storage) }
        let journal = try ProjectJournal(storage: storage)
        var all = [Int64](), visible = [Int64](), worker = [Int64]()
        try journal.transaction {
            for index in 0..<12_017 {
                let isWorker = index.isMultiple(of: 4)
                let isVisible = !isWorker && !(4_000..<8_000).contains(index) && index.isMultiple(of: 17)
                // Include legacy rows without audience as well as overrides
                // that take precedence over the usual visibility of each kind.
                var row = TranscriptItem(id: "row-\(index)", agentID: isWorker ? "worker" : "main",
                                         kind: isVisible ? .tool : .assistant, text: "Row \(index)")
                if index.isMultiple(of: 3) {
                    row.kind = isVisible ? .report : .result
                } else {
                    row.audience = isVisible ? .user : .coordination
                }
                let sequence = try journal.put(row).sequence
                if isWorker {
                    worker.append(sequence)
                } else {
                    all.append(sequence)
                    if isVisible { visible.append(sequence) }
                }
            }
        }

        let reader = try ProjectJournal(storage: storage, readOnly: true)
        func check(_ id: String, filtered: Bool, expected: [Int64], pageSize: Int) throws {
            var before = Int64.max, after = Int64.min
            // Fetch one extra row as a lookahead. It must be the nearest row
            // on the next page, including across the long hidden interval.
            for offset in stride(from: 0, to: expected.count, by: pageSize) {
                let newer = try reader.history(id, after: after, limit: pageSize + 1, forUserOnly: filtered)
                let older = try reader.history(id, before: before, limit: pageSize + 1, forUserOnly: filtered)
                XCTAssertEqual(newer.map(\.sequence), Array(expected.dropFirst(offset).prefix(pageSize + 1)))
                XCTAssertEqual(older.map(\.sequence), Array(expected.dropLast(offset).suffix(pageSize + 1)))
                after = try XCTUnwrap(newer.prefix(pageSize).last?.sequence)
                before = try XCTUnwrap(older.suffix(pageSize).first?.sequence)
            }
            XCTAssertTrue(try reader.history(id, after: after, forUserOnly: filtered).isEmpty)
            XCTAssertTrue(try reader.history(id, before: before, forUserOnly: filtered).isEmpty)
        }
        try check("main", filtered: false, expected: all, pageSize: 499)
        try check("main", filtered: true, expected: visible, pageSize: 60)
        try check("worker", filtered: true, expected: worker, pageSize: 60)
        XCTAssertTrue(try reader.history("main", after: .max).isEmpty)
        XCTAssertTrue(try reader.history("main", before: .min).isEmpty)
        for limit in [Int.min, -1, 0, 501, Int.max] {
            XCTAssertThrowsError(try reader.history("main", after: 0, limit: limit))
            XCTAssertThrowsError(try reader.history("main", before: .max, limit: limit))
        }
    }

    func testCursorStillWorksWhenItsRowBecomesHiddenAndAnOlderQuoteIsRedacted() async throws {
        let fixture = try ProjectFixture()
        defer { withExtendedLifetime(fixture) {} }
        do {
            let journal = try ProjectJournal(storage: fixture.location.storage)
            try journal.put(.init(agentID: "main", kind: .assistant, text: "", streaming: true))
        }
        let engine = try ProjectEngine(location: fixture.location, provider: { TestProvider() })
        var source = TranscriptItem(agentID: "main", kind: .assistant, text: "Originally visible")
        source.audience = .user
        await engine.record(source)
        var live = TranscriptItem(agentID: "main", kind: .assistant, text: "In progress", streaming: true)
        live.reply = ReplyReference(source, in: .main)
        await engine.record(live)

        let initial = try await engine.history("main", after: 0, forUserOnly: true)
        let cursor = try XCTUnwrap(initial.first(where: { $0.id == source.id })?.sequence)
        XCTAssertEqual(initial.last?.reply?.itemID, source.id)
        XCTAssertEqual(initial.first?.failed, true)
        XCTAssertEqual(initial.first?.streaming, false)

        source.audience = .coordination
        await engine.record(source)
        let older = try await engine.history("main", before: cursor, limit: 1, forUserOnly: true)
        let newer = try await engine.history("main", after: cursor, limit: 1, forUserOnly: true)
        XCTAssertEqual(older, Array(initial.prefix(1)))
        XCTAssertEqual(newer.map(\.id), [live.id])
        XCTAssertEqual(newer.first?.streaming, true)
        XCTAssertNil(newer.first?.reply)
        let filtered = try await engine.history("main", forUserOnly: true)
        XCTAssertEqual(filtered, older + newer)
        let full = try await engine.history("main", after: cursor)
        XCTAssertEqual(full, newer)
        await engine.shutdown()
    }
}

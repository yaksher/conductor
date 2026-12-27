import AppKit
import SwiftUI
import XCTest
@testable import ConductorCore
@testable import ConductorKit

/// Sparse, stable journal sequences with a controllable transport delay. No
/// app services, live project, Git checkout or inference connection are used.
private actor History {
    nonisolated let messages: [TranscriptItem]
    private var pause = false
    private var delayed: CheckedContinuation<Void, Never>?
    private(set) var reads = 0

    init(_ messages: [TranscriptItem]) { self.messages = messages }

    nonisolated func client() -> ProjectClient {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        return ProjectClient(location: .init(root: root, storage: root), initialSnapshot: .init(),
                             events: AsyncStream { $0.finish() }) { try await self.reply($0) }
    }

    func delayNextRead() { pause = true }
    var waiting: Bool { delayed != nil }
    func resume() { delayed?.resume(); delayed = nil }

    private func waitIfPaused() async {
        guard pause else { return }
        pause = false
        await withCheckedContinuation { delayed = $0 }
    }

    private func reply(_ request: ProjectRPC) async throws -> ProjectReply {
        let page: [TranscriptItem]
        switch request {
        case .history(let id, let before, let limit, let filtered):
            page = messages.filter { $0.agentID == id && $0.sequence < before && (!filtered || $0.isForUser) }
                .suffix(limit).map { $0 }
        case .historyAfter(let id, let after, let limit, let filtered):
            page = Array(messages.lazy.filter { $0.agentID == id && $0.sequence > after && (!filtered || $0.isForUser) }
                .prefix(limit))
        case .replySource(let itemID, let id):
            await waitIfPaused()
            guard let row = messages.first(where: { $0.agentID == id && $0.id == itemID }) else {
                throw ConductorError("Missing source")
            }
            return .item(row)
        case .markRead: return .ok
        default: throw ConductorError("Unexpected fixture request")
        }
        reads += 1
        await waitIfPaused()
        return .items(page)
    }
}

@MainActor
final class TranscriptScrollTests: XCTestCase {
    private func row(_ n: Int) -> TranscriptItem {
        var row = TranscriptItem(id: "m-\(n)", agentID: "main", kind: .problem,
                                 text: "Message \(n)" + String(repeating: " with different widths", count: n % 12))
        row.sequence = Int64(n * 7)
        return row
    }

    private func waitFor(_ condition: () async -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for the transcript", file: file, line: line)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func findScroll(_ view: NSView) -> TranscriptScroller? {
        if let scroll = view as? TranscriptScroller { return scroll }
        return view.subviews.lazy.compactMap(findScroll).first
    }

    private func settle(_ host: NSView) async throws {
        for _ in 0..<5 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func testLiveEventsDuringInitialReadAndEvictionNeverSpliceDisjointPages() async throws {
        let history = History((1...500).map(row))
        let client = history.client()
        let viewport = Conversation()
        await history.delayNextRead()
        let initial = Task { try await viewport.load("main", client: client) }
        try await waitFor { await history.waiting }
        var updated = row(497)
        updated.text = "Updated during read"
        viewport.receive([row(4), updated, row(501)], for: "main")
        await history.resume()
        try await initial.value
        XCTAssertEqual(viewport.rows.map(\.sequence), (441...501).map { Int64($0 * 7) })
        XCTAssertEqual(viewport.rows.first { $0.id == updated.id }?.text, updated.text)

        try await viewport.load("main", client: client, direction: .earlier)
        await history.delayNextRead()
        let previous = Task { try await viewport.load("main", client: client, direction: .earlier) }
        try await waitFor { await history.waiting }
        viewport.receive((502...563).map(row), for: "main")
        await history.resume()
        try await previous.value
        XCTAssertEqual(viewport.rows.map(\.sequence), (384...563).map { Int64($0 * 7) })
        for n in 564...5_000 { viewport.receive([row(n)], for: "main") }
        XCTAssertLessThanOrEqual(viewport.rows.count, Conversation.windowLimit)
        XCTAssertEqual(viewport.rows.last?.id, "m-5000")
        XCTAssertFalse(viewport.hasLater)
        let anchor = viewport.rows[5]
        viewport.track(.init(message: .init(anchor), offset: -4), following: false)
        for n in 5_001...10_000 { viewport.receive([row(n)], for: "main") }
        XCTAssertTrue(viewport.hasLater)
        XCTAssertEqual(viewport.rows[5].id, anchor.id)
        XCTAssertLessThanOrEqual(viewport.rows.count, Conversation.windowLimit)
    }

    func testSparseHistoryTraversesBothDirectionsWithBoundedPayloads() async throws {
        let history = History((1...2_345).map(row))
        let client = history.client()
        let conversation = Conversation(forUserOnly: true)
        try await conversation.load("main", client: client)
        var visited = Set(conversation.rows.map(\.id))
        while conversation.hasEarlier {
            let first = try XCTUnwrap(conversation.rows.first)
            conversation.track(.init(message: .init(first), offset: -8), following: false)
            try await conversation.load("main", client: client, direction: .earlier)
            XCTAssertLessThanOrEqual(conversation.rows.count, Conversation.windowLimit)
            XCTAssertLessThan(try XCTUnwrap(conversation.rows.first).sequence, first.sequence)
            XCTAssertTrue(conversation.rows.contains { $0.id == first.id })
            visited.formUnion(conversation.rows.map(\.id))
        }
        XCTAssertEqual(visited.count, 2_345)
        XCTAssertTrue(conversation.hasLater)
        XCTAssertEqual(conversation.rows.first?.id, "m-1")
        visited = Set(conversation.rows.map(\.id))
        while conversation.hasLater {
            let last = try XCTUnwrap(conversation.rows.last)
            conversation.track(.init(message: .init(last), offset: -2), following: false)
            try await conversation.load("main", client: client, direction: .later)
            XCTAssertLessThanOrEqual(conversation.rows.count, Conversation.windowLimit)
            XCTAssertGreaterThan(try XCTUnwrap(conversation.rows.last).sequence, last.sequence)
            XCTAssertTrue(conversation.rows.contains { $0.id == last.id })
            visited.formUnion(conversation.rows.map(\.id))
        }
        XCTAssertEqual(visited.count, 2_345)
        XCTAssertEqual(conversation.rows.last?.id, "m-2345")
        let reads = await history.reads
        XCTAssertLessThan(reads, 82)
    }

    func testDetachedReaderRejectsLiveTailButAppliesChangesAndRedactsDelayedQuotes() async throws {
        var rows = (1...500).map(row)
        let source = rows[219]
        rows[159].reply = ReplyReference(source, in: .main)
        rows[239].reply = ReplyReference(source, in: .main)
        let history = History(rows)
        let client = history.client()
        let conversation = Conversation(forUserOnly: true, target: .init(rows[249]))
        try await conversation.load("main", client: client)
        let originalRevision = conversation.revision
        for n in 501...10_000 { conversation.receive([row(n)], for: "main") }
        XCTAssertEqual(conversation.revision, originalRevision)
        XCTAssertEqual(conversation.rows.last?.id, "m-310")
        XCTAssertNotNil(conversation.rows.first { $0.id == "m-240" }?.reply)
        await history.delayNextRead()
        let task = Task { try await conversation.load("main", client: client, direction: .earlier) }
        try await waitFor { await history.waiting }
        var hidden = source
        hidden.audience = .coordination
        var earlier = rows[149]
        earlier.audience = .coordination
        var changed = rows[174]
        changed.text = "Current content"
        conversation.receive([hidden, earlier, changed], for: "main")
        await history.resume()
        try await task.value
        XCTAssertFalse(conversation.rows.contains { $0.id == hidden.id || $0.id == earlier.id })
        XCTAssertEqual(conversation.rows.first { $0.id == changed.id }?.text, "Current content")
        XCTAssertEqual(conversation.rows.filter { $0.id == "m-160" || $0.id == "m-240" }.count, 2)
        XCTAssertTrue(conversation.rows.allSatisfy { $0.reply == nil })
    }

    func testDirectionReversalAndSwitchDuringDelayedFetch() async throws {
        let history = History((1...1200).map(row))
        let suite = UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let project = ProjectWindow(client: history.client(), preferences: preferences)
        project.show("main")
        let viewport = project.conversation
        try await waitFor { viewport.loaded }
        for _ in 0..<2 {
            let first = try XCTUnwrap(viewport.rows.first)
            viewport.track(.init(message: .init(first), offset: 0), following: false)
            try await viewport.load("main", client: project.client, direction: .earlier)
        }
        await history.delayNextRead()
        project.loadHistory(.earlier, in: viewport)
        try await waitFor { await history.waiting }
        viewport.track(nil, following: true)
        await history.resume()
        try await waitFor { !viewport.isLoading }
        XCTAssertFalse(viewport.hasLater)
        XCTAssertEqual(viewport.rows.last?.id, "m-1200")
        let oldRows = viewport.rows
        await history.delayNextRead()
        project.loadHistory(.earlier, in: viewport)
        try await waitFor { await history.waiting }
        project.setStreamMode(.fullStream)
        await history.resume()
        try await waitFor { !viewport.isLoading && project.conversation.loaded }
        XCTAssertFalse(viewport === project.conversation)
        XCTAssertEqual(viewport.rows, oldRows)
        XCTAssertFalse(project.conversation.forUserOnly)
        XCTAssertEqual(project.conversation.rows.count, Conversation.pageSize)

        // A late failed reply lookup must not cover a newer search result
        // with an alert, even when the two jumps are in the same thread.
        await history.delayNextRead()
        project.showOriginal(ReplyReference(row(1_501), in: .main))
        try await waitFor { await history.waiting }
        project.select(.conversation("main"), target: row(80))
        await history.resume()
        try await waitFor { project.conversation.loaded }
        XCTAssertEqual(project.conversation.historyTarget, "m-80")
        XCTAssertNil(project.error)
    }

    func testPrefixOffsetsPreserveAnchorThroughMeasurementAndEviction() throws {
        var layout = TranscriptLayout()
        let rows = (1...240).map(row)
        layout.replace(with: Array(rows.suffix(180)), width: 500)
        layout.measure(["m-61": 300, "m-96": 63, "m-100": 214], footer: 14)
        let previous = layout.frame(at: 39, width: 500).minY + 81.5
        let position = try XCTUnwrap(layout.position(at: previous))
        XCTAssertEqual(position.message.id, "m-100")
        XCTAssertEqual(position.offset, -81.5)
        layout.replace(with: Array(rows.prefix(180)), width: 340)
        layout.measure(["m-1": 800, "m-61": 525, "m-179": 902], footer: nil)
        let y = try XCTUnwrap(layout.origin(for: position))
        XCTAssertEqual(layout.frame(at: 99, width: 340).minY - y, -81.5, accuracy: 0.01)
        XCTAssertEqual(layout.range(from: y, to: y + 360).lowerBound, 99)
        XCTAssertEqual(layout.position(at: y)?.message.id, "m-100")
        XCTAssertEqual(layout.frame(at: 99, width: 340).height, 214)
        layout.measure(["m-100": 32], footer: nil)
        let shrunk = try XCTUnwrap(layout.origin(for: position))
        XCTAssertEqual(layout.position(at: shrunk)?.message.id, "m-100")
        layout.measure(["m-100": 214], footer: nil)
        XCTAssertEqual(layout.origin(for: position), y)
    }

    func testNativePrefetchEvictionResizeStreamingAndFollowing() async throws {
        _ = NSApplication.shared
        let history = History((1...1200).map(row))
        let project = ProjectWindow(client: history.client())
        project.show("main")
        let conversation = project.conversation
        try await waitFor { conversation.loaded }
        let host = NSHostingView(rootView: TranscriptView(project: project, conversation: conversation))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 370),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.isReleasedWhenClosed = false
        defer { window.close() }
        try await settle(host)
        let scroll = try XCTUnwrap(findScroll(host))
        let document = try XCTUnwrap(scroll.documentView)
        let clip = scroll.contentView
        XCTAssertGreaterThan(document.frame.height, clip.bounds.height)
        XCTAssertEqual(clip.bounds.maxY, document.frame.height, accuracy: 1)
        XCTAssertLessThan(document.subviews.count, Conversation.pageSize)
        func scrollTo(index: Int) {
            let y = scroll.geometry.frame(at: index, width: clip.bounds.width).minY + 6
            clip.scroll(to: CGPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(clip)
        }
        func check(_ id: String, file: StaticString = #filePath, line: UInt = #line) throws {
            let anchor = try XCTUnwrap(scroll.geometry.position(at: clip.bounds.minY), file: file, line: line)
            XCTAssertEqual(anchor.message.id, id, file: file, line: line)
            XCTAssertEqual(anchor.offset, -6, accuracy: 1, file: file, line: line)
        }

        for _ in 0..<5 {
            let before = try XCTUnwrap(conversation.rows.first)
            let anchor = conversation.rows[6].id
            scrollTo(index: 6)
            try await waitFor { conversation.rows.first?.id != before.id }
            try await settle(host)
            try check(anchor)
            XCTAssertFalse(conversation.following)
            XCTAssertLessThanOrEqual(conversation.rows.count, Conversation.windowLimit)
            XCTAssertLessThan(document.subviews.count, Conversation.pageSize)
        }
        XCTAssertTrue(conversation.hasLater)
        let reading = try XCTUnwrap(scroll.geometry.position(at: clip.bounds.minY))
        window.setContentSize(NSSize(width: 350, height: 440))
        try await settle(host)
        try check(reading.message.id)
        let i = try XCTUnwrap(conversation.rows.firstIndex { $0.id == reading.message.id })
        var changed = conversation.rows[i - 1]
        changed.text = String(repeating: "A long streaming line\n", count: 14)
        changed.streaming = true
        conversation.receive([changed, row(1201)], for: "main")
        try await settle(host)
        try check(reading.message.id)
        XCTAssertGreaterThan(scroll.geometry.frame(at: i - 1, width: 350).height, 150)
        XCTAssertFalse(conversation.rows.contains { $0.id == "m-1201" })

        for _ in 0..<6 where conversation.hasLater {
            let before = try XCTUnwrap(conversation.rows.last)
            let index = conversation.rows.count - 10
            let anchor = conversation.rows[index].id
            scrollTo(index: index)
            try await waitFor { conversation.rows.last?.id != before.id }
            try await settle(host)
            try check(anchor)
        }
        XCTAssertFalse(conversation.hasLater)
        clip.scroll(to: NSPoint(x: 0, y: document.frame.height - clip.bounds.height))
        scroll.reflectScrolledClipView(clip)
        try await settle(host)
        XCTAssertTrue(conversation.following)
        conversation.receive([row(1201)], for: "main")
        try await settle(host)
        XCTAssertEqual(clip.bounds.maxY, document.frame.height, accuracy: 1)
        window.setContentSize(NSSize(width: 530, height: 320))
        try await settle(host)
        XCTAssertEqual(clip.bounds.maxY, document.frame.height, accuracy: 1)
        XCTAssertNil(project.error)
    }

    func testNativeJumpCentersMarkdownUntilUserScrollThenTracksRedactionAndLatest() async throws {
        _ = NSApplication.shared
        var messages = (1...1200).map(row)
        messages[599].kind = .assistant
        messages[599].text = "**Found it**\n\n- First line\n- Second line\n- Third line"
        let target = messages[599]
        let history = History(messages)
        let project = ProjectWindow(client: history.client())
        project.select(.conversation("main"), target: target)
        try await waitFor { project.conversation.loaded }
        let host = NSHostingView(rootView: ThreadView(project: project))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 630),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.isReleasedWhenClosed = false
        defer { window.close() }
        try await settle(host)
        let scroll = try XCTUnwrap(findScroll(host))
        let clip = scroll.contentView
        let viewport = project.conversation
        let i = try XCTUnwrap(viewport.rows.firstIndex { $0.id == target.id })
        let targetFrame = scroll.geometry.frame(at: i, width: clip.bounds.width)
        XCTAssertGreaterThan(targetFrame.height, 80)
        XCTAssertEqual(clip.bounds.midY, targetFrame.midY, accuracy: 1)
        XCTAssertTrue(viewport.hasEarlier && viewport.hasLater)
        let reads = await history.reads
        XCTAssertEqual(reads, 2)

        let anchor = viewport.rows[i + 6]
        clip.scroll(to: CGPoint(x: 0, y: scroll.geometry.frame(at: i + 6, width: clip.bounds.width).minY + 9))
        scroll.reflectScrolledClipView(clip)
        try await settle(host)
        XCTAssertEqual(viewport.position?.message.id, anchor.id)
        var hidden = anchor
        hidden.audience = .coordination
        viewport.receive([hidden, row(1201)], for: "main")
        try await settle(host)
        let next = try XCTUnwrap(scroll.geometry.position(at: clip.bounds.minY))
        XCTAssertEqual(next.message.id, "m-607")
        XCTAssertEqual(next.offset, 0, accuracy: 1)
        XCTAssertEqual(viewport.position?.message.id, next.message.id)
        XCTAssertFalse(viewport.following)

        project.show("main")
        try await waitFor { project.conversation.loaded }
        try await settle(host)
        let latest = try XCTUnwrap(findScroll(host))
        XCTAssertEqual(project.conversation.rows.last?.id, "m-1200")
        XCTAssertTrue(project.conversation.following)
        XCTAssertFalse(project.conversation.hasLater)
        XCTAssertEqual(latest.contentView.bounds.maxY, try XCTUnwrap(latest.documentView).frame.height, accuracy: 1)
    }
}

import XCTest
@testable import ConductorMobile

@MainActor
final class TerminalTests: XCTestCase {
    private func finish(_ shell: TerminalSession) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while shell.phase != .ended && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(shell.phase, .ended)
        shell.stop()
    }

    func testBoundedWritesResizeAndCloseUseAcknowledgedCursor() async throws {
        let shell = TerminalSession()
        let id = UUID()
        var calls = [MobileTerminalRequest]()
        var received = Data()
        shell.display = { output in
            received.append(output)
            shell.resize(columns: 51, rows: 12)
            shell.input(Data(repeating: 1, count: 4097))
        }
        shell.start { request in
            calls.append(request)
            if calls.count == 4 { shell.stop() }
            return MobileTerminalResponse(sessionID: id, sequence: calls.count, offset: 2,
                                          output: calls.count == 1 ? Data([0, 255]) : Data())
        }
        try await finish(shell)
        XCTAssertEqual(received, Data([0, 255]))
        XCTAssertEqual(calls.map(\.action), [.start, .resize, .input, .input, .close])
        XCTAssertEqual(calls.map(\.sequence), [0, 1, 2, 3, 4])
        XCTAssertTrue(calls.dropFirst().allSatisfy { $0.sessionID == id && $0.offset == 2 })
        XCTAssertEqual(calls.compactMap { $0.input?.count }, [4096, 1])
        XCTAssertEqual(calls.dropFirst().first?.columns, 51)
    }

    func testLateStartClosesWithoutDisplayingOrSendingInput() async throws {
        let shell = TerminalSession()
        let id = UUID()
        var calls = [MobileTerminalRequest.Action]()
        shell.display = { _ in XCTFail("Output after stop") }
        shell.start { request in
            calls.append(request.action)
            shell.stop()
            shell.input(Data([3]))
            return MobileTerminalResponse(sessionID: id, sequence: 1, offset: 1, output: Data([65]))
        }
        try await finish(shell)
        XCTAssertEqual(calls, [.start, .close])
    }

    func testCompleteEscapedPreviewAndSingleUseApproval() async throws {
        let shell = TerminalSession()
        let suffix = "\r\nsecond\\n\t\u{1B}\u{202E}\u{2066}\u{200B}\u{FE0F}\u{2028}last"
        let prefix = String(repeating: "a", count: 4096 - suffix.utf8.count)
        let text = prefix + suffix
        var sent = [Data]()
        shell.display = { _ in
            shell.requestPaste(text) { _ in XCTFail("Automatic paste") }
            guard let review = shell.paste else { return XCTFail("Missing review") }
            XCTAssertEqual(review.byteCount, 4096)
            XCTAssertEqual(review.preview, prefix + "\\r\\n\nsecond\\\\n\\t\\u{1B}\\u{202E}\\u{2066}\\u{200B}\\u{FE0F}\\u{2028}\nlast")
            shell.confirmPaste(review) { sent.append(Data($0.utf8)) }
            shell.confirmPaste(review) { _ in XCTFail("Duplicate approval") }
            shell.stop()
        }
        shell.start { _ in MobileTerminalResponse(sessionID: UUID(), sequence: 1, offset: 1, output: Data([1])) }
        try await finish(shell)
        XCTAssertEqual(sent, [Data(text.utf8)])
    }

    func testCancelledAndPreviousShellApprovalsAreStale() async throws {
        var old: TerminalPaste?
        for _ in 0..<2 {
            let shell = TerminalSession()
            shell.display = { _ in
                let text = "one\u{202E}two"
                shell.requestPaste(text) { _ in XCTFail("Bidi control bypassed review") }
                guard let first = shell.paste else { return XCTFail("Expected review") }
                shell.cancelPaste(first)
                shell.requestPaste(text) { _ in XCTFail("Unexpected paste") }
                guard let current = shell.paste else { return XCTFail("Missing second review") }
                shell.confirmPaste(first) { _ in XCTFail("Cancelled review sent") }
                if let old {
                    shell.confirmPaste(old) { _ in XCTFail("Approval crossed shells") }
                    shell.cancelPaste(old)
                }
                XCTAssertTrue(shell.paste === current)
                old = current
                shell.stop()
                shell.confirmPaste(current) { _ in XCTFail("Sent after stop") }
            }
            shell.start { _ in MobileTerminalResponse(sessionID: UUID(), sequence: 1, offset: 1, output: Data([1])) }
            try await finish(shell)
            XCTAssertNotNil(old)
            XCTAssertNil(shell.paste)
        }
    }

    func testPasteGateAndNoReplayAfterLostWrite() async throws {
        let shell = TerminalSession()
        let id = UUID()
        var calls = [MobileTerminalRequest.Action]()
        shell.display = { _ in
            shell.requestPaste("first\rsecond") { _ in XCTFail("Unconfirmed paste") }
            XCTAssertEqual(shell.paste?.preview, "first\\r\nsecond")
            if let review = shell.paste { shell.cancelPaste(review) }
            shell.requestPaste(String(repeating: "a", count: 4097)) { _ in XCTFail("Oversize paste") }
            XCTAssertNotNil(shell.notice)
            shell.requestPaste("hello") { shell.input(Data($0.utf8)) }
        }
        shell.start { request in
            calls.append(request.action)
            if request.action == .input { throw URLError(.networkConnectionLost) }
            return MobileTerminalResponse(sessionID: id, sequence: 1, offset: 1, output: Data([42]))
        }
        try await finish(shell)
        XCTAssertEqual(calls, [.start, .input])
        XCTAssertNil(shell.paste)
    }

    func testDeniedAndInvalidResponsesNeverRender() async throws {
        for denied in [true, false] {
            let shell = TerminalSession()
            shell.display = { _ in XCTFail("Unvalidated output") }
            shell.start { _ in
                if denied { throw PhoneClientError.rejected(403) }
                return MobileTerminalResponse(sessionID: UUID(), sequence: 1, offset: 0, output: Data([1]))
            }
            try await finish(shell)
            XCTAssertTrue(shell.message?.contains(denied ? "revoked" : "interrupted") == true)
        }
    }

    func testRateLimitedPollRetainsCursorButInputNeverReplays() async throws {
        let shell = TerminalSession()
        let id = UUID()
        var calls = [MobileTerminalRequest]()
        shell.start { request in
            calls.append(request)
            if calls.count == 2 || request.action == .input { throw PhoneClientError.rateLimited(1) }
            if calls.count == 3 { shell.input(Data([65])) }
            return .init(sessionID: id, sequence: request.sequence + 1)
        }
        try await finish(shell)
        XCTAssertEqual(calls.map(\.action), [.start, .poll, .poll, .input])
        XCTAssertEqual(calls[1], calls[2])
        XCTAssertTrue(shell.message?.contains("won’t be retried") == true)
    }
}

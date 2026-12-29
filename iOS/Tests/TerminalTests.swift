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

    func testPasteGateAndNoReplayAfterLostWrite() async throws {
        let shell = TerminalSession()
        let id = UUID()
        var calls = [MobileTerminalRequest.Action]()
        shell.display = { _ in
            shell.requestPaste("first\rsecond") { _ in XCTFail("Unconfirmed paste") }
            XCTAssertEqual(shell.paste, "first\rsecond")
            shell.paste = nil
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

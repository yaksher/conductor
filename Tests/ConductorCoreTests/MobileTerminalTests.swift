import XCTest
@testable import ConductorCore

final class MobileTerminalTests: XCTestCase {
    private let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let start = MobileTerminalRequest(action: .start, columns: 80, rows: 24)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: home)
    }

    private func call(_ session: MobileTerminalSession, _ request: MobileTerminalRequest) async throws -> MobileTerminalResponse {
        let data = await session.handle(try JSONEncoder().encode(request))
        XCTAssertLessThanOrEqual(data.count, 65536)
        let response = try JSONDecoder().decode(MobileTerminalResponse.self, from: data)
        XCTAssertLessThanOrEqual(response.output.count, 16384)
        if response.error == nil {
            XCTAssertEqual(response.sequence, request.sequence + 1)
            XCTAssertEqual(response.offset, request.offset + response.output.count)
        }
        return response
    }

    func testInteractiveShellAndBounds() async throws {
        let session = MobileTerminalSession(home: home)
        defer { session.invalidate() }
        var state = try await call(session, start)
        let id = try XCTUnwrap(state.sessionID)
        let resize = MobileTerminalRequest(action: .resize, sessionID: id, sequence: state.sequence,
                                           offset: state.offset, columns: 100, rows: 33)
        state = try await call(session, resize)
        for request in [resize, start, state.next(.input, Data(repeating: 0, count: 4097)),
                        state.next(.input, Data()), state.next(.resize)] {
            let rejected = try await call(session, request)
            XCTAssertNotNil(rejected.error)
        }
        let command = "stty size; echo home=$HOME; [[ . -ef $HOME ]] && echo cwd=$HOME; echo path=$PATH; printf '%40000s' x; exit\n"
        let input = state.next(.input, Data(command.utf8))
        state = try await call(session, input)
        let replay = try await call(session, input)
        XCTAssertNotNil(replay.error)
        var output = state.output
        for _ in 0..<250 where !state.closed {
            try await Task.sleep(for: .milliseconds(20))
            state = try await call(session, state.next(.poll))
            output.append(state.output)
        }
        XCTAssertTrue(state.closed)
        let text = String(decoding: output, as: UTF8.self)
        XCTAssertTrue(text.contains("33 100"))
        XCTAssertTrue(text.contains("home=" + home.path))
        XCTAssertTrue(text.contains("cwd=" + home.path))
        XCTAssertTrue(text.contains("path=/usr/bin:/bin:/usr/sbin:/sbin"))
        XCTAssertGreaterThan(output.count, 40000)
    }

    func testForegroundInterrupt() async throws {
        let session = MobileTerminalSession(home: home)
        defer { session.invalidate() }
        var state = try await call(session, start)
        state = try await call(session, state.next(.input, Data("echo ready=$$; sleep 15\n".utf8)))
        var text = String(decoding: state.output, as: UTF8.self)
        for _ in 0..<150 where text.range(of: "ready=[0-9]+", options: .regularExpression) == nil {
            try await Task.sleep(for: .milliseconds(20))
            state = try await call(session, state.next(.poll))
            text += String(decoding: state.output, as: UTF8.self)
        }
        XCTAssertNotNil(text.range(of: "ready=[0-9]+", options: .regularExpression))
        try await Task.sleep(for: .milliseconds(100))
        state = try await call(session, state.next(.input, Data([3])))
        try await Task.sleep(for: .milliseconds(100))
        state = try await call(session, state.next(.input, Data("exit\n".utf8)))
        for _ in 0..<100 where !state.closed {
            try await Task.sleep(for: .milliseconds(20))
            state = try await call(session, state.next(.poll))
        }
        XCTAssertTrue(state.closed)
        XCTAssertNil(state.error)
    }

    func testDaemonSignalInheritanceAndAttachedJobs() async throws {
        // Never alter signal dispositions in the shared XCTest runner.
        let key = "CONDUCTOR_PTY_FIXTURE"
        let completionKey = "CONDUCTOR_PTY_COMPLETION"
        guard ProcessInfo.processInfo.environment[key] == "isolated-xctest" else {
            let process = Process()
            let file = home.appendingPathComponent("completed")
            process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            process.arguments = ["xctest", "-XCTest",
                                 "ConductorCoreTests.MobileTerminalTests/testDaemonSignalInheritanceAndAttachedJobs",
                                 Bundle(for: Self.self).bundlePath]
            process.environment = [key: "isolated-xctest", "PATH": "/usr/bin:/bin", "HOME": home.path,
                                   "TMPDIR": home.path, completionKey: file.path]
            try process.run()
            for _ in 0..<500 where process.isRunning { try await Task.sleep(for: .milliseconds(40)) }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                XCTFail("Timed out running isolated PTY test")
            }
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
            return
        }

        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        try await testForegroundInterrupt()

        let other = MobileTerminalSession(home: home)
        defer { other.invalidate() }
        let independent = try await call(other, start)
        XCTAssertNotNil(independent.sessionID)

        let session = MobileTerminalSession(home: home)
        defer { session.invalidate() }
        var state = try await call(session, start)
        // Ignore hangup so merely closing the master cannot pass the test.
        let command = """
        sh -c 'kill -TERM $$; echo survived > ignored'
        echo $$ > leader
        sh -c 'trap "" HUP; echo $$ > background; exec sleep 30' &
        sh -c 'trap "" HUP; echo $$ > foreground; exec sleep 30'

        """
        state = try await call(session, state.next(.input, Data(command.utf8)))
        func readPID(_ name: String) -> pid_t? {
            guard let text = try? String(contentsOf: home.appendingPathComponent(name)) else { return nil }
            return pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let files = ["leader", "background", "foreground"]
        for _ in 0..<150 where files.compactMap(readPID).count < files.count {
            try await Task.sleep(for: .milliseconds(20))
            state = try await call(session, state.next(.poll))
        }
        let pids = try files.map { try XCTUnwrap(readPID($0)) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent("ignored").path))
        XCTAssertEqual(Set(pids.map { getpgid($0) }).count, 3)
        for pid in pids { XCTAssertEqual(getsid(pid), pids[0]) }
        session.invalidate()
        for _ in 0..<150 where pids.contains(where: { kill($0, 0) == 0 }) {
            try await Task.sleep(for: .milliseconds(20))
        }
        for (file, pid) in zip(files, pids) {
            XCTAssertEqual(kill(pid, 0), -1, "\(file) survived terminal invalidation")
        }
        let poll = try await call(other, independent.next(.poll))
        XCTAssertNil(poll.error)
        XCTAssertFalse(poll.closed)
        other.invalidate()

        // Interactive zsh can reset inherited handlers itself. Verify the
        // pre-exec behavior independently in this disposable process.
        XCTAssertTrue(restoreTerminalSignals())
        for number in [SIGINT, SIGTERM] {
            var action = sigaction()
            XCTAssertEqual(sigaction(number, nil, &action), 0)
            XCTAssertNil(action.__sigaction_u.__sa_handler)
        }
        // The child XCTest runner may choose a different temporary directory.
        let completion = try XCTUnwrap(ProcessInfo.processInfo.environment[completionKey])
        try Data().write(to: URL(fileURLWithPath: completion), options: .withoutOverwriting)
    }

    func testRevokeAndRestart() async throws {
        let first = MobileTerminalSession(home: home)
        let old = try await call(first, start)
        first.invalidate()
        let denied = try await call(first, start)
        XCTAssertNotNil(denied.error)
        let second = MobileTerminalSession(home: home)
        defer { second.invalidate() }
        let fresh = try await call(second, start)
        XCTAssertNotEqual(old.sessionID, fresh.sessionID)
        let stale = try await call(second, old.next(.close))
        XCTAssertNotNil(stale.error)
        let closed = try await call(second, fresh.next(.close))
        XCTAssertTrue(closed.closed)
        XCTAssertNil(closed.error)
        let poll = try await call(second, fresh.next(.poll))
        XCTAssertNotNil(poll.error)
    }

    func testDisconnectReapsShellWithoutAnotherRequest() async throws {
        let session = MobileTerminalSession(home: home, disconnect: .milliseconds(500))
        defer { session.invalidate() }
        var state = try await call(session, start)
        state = try await call(session, state.next(.input, Data("echo $$ > shell.pid\n".utf8)))
        let file = home.appendingPathComponent("shell.pid")
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: file.path) {
            try await Task.sleep(for: .milliseconds(20))
            state = try await call(session, state.next(.poll))
        }
        let pid = try XCTUnwrap(Int32(try String(contentsOf: file).trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertEqual(kill(pid, 0), 0)
        for _ in 0..<150 where kill(pid, 0) == 0 {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(kill(pid, 0), -1)
        XCTAssertEqual(errno, ESRCH)
    }

    func testIdleAndDisconnectRequireExplicitStart() async throws {
        for session in [MobileTerminalSession(home: home, disconnect: .milliseconds(20)),
                        MobileTerminalSession(home: home, idle: .milliseconds(20))] {
            defer { session.invalidate() }
            let initial = try await call(session, start)
            try await Task.sleep(for: .milliseconds(60))
            let poll = try await call(session, initial.next(.poll))
            XCTAssertNotNil(poll.error)
            let fresh = try await call(session, start)
            XCTAssertNotEqual(fresh.sessionID, initial.sessionID)
        }
    }
}

private extension MobileTerminalResponse {
    func next(_ action: MobileTerminalRequest.Action, _ data: Data? = nil) -> MobileTerminalRequest {
        .init(action: action, sessionID: sessionID, sequence: sequence, offset: offset, input: data)
    }
}

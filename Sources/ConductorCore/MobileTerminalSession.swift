import Foundation
import Darwin

/// One grant for one paired device. All PTY ownership, I/O, timeout checks
/// and revocation are serialized by lock, including across token rotation.
final class MobileTerminalSession: @unchecked Sendable {
    private let lock = NSLock()
    private let home: URL
    private let disconnect: Duration
    private let idle: Duration
    private var valid = true
    private var terminal: MobileTerminalPTY?
    private var sequence = 0
    private var offset = 0
    private var lastRequest = ContinuousClock.now
    private var lastInput = ContinuousClock.now
    private var timer: DispatchSourceTimer?

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
         disconnect: Duration = .seconds(30), idle: Duration = .seconds(900)) {
        self.home = home
        self.disconnect = disconnect
        self.idle = idle
    }

    func invalidate() {
        lock.withLock {
            valid = false
            stop()
        }
    }

    private func stop() {
        timer?.cancel()
        timer = nil
        terminal = nil
    }

    private func expire() {
        let now = ContinuousClock.now
        if now - lastRequest >= disconnect || now - lastInput >= idle { stop() }
    }

    func handle(_ data: Data) async -> Data {
        let response: MobileTerminalResponse
        if data.count <= 16384, let request = try? JSONDecoder().decode(MobileTerminalRequest.self, from: data) {
            response = lock.withLock { process(request) }
        } else {
            response = .init(closed: true, error: "Invalid terminal request.")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return (try? encoder.encode(response)) ?? Data()
    }

    private func process(_ request: MobileTerminalRequest) -> MobileTerminalResponse {
        expire()
        let invalid = MobileTerminalResponse(closed: true, error: "Invalid terminal request.")
        let ended = MobileTerminalResponse(closed: true, error: "Terminal session ended.")
        guard valid, !Task.isCancelled else { return ended }

        var size: winsize?
        if request.action == .start || request.action == .resize {
            guard let rows = request.rows, (2...200).contains(rows),
                  let columns = request.columns, (10...400).contains(columns) else { return invalid }
            size = winsize(ws_row: UInt16(rows), ws_col: UInt16(columns), ws_xpixel: 0, ws_ypixel: 0)
        } else if request.rows != nil || request.columns != nil { return invalid }
        guard (request.action == .input) == (request.input != nil) else { return invalid }

        do {
            if request.action == .start, let size {
                guard request.sessionID == nil, request.offset == 0, request.sequence == 0 else { return invalid }
                guard terminal == nil else {
                    return .init(closed: true, error: "Terminal already open. Wait 30 seconds after disconnecting.")
                }
                terminal = try MobileTerminalPTY(home: home, size: size)
                sequence = 0
                offset = 0
                lastInput = .now
                let timer = DispatchSource.makeTimerSource()
                timer.schedule(deadline: .now() + 1, repeating: 1)
                timer.setEventHandler { [weak self] in
                    guard let self else { return }
                    self.lock.withLock { self.expire() }
                }
                self.timer = timer
                timer.resume()
            } else {
                guard let terminal, terminal.id == request.sessionID else { return ended }
                guard request.sequence == sequence, request.offset == offset else { return invalid }
                if let input = request.input {
                    guard (1...4096).contains(input.count) else { return invalid }
                    try terminal.send(input)
                    lastInput = .now
                }
                if let size { try terminal.resize(size) }
            }

            guard let terminal else { return ended }
            lastRequest = .now
            sequence += 1
            let (output, closed) = request.action == .close ? (Data(), true) : terminal.receive()
            offset += output.count
            if closed { stop() }
            return .init(sessionID: terminal.id, sequence: sequence, offset: offset, output: output, closed: closed)
        } catch {
            stop()
            return .init(closed: true, error: "Unable to start or communicate with the terminal.")
        }
    }
}

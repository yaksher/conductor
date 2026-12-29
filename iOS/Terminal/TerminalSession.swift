import Foundation
import Observation

/// An immutable snapshot. Object identity distinguishes even identical repeated pastes.
final class TerminalPaste: Identifiable {
    fileprivate let text: String
    let preview: String
    var byteCount: Int { text.utf8.count }

    static func requiresReview(_ text: String) -> Bool {
        text.unicodeScalars.contains(where: hidden)
    }

    private static func hidden(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator: return true
        default: return scalar.properties.isDefaultIgnorableCodePoint
        }
    }

    fileprivate init(_ text: String) {
        self.text = text
        var result = ""
        var afterCR = false
        for scalar in text.unicodeScalars {
            if afterCR && scalar != "\n" { result += "\n" }
            afterCR = scalar == "\r"
            switch scalar {
            case "\\": result += "\\\\"
            case "\r": result += "\\r"
            case "\n": result += "\\n\n"
            case "\t": result += "\\t"
            case _ where Self.hidden(scalar):
                result += "\\u{\(String(scalar.value, radix: 16, uppercase: true))}"
                if CharacterSet.newlines.contains(scalar) { result += "\n" }
            default: result.unicodeScalars.append(scalar)
            }
        }
        if afterCR { result += "\n" }
        preview = result
    }
}

/// A single, explicitly started shell. The only operation allowed after stop
/// is close, serialized behind any already dispatched request.
@MainActor @Observable
final class TerminalSession {
    typealias Transport = @MainActor (MobileTerminalRequest) async throws -> MobileTerminalResponse
    enum Phase { case ready, starting, running, closing, ended }
    private(set) var phase = Phase.ready
    private(set) var message: String?
    private(set) var paste: TerminalPaste?
    var notice: String?
    @ObservationIgnored var display: ((Data) -> Void)?
    @ObservationIgnored private var pending = Data()
    @ObservationIgnored private var size = Grid(columns: 80, rows: 24)
    @ObservationIgnored private var delay: Task<Void, Never>?

    private struct Grid: Equatable {
        let columns: Int
        let rows: Int
    }

    func resize(columns: Int, rows: Int) {
        size = Grid(columns: min(400, max(10, columns)), rows: min(200, max(2, rows)))
        delay?.cancel()
    }

    func input(_ data: Data) {
        guard phase == .running, !data.isEmpty else { return }
        guard data.count <= 16384 - pending.count else {
            stop("Input exceeded the buffer limit. The shell was disconnected.")
            return
        }
        pending.append(data)
        delay?.cancel()
    }

    func requestPaste(_ text: String, send: (String) -> Void) {
        guard phase == .running, paste == nil else { return }
        guard text.utf8.count <= 4096 else {
            notice = "Paste up to 4 KB at a time."
            return
        }
        if TerminalPaste.requiresReview(text) {
            paste = TerminalPaste(text)
        } else {
            send(text)
        }
    }

    func cancelPaste(_ review: TerminalPaste) {
        if paste === review { paste = nil }
    }

    func confirmPaste(_ review: TerminalPaste, send: (String) -> Void) {
        guard phase == .running, paste === review else { return }
        paste = nil
        send(review.text)
    }

    func stop(_ reason: String = "Disconnected.") {
        guard phase == .starting || phase == .running else { return }
        phase = .closing
        message = reason
        pending.removeAll()
        paste = nil
        delay?.cancel()
    }

    func start(using transport: @escaping Transport) {
        guard phase == .ready else { return }
        phase = .starting
        // Keep this task alive across dismissal to close even a late start.
        Task { await run(transport) }
    }

    private func run(_ transport: Transport) async {
        var grid = size
        var next = MobileTerminalRequest(action: .start, columns: grid.columns, rows: grid.rows)
        defer {
            pending.removeAll()
            paste = nil
            notice = nil
            display = nil
            phase = .ended
        }

        do {
            while true {
                if next.action == .start && phase == .closing { return }
                let reply: MobileTerminalResponse
                do {
                    reply = try await transport(next)
                } catch PhoneClientError.rateLimited(let seconds) where next.action == .poll {
                    // A poll refused before dispatch did not advance the PTY
                    // cursor. Never repeat input, start or an ambiguous write.
                    guard seconds <= 15 else { throw PhoneClientError.rateLimited(seconds) }
                    try await Task.sleep(for: .seconds(max(1, seconds)))
                    if phase == .closing {
                        _ = try await transport(.init(action: .close, sessionID: next.sessionID,
                                                      sequence: next.sequence, offset: next.offset))
                        return
                    }
                    continue
                }
                if reply.error != nil {
                    message = "The Mac declined or ended this shell. Check Terminal access in Mobile Control."
                    return
                }
                guard let id = reply.sessionID, next.sessionID == nil || id == next.sessionID,
                      reply.sequence == next.sequence + 1, reply.output.count <= 16384,
                      reply.offset == next.offset + reply.output.count, !reply.truncated else {
                    message = "Terminal output was interrupted or truncated. Disconnected."
                    return
                }
                if reply.closed {
                    message = "Shell closed."
                    return
                }
                if phase != .closing {
                    phase = .running
                    if !reply.output.isEmpty { display?(reply.output) }
                }
                if phase == .running && pending.isEmpty && size == grid && reply.output.count < 16384 {
                    let wait = Task<Void, Never> {
                        try? await Task.sleep(for: .milliseconds(reply.output.isEmpty ? 150 : 35))
                    }
                    delay = wait
                    await wait.value
                    delay = nil
                }

                func request(_ action: MobileTerminalRequest.Action, input: Data? = nil) -> MobileTerminalRequest {
                    MobileTerminalRequest(action: action, sessionID: id, sequence: reply.sequence,
                                          offset: reply.offset, input: input,
                                          columns: action == .resize ? grid.columns : nil,
                                          rows: action == .resize ? grid.rows : nil)
                }
                if phase == .closing {
                    _ = try await transport(request(.close))
                    return
                } else if grid != size {
                    grid = size
                    next = request(.resize)
                } else if !pending.isEmpty {
                    let bytes = Data(pending.prefix(4096))
                    pending.removeFirst(bytes.count)
                    next = request(.input, input: bytes)
                } else {
                    next = request(.poll)
                }
            }
        } catch PhoneClientError.rejected(403) {
            message = "Terminal access is off or was revoked. Enable it for this device in Mobile Control on the Mac."
        } catch {
            message = "Disconnected. \(error.localizedDescription) Input won’t be retried."
        }
    }
}

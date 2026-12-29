import Darwin
import Foundation

public enum RPCEvent: Sendable {
    case notification(method: String, params: JSONValue)
    case request(id: JSONValue, method: String, params: JSONValue)
    case disconnected(String)
}

public enum CodexTransportError: LocalizedError, Sendable {
    case notInstalled
    case notRunning
    case timedOut(String)
    case disconnected(String)
    case rpc(code: Int, message: String, data: JSONValue)

    public var errorDescription: String? {
        switch self {
        case .notInstalled: return "Install the Codex CLI or the ChatGPT desktop app to connect."
        case .notRunning: return "Codex is not connected."
        case .timedOut(let method): return "Codex timed out during \(method)."
        case .disconnected(let reason): return reason
        case .rpc(let code, let message, _): return "Codex (\(code)) — \(message)"
        }
    }
}

/// One app-server session per connection. The app server owns authentication,
/// permissions and model execution. Neither credentials nor stderr are logged.
public actor CodexTransport {
    public nonisolated let events: AsyncStream<RPCEvent>
    private let output: AsyncStream<RPCEvent>.Continuation
    private let executable: URL?
    private let arguments: [String]
    private enum State { case idle, connecting, ready, closed }
    private var state = State.idle
    private var server: (any CodexServer)?
    private nonisolated let nativeLibrary: (@Sendable () throws -> NativeCodexLibrary)?
    nonisolated var isEmbedded: Bool { nativeLibrary != nil }
    private var reader: Task<Void, Never>?
    private var frame = Data()
    private var nextID = 0
    private var awaitingInitialAccount: Bool
    private var initialAccountRequest: Int?

    private struct Pending {
        let result: CheckedContinuation<JSONValue, Error>
        let timer: Task<Void, Never>
        let expectsReply: Bool
        let deliveryThread: String?
        let confirmsDelivery: ((JSONValue) -> Bool)?
        var cancelWrite: (@Sendable () -> Void)?
        var written = false
    }
    private var pending: [Int: Pending] = [:]
    private(set) var ambiguousDeliveries = Set<String>()

    public init(executable: URL? = nil, arguments: [String] = ["app-server", "--stdio"],
                validatingInitialAccount: Bool = false) {
        awaitingInitialAccount = validatingInitialAccount
        (events, output) = AsyncStream.makeStream()
        self.executable = executable
        self.arguments = arguments
        nativeLibrary = Self.usesEmbedded(executable: executable, arguments: arguments,
                                          environment: ProcessInfo.processInfo.environment)
            ? { @Sendable in try NativeCodexLibrary.bundled.get() } : nil
    }

    static func usesEmbedded(executable: URL?, arguments: [String], environment: [String: String]) -> Bool {
        executable == nil && arguments == ["app-server", "--stdio"] && environment["CONDUCTOR_CODEX_BACKEND"] == "embedded"
    }

    init(nativeLibrary: @escaping @Sendable () throws -> NativeCodexLibrary) {
        (events, output) = AsyncStream.makeStream()
        executable = nil
        arguments = []
        awaitingInitialAccount = false
        self.nativeLibrary = nativeLibrary
    }

    deinit {
        reader?.cancel()
        output.finish()
        if state != .closed { server?.close() }
    }

    public static func findExecutable() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        // A project can insert its own bin/ into PATH. Launching that copy
        // would give repository code access to the user's Codex credentials.
        var candidates = ["/opt/homebrew/bin/codex", "/usr/local/bin/codex", "\(home)/.local/bin/codex",
                          "\(home)/.npm-global/bin/codex", "\(home)/.volta/bin/codex"]
        for folder in ["/Applications", "\(home)/Applications"] {
            for app in ["ChatGPT", "Codex"] {
                let resources = "\(folder)/\(app).app/Contents/Resources"
                candidates += ["\(resources)/codex-cli/bin/codex", "\(resources)/codex"]
            }
        }
        return candidates.first { path in
            let target = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            return (try? target.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                && FileManager.default.isExecutableFile(atPath: path)
        }.map { URL(fileURLWithPath: $0) }
    }

    /// Avoid command-line overrides of OAuth and managed-account selection.
    /// The session layer still checks account/read before requesting a turn.
    static let credentialOverrides: Set<String> = [
        "OPENAI_API_KEY", "CODEX_API_KEY", "AZURE_OPENAI_API_KEY", "OPENAI_BASE_URL",
        "CODEX_ACCESS_TOKEN", "OPENAI_FEDERATION_RULE_ID", "OPENAI_IDENTITY_TOKEN_FILE",
        "OPENAI_WORKLOAD_IDENTITY_CONTEXT"
    ]

    static func launchEnvironment(_ inherited: [String: String]) -> [String: String] {
        var environment = inherited.filter { !credentialOverrides.contains($0.key) }
        var path = ["/usr/bin", "/bin", "/usr/sbin", "/sbin", "/opt/homebrew/bin", "/usr/local/bin"]
        for part in (inherited["PATH"] ?? "").split(separator: ":") where part.hasPrefix("/") {
            let directory = String(part)
            if !path.contains(directory) { path.append(directory) }
        }
        environment["PATH"] = path.joined(separator: ":")
        return environment
    }

    public func start() async throws {
        guard state == .idle else { throw CodexTransportError.notRunning }
        state = .connecting
        do {
            try Task.checkCancellation()
            let process: any CodexServer
            if let nativeLibrary {
                process = NativeCodexServer(library: try nativeLibrary())
            } else {
                guard let url = executable ?? Self.findExecutable() else { throw CodexTransportError.notInstalled }
                process = try StdioServer(executable: url, arguments: arguments)
            }
            server = process
            // A single ordered consumer keeps terminal events behind all
            // preceding deltas, even when the process exits immediately.
            reader = Task { [weak self, chunks = process.chunks] in
                for await chunk in chunks {
                    guard let self, !Task.isCancelled else { return }
                    await self.consume(chunk)
                }
                await self?.endOfFile()
            }
            let info: JSONValue = ["name": "conductor", "title": "Conductor", "version": "0.1.0"]
            let capabilities: JSONValue = [
                "experimentalApi": true, "requestAttestation": false, "requiredHumanApproval": true,
                "mcpServerOpenaiFormElicitation": true
            ]
            let result = try await transmit([
                "method": "initialize", "params": ["clientInfo": info, "capabilities": capabilities]
            ], method: "initialize", expectsReply: true, timeout: 30)
            guard result.object != nil else {
                throw CodexTransportError.disconnected("Invalid Codex initialization response.")
            }
            _ = try await transmit(["method": "initialized"], method: "initialized")
            try Task.checkCancellation()
            guard state == .connecting else { throw CodexTransportError.notRunning }
            state = .ready
        } catch {
            await stop()
            throw error
        }
    }

    /// Cancellation ends the local wait. To stop an active model turn the
    /// caller must send turn/interrupt with that turn's exact identifiers.
    public func call(_ method: String, params: JSONValue, timeout: TimeInterval = 60) async throws -> JSONValue {
        guard state == .ready else { throw CodexTransportError.notRunning }
        return try await transmit(["method": .string(method), "params": params],
                                  method: method, expectsReply: true, timeout: timeout)
    }

    public func reply(id: JSONValue, result: JSONValue) async throws {
        _ = try await transmit(["id": id, "result": result], method: "request response")
    }

    public func reject(id: JSONValue, message: String) async throws {
        _ = try await transmit(["id": id, "error": ["code": -32601, "message": .string(message)]],
                               method: "request rejection")
    }

    /// Intentional shutdown finishes the stream silently. A lost connection
    /// emits exactly one disconnected event before finishing it.
    public func stop() async {
        close(reason: nil)
        await server?.waitForExit()
    }

    private func transmit(_ envelope: JSONValue, method: String, expectsReply: Bool = false,
                          timeout: TimeInterval = 60) async throws -> JSONValue {
        guard state != .closed, let server else { throw CodexTransportError.notRunning }
        guard timeout > 0, timeout < Double(UInt64.max / 1_000_000_000) else {
            throw CodexTransportError.timedOut(method)
        }
        nextID += 1
        let id = nextID
        if awaitingInitialAccount && method == "account/read" && initialAccountRequest == nil {
            initialAccountRequest = id
        }
        var message = envelope
        if expectsReply { message["id"] = .int(id) }
        var line = try JSONEncoder().encode(message)
        line.append(0x0A)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let timer = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
                    await self?.timeout(id: id, method: method)
                }
                let confirms: ((JSONValue) -> Bool)?
                switch (nativeLibrary != nil, method) {
                case (true, "turn/start"):
                    confirms = { $0["turn"]["id"].string?.isEmpty == false }
                case (true, "turn/steer"):
                    let expected = envelope["params"]["expectedTurnId"].string
                    confirms = { expected?.isEmpty == false && $0["turnId"].string == expected }
                default: confirms = nil
                }
                let thread = envelope["params"]["threadId"].string
                if let thread, confirms != nil || method == "thread/unsubscribe" {
                    ambiguousDeliveries.remove(thread)
                }
                pending[id] = Pending(result: continuation, timer: timer, expectsReply: expectsReply,
                                      deliveryThread: confirms == nil ? nil : thread,
                                      confirmsDelivery: confirms)
                pending[id]?.cancelWrite = server.write(line) { [weak self] code in
                    Task { await self?.didWrite(id: id, errorCode: code) }
                }
            }
        } onCancel: {
            Task { await self.resolve(id, .failure(CancellationError())) }
        }
    }

    private func timeout(id: Int, method: String) {
        guard let request = pending[id] else { return }
        resolve(id, .failure(CodexTransportError.timedOut(method)))
        if !request.written {
            // Never allow queued commands to surface later on a stalled pipe.
            close(reason: "Codex stopped reading requests.")
        }
    }

    private func didWrite(id: Int, errorCode: Int32) {
        if errorCode != 0 {
            close(reason: "The connection to Codex closed while sending a request.")
        } else if pending[id]?.expectsReply == false {
            resolve(id, .success(.null))
        } else {
            pending[id]?.written = true
        }
    }

    private func resolve(_ id: Int, _ result: Result<JSONValue, Error>) {
        guard let request = pending.removeValue(forKey: id) else { return }
        request.timer.cancel()
        request.cancelWrite?()
        // Once queued, even cancellation can race acceptance. Only a matching
        // acknowledgment or an explicit RPC rejection permits normal recovery.
        if let confirms = request.confirmsDelivery {
            switch result {
            case .success(let value) where confirms(value): break
            case .failure(CodexTransportError.rpc): break
            default:
                // EOF can follow a malformed reply before the caller resumes.
                // Keep this thread marked until it is released or used again.
                if let thread = request.deliveryThread { ambiguousDeliveries.insert(thread) }
                request.result.resume(throwing: UnconfirmedDelivery())
                return
            }
        }
        request.result.resume(with: result)
    }

    private func close(reason: String?) {
        guard state != .closed else { return }
        state = .closed
        reader?.cancel()
        server?.close()
        let error = reason.map(CodexTransportError.disconnected) ?? .notRunning
        // The provider's event relay can outrun the resumed RPC caller.
        // Preserve the same ambiguity on both paths before publishing EOF.
        for id in pending.keys { resolve(id, .failure(error)) }
        if let reason { output.yield(.disconnected(reason)) }
        output.finish()
        frame = Data()
    }

    private func endOfFile() {
        if !frame.isEmpty { receiveFrame() }
        close(reason: nativeLibrary == nil
              ? "Codex app-server exited. Check the Codex installation and its configuration."
              : "The embedded Codex session closed unexpectedly.")
    }

    /// Frame bytes before decoding so even split UTF-8 sequences survive. Each
    /// chunk is scanned once, including very large thread history responses.
    private func consume(_ chunk: Data) {
        var unread = chunk[...]
        while !unread.isEmpty && state != .closed {
            let newline = unread.firstIndex(of: 0x0A)
            frame.append(contentsOf: unread[..<(newline ?? unread.endIndex)])
            guard frame.count <= 64 * 1024 * 1024 else {
                close(reason: "Codex sent a message over the 64 MiB safety limit.")
                return
            }
            guard let newline else { return }
            receiveFrame()
            unread = unread[unread.index(after: newline)...]
        }
    }

    private func receiveFrame() {
        defer { frame.removeAll(keepingCapacity: frame.count < 128 * 1024) }
        if frame.last == 0x0D { frame.removeLast() }
        guard !frame.isEmpty else { return }
        guard let message = try? JSONDecoder().decode(JSONValue.self, from: frame), message.object != nil else {
            close(reason: "Codex sent an invalid JSON-RPC message.")
            return
        }
        let id = message["id"]
        let fields = message.object ?? [:]
        if fields["method"] != nil {
            guard let method = message["method"].string, !method.isEmpty, fields["result"] == nil,
                  fields["error"] == nil, fields["id"] == nil || id.int != nil || id.string != nil else {
                close(reason: "Codex sent an invalid JSON-RPC request.")
                return
            }
            if fields["id"] == nil {
                // The management handshake verifies the first account/read against
                // the host. Codex announces that initial account before replying.
                // Use wire order, since the event consumer can lag the reply.
                if awaitingInitialAccount && method == "account/updated" { return }
                output.yield(.notification(method: method, params: message["params"]))
            } else {
                output.yield(.request(id: id, method: method, params: message["params"]))
            }
            return
        }
        guard let number = id.int, (fields["result"] != nil) != (fields["error"] != nil) else {
            close(reason: "Codex sent an invalid JSON-RPC response.")
            return
        }
        // Late responses to cancelled or timed-out IDs cannot satisfy a
        // newer request. Client IDs are never recycled within a connection.
        guard pending[number]?.expectsReply == true else { return }
        if number == initialAccountRequest { awaitingInitialAccount = false }
        if let error = fields["error"] {
            guard let code = error["code"].int, let message = error["message"].string else {
                close(reason: "Codex sent an invalid JSON-RPC error.")
                return
            }
            resolve(number, .failure(CodexTransportError.rpc(code: code, message: message, data: error["data"])))
        } else {
            resolve(number, .success(message["result"]))
        }
    }
}

protocol CodexServer: AnyObject {
    var chunks: AsyncStream<Data> { get }
    func write(_ line: Data, completion: @escaping @Sendable (Int32) -> Void) -> (@Sendable () -> Void)?
    func close()
    func waitForExit() async
}

/// DispatchIO serializes stream writes and handles partial writes without
/// blocking an actor, including when the child stops reading its stdin.
private final class StdioServer: CodexServer {
    let chunks: AsyncStream<Data>
    private let process = Process()
    private let queue = DispatchQueue(label: "conductor.codex.stdio")
    private let input: DispatchIO
    private let output: DispatchIO
    private let termination = DispatchGroup()

    init(executable: URL, arguments: [String]) throws {
        let stdin = Pipe(), stdout = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        process.environment = CodexTransport.launchEnvironment(ProcessInfo.processInfo.environment)
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        // A broken child pipe must never terminate the containing Mac app.
        guard fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw POSIXError(.EIO)
        }
        let (bytes, sink) = AsyncStream<Data>.makeStream()
        chunks = bytes
        termination.enter()
        process.terminationHandler = { [queue, termination] child in
            let pid = child.processIdentifier
            // Foundation gives subprocesses a dedicated process group on
            // macOS. A grandchild retaining stdout must not keep this
            // connection alive after the server exits.
            if Self.signalRemainingGroup(pid, SIGTERM) {
                queue.asyncAfter(deadline: .now() + 0.75) {
                    _ = Self.signalRemainingGroup(pid, SIGKILL)
                    termination.leave()
                }
            } else {
                termination.leave()
            }
            // Usually read() completes promptly at EOF. This fallback covers
            // deliberately detached descendants still holding pipe handles.
            queue.asyncAfter(deadline: .now() + 2) { sink.finish() }
        }
        do {
            try process.run()
        } catch {
            termination.leave()
            sink.finish()
            throw error
        }

        func stream(_ file: FileHandle, on queue: DispatchQueue) -> DispatchIO {
            DispatchIO(type: .stream, fileDescriptor: file.fileDescriptor, queue: queue) { _ in try? file.close() }
        }
        input = stream(stdin.fileHandleForWriting, on: queue)
        output = stream(stdout.fileHandleForReading, on: queue)
        output.setLimit(lowWater: 1)
        output.setLimit(highWater: 64 * 1024)
        output.read(offset: 0, length: .max, queue: queue) { done, data, _ in
            if let data, !data.isEmpty { sink.yield(Data(data)) }
            if done { sink.finish() }
        }
    }

    /// Only address a former group while its leader's PID is unallocated.
    /// Never signal the group of the calling process or a recycled PID.
    private static func signalRemainingGroup(_ pid: pid_t, _ signal: Int32) -> Bool {
        guard pid > 1, pid != getpgrp(), getpgid(pid) < 0, errno == ESRCH else { return false }
        return kill(-pid, signal) == 0
    }

    func write(_ line: Data, completion: @escaping @Sendable (Int32) -> Void) -> (@Sendable () -> Void)? {
        let bytes = line.withUnsafeBytes { DispatchData(bytes: $0) }
        input.write(offset: 0, data: bytes, queue: queue) { done, _, code in
            if done { completion(code) }
        }
        return nil
    }

    func close() {
        input.close(flags: .stop)
        // Continue draining stdout during shutdown. Closing the read end
        // immediately can break a final write before Codex saves its state.
        termination.notify(queue: queue) { [output] in output.close(flags: .stop) }
        // Give Codex a chance to persist sessions on EOF, then reap a hung child.
        queue.asyncAfter(deadline: .now() + 0.75) { [process] in
            if process.isRunning { process.terminate() }
        }
        queue.asyncAfter(deadline: .now() + 2) { [process] in
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }

    func waitForExit() async {
        await withCheckedContinuation { continuation in
            termination.notify(queue: queue) { continuation.resume() }
        }
    }
}

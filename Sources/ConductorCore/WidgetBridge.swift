import Darwin
import Foundation

/// Anonymous pipes exist only for the lifetime of an explicitly launched widget.
/// Ordinary output goes to stderr. The grant stays in the desktop process.
package final class WidgetBridge: @unchecked Sendable {
    typealias Invoke = @Sendable (String, JSONValue) async throws -> String
    let invoke: Invoke
    let file: URL?
    private let requests = Pipe()
    private let replies = Pipe()
    private var pending = Data()
    private var response = Data()

    init(file: URL?, invoke: @escaping Invoke) {
        self.file = file
        self.invoke = invoke
    }

    private static let preamble = #"""
    exec 3>&1 4<&0 1>&2 0</dev/null
    function conductor {
        local payload reply
        if (( $# != 2 )); then print -u2 'Usage: conductor project_tool JSON'; return 2; fi
        payload=$(print -rn -- "$2" | /usr/bin/base64 | /usr/bin/tr -d '\n') || return 1
        print -r -u3 -- "$1 $payload" || return 1
        IFS= read -r -u4 reply || return 1
        if [[ "$reply" = "ok "* ]]; then
            print -rn -- "${reply#* }" | /usr/bin/base64 -D
            print
        else
            print -rn -- "${reply#* }" | /usr/bin/base64 -D >&2
            print -u2
            return 1
        fi
    }
    """#

    func configure(_ child: Process, command: LocalCommand) throws {
        let input = requests.fileHandleForReading.fileDescriptor
        let output = replies.fileHandleForWriting.fileDescriptor
        guard fcntl(input, F_SETFL, O_NONBLOCK) == 0, fcntl(output, F_SETFL, O_NONBLOCK) == 0,
              fcntl(output, F_SETNOSIGPIPE, 1) == 0 else { throw ConductorError("Cannot open the widget tool pipes.") }
        child.standardInput = replies
        child.standardOutput = requests
        child.arguments = ["-f", "-c", Self.preamble + "\n" + command.source]
        var environment = child.environment ?? [:]
        environment["WIDGET_FILE"] = file?.path ?? ""
        environment["CONDUCTOR_PROJECT"] = command.directory.path
        environment["CONDUCTOR_APP"] = Bundle.main.bundleURL.path
        child.environment = environment
    }

    // Called serially from the command's cancellable I/O loop. Never block on a
    // child that stopped reading, and never interpret a result as shell code.
    func service() async throws {
        if !response.isEmpty {
            let count = response.withUnsafeBytes { write(replies.fileHandleForWriting.fileDescriptor, $0.baseAddress, $0.count) }
            if count > 0 { response.removeFirst(count) }
            else if count < 0 && errno != EAGAIN && errno != EINTR { throw ConductorError("Widget reply pipe closed.") }
            return
        }
        if !pending.contains(10) {
            var buffer = [UInt8](repeating: 0, count: 32768)
            let count = read(requests.fileHandleForReading.fileDescriptor, &buffer, buffer.count)
            if count > 0 { pending.append(contentsOf: buffer.prefix(count)) }
            guard pending.count <= 1024 * 1024 else { throw ConductorError("Widget request exceeds 1 MiB.") }
        }
        guard let newline = pending.firstIndex(of: 10) else { return }
        let parts = String(decoding: pending[..<newline], as: UTF8.self).split(separator: " ", maxSplits: 1)
        pending.removeSubrange(...newline)
        do {
            guard parts.count == 2, let data = Data(base64Encoded: String(parts[1])),
                  let args = try? JSONDecoder().decode(JSONValue.self, from: data), args.object != nil else {
                throw ConductorError("Expected a tool name and a JSON object.")
            }
            let result = try await invoke(String(parts[0]), args)
            response = Data(("ok " + Data(result.utf8).base64EncodedString() + "\n").utf8)
        } catch {
            response = Data(("error " + Data(error.localizedDescription.utf8).base64EncodedString() + "\n").utf8)
        }
    }
}

// Both the hosted desktop and the in-process desktop run the same reviewed
// command. Only the host that issued the grant can service calls or revoke it.
package protocol WidgetHost: Sendable {
    var location: ProjectLocation { get }
    func beginWidget(_ widget: ProjectWidget) async throws -> UUID
    func widgetCall(_ run: UUID, name: String, args: JSONValue) async throws -> String
    func endWidget(_ run: UUID) async throws
}

extension ProjectClient: WidgetHost {}
extension ProjectEngine: WidgetHost {}

package extension WidgetHost {
    func executeWidget(_ widget: ProjectWidget, file: URL?, command: LocalCommand,
                       progress: @Sendable (LocalCommand.Output) async -> Void) async throws -> Int32 {
        guard command.directory == location.root, command.source == widget.script,
              LocalCommand.reviewable(command.source), file?.isFileURL != false else {
            throw ConductorError("The reviewed widget or its working directory changed.")
        }
        let run = try await beginWidget(widget)
        let bridge = WidgetBridge(file: file) { [self] name, args in
            try await widgetCall(run, name: name, args: args)
        }
        do {
            let result = try await command.execute(bridge: bridge, progress: progress)
            try await endWidget(run)
            return result
        } catch {
            try? await endWidget(run)
            throw error
        }
    }
}

import SwiftUI
import ConductorCore

extension ProjectWindow {
    var onRunShell: ((String) -> Void)? {
        guard let selectedID else { return nil }
        return reviewAction(agentID: selectedID)
    }

    var onRunProjectShell: ((String) -> Void)? { reviewAction(agentID: nil) }

    private func reviewAction(agentID: String?) -> ((String) -> Void)? {
        guard let path = commandDirectory(for: agentID) else { return nil }
        return { [weak self] source in
            guard let self, self.sheet == nil, LocalCommand.reviewable(source),
                  self.commandDirectory(for: agentID) == path else { return }
            self.sheet = .localCommand(LocalCommand(source: source, directory: path, agentID: agentID))
        }
    }

    func commandDirectory(for agentID: String?) -> URL? {
        guard connected, !remoteMode, [.solo, .hosting].contains(snapshot.multiplayer.mode) else { return nil }
        var path = location.root
        if let agentID {
            guard selectedID == agentID, let target = state.agents[agentID], !target.retired else { return nil }
            if target.workspaceID != nil {
                guard let workspace = state.workspace(for: target) else { return nil }
                path = workspace.git.path
            }
        }
        path = path.resolvingSymlinksInPath()
        guard path.isFileURL, LocalCommand.reviewable(path.path), !path.path.contains("\n"), !path.path.contains("\t"),
              FileManager.default.isExecutableFile(atPath: path.path),
              (try? path.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { return nil }
        return path
    }
}

@MainActor @Observable
final class LocalCommandReview {
    enum Phase: Equatable {
        case reviewing, running, stopping, finished(String)
    }

    private(set) var phase = Phase.reviewing
    private(set) var output = LocalCommand.Output()
    private var job: Task<Void, Never>?
    let command: LocalCommand

    init(_ command: LocalCommand) { self.command = command }

    typealias Launch = @Sendable (LocalCommand, @Sendable (LocalCommand.Output) async -> Void) async throws -> Int32

    func confirm(currentDirectory: URL?, launch: @escaping Launch = { try await $0.execute(progress: $1) }) {
        guard phase == .reviewing else { return }
        guard currentDirectory == command.directory, LocalCommand.reviewable(command.source) else {
            phase = .finished("The command or its working directory is no longer available.")
            return
        }
        phase = .running
        job = Task {
            do {
                try Task.checkCancellation()
                let status = try await launch(command) { [weak self] output in
                    await self?.update(output)
                }
                try Task.checkCancellation()
                phase = .finished("Exited with status \(status)")
            } catch {
                phase = .finished(Task.isCancelled ? "Cancelled" : error.localizedDescription)
            }
            job = nil
        }
    }

    private func update(_ value: LocalCommand.Output) { output = value }

    func cancel() {
        switch phase {
        case .reviewing: phase = .finished("Cancelled")
        case .running:
            phase = .stopping
            job?.cancel()
        default: break
        }
    }
}

struct LocalCommandSheet: View {
    let project: ProjectWindow
    @State private var review: LocalCommandReview
    @Environment(\.dismiss) private var dismiss

    init(project: ProjectWindow, command: LocalCommand) {
        self.project = project
        _review = State(initialValue: LocalCommandReview(command))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Run a local command").font(.title2.bold())
            Text("This runs in /bin/zsh on this Mac with your permissions, outside the Codex sandbox. Review every line before continuing.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text("Working directory").font(.headline)
            Text(verbatim: review.command.directory.path)
                .font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Text("Command").font(.headline)
            panel(review.command.source)
            if review.phase != .reviewing {
                Text(review.output.truncated ? "Output · first 64 KiB" : "Output").font(.headline)
                panel(String(decoding: review.output.bytes, as: UTF8.self))
            }
            HStack {
                switch review.phase {
                case .reviewing:
                    Spacer()
                    Button("Cancel") { review.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Run Locally") {
                        review.confirm(currentDirectory: project.commandDirectory(for: review.command.agentID))
                    }.buttonStyle(.borderedProminent)
                case .running, .stopping:
                    ProgressView().controlSize(.small)
                    Text(review.phase == .running ? "Running" : "Stopping…")
                    Spacer()
                    Button("Stop") { review.cancel() }.disabled(review.phase == .stopping)
                case .finished(let status):
                    Text(verbatim: status).textSelection(.enabled)
                    Spacer()
                    Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }
        }
        .padding(24)
        .frame(width: 600)
        .interactiveDismissDisabled(review.phase == .running || review.phase == .stopping)
        .onDisappear { review.cancel() }
    }

    private func panel(_ text: String) -> some View {
        ScrollView {
            Text(verbatim: text).font(.system(size: 13, design: .monospaced))
                .textSelection(.enabled).lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading).padding(10)
        }
        .frame(height: 145)
        .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
    }
}

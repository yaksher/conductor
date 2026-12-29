import SwiftUI

struct OverviewView: View {
    @Environment(MobileStore.self) private var store
    @State private var pendingPause: PauseConfirmation?

    var body: some View {
        List {
            if let project = store.snapshot {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(project.project).font(.title2.bold())
                        Label(project.paused ? "Paused" : project.ready ? "Ready" : "Unavailable",
                              systemImage: project.paused ? "pause.circle" : project.ready ? "checkmark.circle" : "exclamationmark.circle")
                            .foregroundStyle(.secondary)
                    }
                    if let command = ProjectCommand.toggle(project) {
                        Button(project.paused ? "Resume project" : "Pause project",
                               systemImage: project.paused ? "play.fill" : "pause.fill") {
                            pendingPause = PauseConfirmation(request: command, scope: store.scopeID, name: project.project)
                        }
                        .disabled(!store.canWrite || store.isWriting)
                    }
                }

                if !project.capacity.isEmpty {
                    Section("Capacity") {
                        ForEach(project.capacity.indices, id: \.self) { index in
                            let row = project.capacity[index]
                            LabeledContent(row.role.capitalized, value: "\(row.running) of \(row.limit) running")
                        }
                    }
                }
                if !project.usage.isEmpty {
                    Section("Usage") {
                        ForEach(project.usage.indices, id: \.self) { index in
                            let row = project.usage[index]
                            VStack(alignment: .leading, spacing: 6) {
                                ProgressView(value: min(100, max(0, row.usedPercent)), total: 100) {
                                    Text(row.name)
                                } currentValueLabel: {
                                    Text("\(row.usedPercent.formatted(.number.precision(.fractionLength(0...1))))% used")
                                }
                                if let reset = row.resetsAt {
                                    Text("Resets \(Date(timeIntervalSince1970: reset).formatted())")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }

                Section("Threads") {
                    ForEach(project.threads, id: \.id) { thread in
                        NavigationLink(value: thread.id) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(thread.name).font(.headline)
                                Text([thread.role.capitalized, thread.status,
                                      thread.queued > 0 ? "\(thread.queued) queued" : ""]
                                    .filter { !$0.isEmpty }.joined(separator: " · "))
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if project.threads.isEmpty { Text("No threads").foregroundStyle(.secondary) }
                    if project.truncated { Text("Showing a partial project snapshot.").font(.footnote) }
                }
            } else {
                ContentUnavailableView("Project unavailable", systemImage: "folder.badge.questionmark",
                                       description: Text("Pull to refresh."))
            }
        }
        .navigationTitle("Overview")
        .refreshable { await store.refresh() }
        .confirmationDialog(pendingPause?.request.action == .pauseProject ? "Pause this project?" : "Resume this project?",
                            isPresented: Binding(get: { pendingPause != nil },
                                                 set: { if !$0 { pendingPause = nil } }),
                            titleVisibility: .visible, presenting: pendingPause) { confirmation in
            let request = confirmation.request
            Button(request.action == .pauseProject ? "Pause project" : "Resume project") {
                Task { _ = await store.perform(request, scopeID: confirmation.scope) }
            }
        } message: { confirmation in
            if confirmation.request.action == .pauseProject {
                Text("Pausing \(confirmation.name) interrupts active turns.")
            } else {
                Text("Resuming \(confirmation.name) also releases threads you paused individually.")
            }
        }
    }

    private struct PauseConfirmation {
        let request: MobileRequest
        let scope: UUID
        let name: String
    }
}

enum ProjectCommand {
    static func toggle(_ project: MobileSnapshot) -> MobileRequest? {
        let action: MobileRequest.Action = project.paused ? .resumeProject : .pauseProject
        guard let revision = project.revision, project.actions.contains(action) else { return nil }
        return MobileRequest(id: UUID().uuidString, action: action, revision: revision)
    }
}

import SwiftUI

extension MobileThread {
    func matchesChatSearch(_ query: String) -> Bool {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty || [name, role, status, id, paused ? "paused" : running ? "running" : ""]
            .contains { $0.localizedCaseInsensitiveContains(term) }
    }
}

struct ChatListView: View {
    @Environment(MobileStore.self) private var store
    @State private var query = ""
    @State private var creation: ChatForm?

    var body: some View {
        let threads = store.snapshot?.threads.filter { $0.matchesChatSearch(query) } ?? []
        List {
            ForEach(threads, id: \.id) { thread in
                NavigationLink(value: thread.id) {
                    HStack(spacing: 12) {
                        Image(systemName: thread.role == "conductor" ? "waveform" :
                                thread.role == "coordinator" ? "person.2" : "terminal")
                            .foregroundStyle(.tint)
                            .frame(width: 40, height: 40)
                            .background(Color.accentColor.opacity(0.1), in: Circle())
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: thread.name).font(.headline)
                            Text(verbatim: thread.role.capitalized + " · " + (thread.paused ? "Paused" : thread.status))
                                .font(.subheadline).foregroundStyle(.secondary)
                            if thread.queued > 0 {
                                Text("\(thread.queued) queued").font(.caption)
                            }
                        }
                        Spacer()
                        if store.snapshot?.approvals.contains(where: { $0.agentID == thread.id }) == true {
                            Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
                                .accessibilityLabel("Review requested")
                        } else if thread.running && !thread.paused {
                            Image(systemName: "play.circle.fill").foregroundStyle(.green)
                                .accessibilityLabel("Running")
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            if store.snapshot?.truncated == true {
                Text("Some project items are only available on the Mac.").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .listStyle(.plain)
        .overlay {
            if threads.isEmpty && store.isRefreshing && store.snapshot == nil {
                ProgressView()
            } else if threads.isEmpty && !query.isEmpty {
                ContentUnavailableView.search(text: query)
            } else if threads.isEmpty {
                ContentUnavailableView("No chats", systemImage: "bubble.left.and.bubble.right")
            }
        }
        .searchable(text: $query, prompt: "Search agents, roles or status")
        .refreshable { await store.refresh() }
        .navigationTitle("Chats")
        .toolbar {
            if let snapshot = store.snapshot, snapshot.actions.contains(.dispatch), let revision = snapshot.revision {
                Button("New agent", systemImage: "square.and.pencil") {
                    creation = ChatForm(scope: store.scopeID, revision: revision, thread: nil)
                }.disabled(!store.canWrite)
            }
        }
        .sheet(item: $creation) { ChatManagement(form: $0) }
    }
}

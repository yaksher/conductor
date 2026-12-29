import SwiftUI

struct BoardView: View {
    @Environment(MobileStore.self) private var store
    @State private var draft: BoardDraft?
    @State private var search = ""

    private var writable: Bool {
        guard let snapshot = store.snapshot else { return false }
        return store.canWrite && !store.isWriting && (snapshot.actions.contains(.post) || snapshot.actions.contains(.dm))
    }

    var body: some View {
        let matches = store.posts.filter { post in
            search.isEmpty || ([post.sender, post.recipient ?? "", post.text] + post.tags.map { "#\($0)" })
                .contains { $0.localizedStandardContains(search) }
        }
        List {
            if matches.isEmpty {
                ContentUnavailableView(search.isEmpty ? "No posts yet" : "No matching posts loaded",
                                       systemImage: "text.bubble")
            }
            ForEach(matches.sorted { $0.timestamp > $1.timestamp }, id: \.id) { post in
                VStack(alignment: .leading, spacing: 8) {
                    Text(post.sender + (post.recipient.map { " → \($0)" } ?? ""))
                        .font(.headline)
                    Text("#\(post.id) · \(Date(timeIntervalSince1970: post.timestamp).formatted())")
                        .font(.caption).foregroundStyle(.secondary)
                    if post.recipient != nil {
                        Label("Public DM", systemImage: "person.2").font(.caption.bold())
                    }
                    Text(post.text).textSelection(.enabled)
                    if post.truncated { Text("Post shortened").font(.caption).foregroundStyle(.secondary) }
                    if !post.tags.isEmpty {
                        Text(post.tags.map { "#" + $0 }.joined(separator: "  ")).foregroundStyle(Color.accentColor)
                    }
                    if store.snapshot?.actions.contains(.post) == true {
                        Button("Reply on board", systemImage: "arrowshape.turn.up.left") {
                            draft = BoardDraft(scope: store.scopeID, reply: post)
                        }.buttonStyle(.borderless).disabled(!writable)
                    }
                }.padding(.vertical, 5)
            }
            if store.hasOlderPosts {
                Button("Load older posts") { Task { await store.loadOlderPosts() } }
                    .disabled(store.isLoadingOlder)
            }
        }
        .navigationTitle("Board")
        .searchable(text: $search, prompt: "Posts, people and tags")
        .refreshable { await store.refresh() }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("New post", systemImage: "square.and.pencil") {
                    draft = BoardDraft(scope: store.scopeID)
                }.disabled(!writable)
            }
        }
        .sheet(item: $draft) { value in
            BoardEditor(draft: value)
        }
    }
}

struct BoardDraft: Identifiable {
    let id = UUID()
    let scope: UUID
    let reply: MobilePost?
    var recipient = ""
    var text = ""
    var tags = ""

    init(scope: UUID, reply: MobilePost? = nil) {
        self.scope = scope
        self.reply = reply
        tags = reply?.tags.joined(separator: " ") ?? ""
    }

    var bodyText: String {
        (reply.map { "Re #\($0.id) (\($0.sender))\n" } ?? "") + text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var parsedTags: [String] {
        tags.split { $0.isWhitespace || $0 == "," }.map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: "#")) }
    }

    var invalidTags: Bool {
        guard recipient.isEmpty else { return false }
        return parsedTags.count > 16 || parsedTags.contains { tag in
            tag.isEmpty || tag.utf8.count > 40 || !tag.allSatisfy { $0.isLetter || $0.isNumber || "-_./".contains($0) }
        }
    }

    func request(for snapshot: MobileSnapshot) -> MobileRequest? {
        let action: MobileRequest.Action = recipient.isEmpty ? .post : .dm
        guard !invalidTags, let revision = snapshot.revision, snapshot.actions.contains(action),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, bodyText.utf8.count <= 8192
        else { return nil }
        var request = MobileRequest(id: UUID().uuidString, action: action, revision: revision, text: bodyText)
        if action == .dm {
            guard snapshot.threads.contains(where: { $0.id == recipient }) else { return nil }
            request.agentID = recipient
        } else if !parsedTags.isEmpty {
            request.tags = parsedTags
        }
        return request
    }
}

private struct BoardEditor: View {
    @Environment(MobileStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State var draft: BoardDraft
    @State private var sending = false
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            Form {
                if let snapshot = store.snapshot, store.scopeID == draft.scope {
                    Section {
                        if let post = draft.reply {
                            Text("Replying to #\(post.id) · \(post.sender)").font(.headline)
                            Text(post.text).lineLimit(3).foregroundStyle(.secondary)
                        } else {
                            Picker("To", selection: $draft.recipient) {
                                if snapshot.actions.contains(.post) {
                                    Text("Project board").tag("")
                                } else {
                                    Text("Choose recipient").tag("")
                                }
                                if snapshot.actions.contains(.dm) {
                                    ForEach(snapshot.threads, id: \.id) { thread in
                                        Text("\(thread.name) · \(thread.role)").tag(thread.id)
                                    }
                                }
                            }
                        }
                    } footer: {
                        Text(draft.recipient.isEmpty ? "Everyone on this project can read board posts." :
                             "This DM is public. It can steer an active thread or wake an idle one.")
                    }
                    Section {
                        TextField("Message", text: $draft.text, axis: .vertical).lineLimit(5...16)
                        if draft.recipient.isEmpty {
                            TextField("Tags, separated by spaces", text: $draft.tags)
                                .autocorrectionDisabled().textInputAutocapitalization(.never)
                        }
                    } footer: {
                        if draft.invalidTags {
                            Text("Use up to 16 tags, each up to 40 bytes, with letters, digits, dashes, dots, slashes or underscores.")
                        }
                        if draft.bodyText.utf8.count > 8192 { Text("Shorten your message to 8,192 bytes or less.") }
                    }
                    if let failure { Text(failure).foregroundStyle(.red) }
                }
            }
            .disabled(sending)
            .navigationTitle(draft.reply != nil ? "Board reply" : draft.recipient.isEmpty ? "New post" : "Public DM")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(sending) }
                ToolbarItem(placement: .confirmationAction) {
                    let request = store.snapshot.flatMap { draft.request(for: $0) }
                    Button(draft.recipient.isEmpty ? "Post" : "Send") {
                        guard let request else { return }
                        sending = true
                        Task {
                            defer { sending = false }
                            if await store.perform(request, scopeID: draft.scope) {
                                dismiss()
                            } else {
                                failure = store.errorMessage ?? "Couldn’t confirm delivery. Check the board before retrying."
                            }
                        }
                    }.disabled(sending || request == nil || !store.canWrite || store.isWriting || store.scopeID != draft.scope)
                }
            }
        }
        .interactiveDismissDisabled(sending || !draft.text.isEmpty)
    }
}

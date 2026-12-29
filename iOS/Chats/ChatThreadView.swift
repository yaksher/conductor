import SwiftUI

struct ChatThreadView: View {
    @Environment(MobileStore.self) private var store
    let agentID: String

    var body: some View {
        Group {
            if let thread = store.thread, thread.id == agentID {
                ChatConversation(thread: thread, scope: store.scopeID, chat: store.chatID)
                    .id(store.chatID)
            } else {
                ContentUnavailableView("Chat unavailable", systemImage: "bubble.left")
            }
        }
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct ChatConversation: View {
    @Environment(MobileStore.self) private var store
    let thread: MobileThread
    let scope: UUID
    let chat: UUID
    @State private var management: ChatForm?
    @State private var stopping: MobileThread?
    @State private var source: MobileMessage?
    @State private var findingSource = false
    @State private var missingSource = false
    @State private var anchor: String?
    @State private var following = true
    @State private var highlight: String?

    var body: some View {
        VStack(spacing: 0) {
            if thread.role == "conductor" {
                Picker("Audience", selection: Binding(get: { store.audience }, set: {
                    if chat == store.chatID { store.selectAudience($0) }
                })) {
                    Text("For You").tag(MobileRequest.Audience.forYou)
                    Text("Full Stream").tag(MobileRequest.Audience.fullStream)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
            }
            HStack {
                Text(verbatim: thread.paused ? "Paused" : thread.status)
                    .lineLimit(2)
                Spacer()
                if findingSource { ProgressView().controlSize(.small) }
                if thread.queued > 0 {
                    Button("\(thread.queued) queued") {
                        management = ChatForm(scope: scope, revision: thread.revision, thread: thread, queue: true)
                    }
                }
            }.font(.subheadline).foregroundStyle(.secondary).padding(.horizontal).padding(.vertical, 6)
            Divider()
            transcript
            if let approval = store.snapshot?.approvals.first(where: { $0.agentID == thread.id }) {
                ReviewCommandButton(approval: approval)
            }
            ComposerView(store: store, thread: thread, draft: store.draft(for: thread.id))
        }
        .navigationTitle(thread.name)
        .toolbar {
            Menu("Agent controls", systemImage: "ellipsis.circle") {
                if thread.actions.contains(.selectModel) {
                    Button("Model and effort", systemImage: "slider.horizontal.3") {
                        management = ChatForm(scope: scope, revision: thread.revision, thread: thread)
                    }
                }
                if thread.actions.contains(.pause) {
                    Button("Pause", systemImage: "pause") { control(.pause, thread) }
                }
                if thread.actions.contains(.resume) {
                    Button("Resume", systemImage: "play") { control(.resume, thread) }
                }
                if thread.actions.contains(.stop) {
                    Button("Stop", systemImage: "stop", role: .destructive) { stopping = thread }
                }
            }.disabled(!store.canWrite || !thread.actions.contains(where: { [.pause, .resume, .stop, .selectModel].contains($0) }))
        }
        .confirmationDialog("Stop this agent?", isPresented: Binding(get: { stopping != nil },
            set: { if !$0 { stopping = nil } }), presenting: stopping) { captured in
                Button("Stop", role: .destructive) { control(.stop, captured) }
            }
        .sheet(item: $management) { ChatManagement(form: $0) }
        .sheet(isPresented: Binding(get: { source != nil }, set: { if !$0 { source = nil } })) {
            NavigationStack {
                ScrollView {
                    if let source, store.chatID == chat {
                        ChatMessage(message: source, author: thread.name).padding()
                    }
                }
                .navigationTitle("Quoted message")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("Done") { source = nil } }
            }
        }
        .alert("Quoted message unavailable", isPresented: $missingSource) { Button("OK") {} }
    }

    private func control(_ action: MobileRequest.Action, _ captured: MobileThread) {
        Task {
            guard store.chatID == chat else { return }
            _ = await store.perform(action, thread: captured, scopeID: scope)
        }
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 8) {
                    if store.hasOlderMessages {
                        Button(store.isLoadingOlder ? "Loading…" : "Load earlier messages") {
                            Task {
                                guard store.chatID == chat else { return }
                                await store.loadOlderMessages()
                            }
                        }.padding().disabled(store.isLoadingOlder)
                    }
                    ForEach(store.messages, id: \.id) { message in
                        ChatMessage(message: message, author: thread.name, jump: { quote in
                            jump(quote, proxy: proxy)
                        }, reply: {
                            guard store.chatID == chat else { return }
                            store.draft(for: thread.id).reply(to: message, audience: store.audience)
                        })
                        .background(highlight == message.id ? Color.accentColor.opacity(0.15) : .clear)
                        .id(message.id)
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .scrollTargetLayout()
                // The stack remains measured even when its last row is recycled.
                .onGeometryChange(for: Bool.self) { geometry in
                    guard let bounds = geometry.bounds(of: .scrollView) else { return true }
                    return geometry.frame(in: .scrollView).maxY <= bounds.height + 48
                } action: { following = $0 }
                .padding(.horizontal, 8)
            }
            .scrollPosition(id: $anchor, anchor: .top)
            .defaultScrollAnchor(.bottom)
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: store.messages.last?.id) { old, _ in
                if old == nil || following { proxy.scrollTo("end", anchor: .bottom) }
            }
            .onChange(of: store.messages.last?.text) {
                if following { proxy.scrollTo("end", anchor: .bottom) }
            }
            .overlay {
                if store.messages.isEmpty && !store.hasOlderMessages {
                    if store.isRefreshing { ProgressView() }
                    else { ContentUnavailableView("No messages yet", systemImage: "bubble.left") }
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if !following {
                    Button("Latest", systemImage: "arrow.down") {
                        proxy.scrollTo("end", anchor: .bottom)
                        highlight = nil
                    }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule).padding()
                }
            }
        }
    }

    private func jump(_ quote: MobileReply, proxy: ScrollViewProxy) {
        guard chat == store.chatID, !findingSource else { return }
        if let target = store.messages.first(where: { $0.itemID == quote.itemID }) {
            highlight = target.id
            proxy.scrollTo(target.id, anchor: .center)
        } else {
            findingSource = true
            Task {
                defer { findingSource = false }
                let row = await store.quoteSource(quote, scopeID: scope)
                guard store.chatID == chat else { return }
                if let row, row.itemID == quote.itemID { source = row }
                else { missingSource = true }
            }
        }
    }
}

import ConductorCore
import SwiftUI

struct HumanChatThread: View {
    let project: ProjectWindow
    let channelID: String
    var onRunShell: ((String) -> Void)? = nil

    var body: some View {
        let chat = project.humanChat
        Group {
            if let status = chat.status, let channel = chat.channels.first(where: { $0.id == channelID }),
               let session = chat.conversation(channelID) {
                HumanConversationView(project: project, status: status, channel: channel,
                                      session: session, onRunShell: onRunShell)
                    .id(ObjectIdentifier(session))
                    .task(id: chat.refresh) { await session.load() }
            } else if chat.loading {
                ProgressView("Loading conversations…")
            } else {
                ContentUnavailableView {
                    Label("Chat unavailable", systemImage: "bubble.left.and.exclamationmark.bubble.right")
                } description: {
                    Text(chat.error ?? "Connect to a multiplayer session and select a conversation.")
                } actions: {
                    if chat.status != nil { Button("Reload", action: chat.reload) }
                }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.canvas)
    }
}

private struct HumanConversationView: View {
    let project: ProjectWindow
    let status: HumanChatStatus
    let channel: HumanChatChannel
    let session: HumanConversation
    let onRunShell: ((String) -> Void)?
    @State private var confirming = false
    @State private var height: CGFloat = 38
    @State private var following = true

    private var writable: Bool { status.canSend && !project.reconnecting }
    private var title: String { channel.isDirect ? channel.name : "#" + channel.name }
    private var visibility: String {
        if channel.isDirect { return "Direct message" }
        return channel.allowsAgents ? "Shared with agents" : "People only"
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                Symbol(channel.isDirect ? "person.circle" : "number", size: 17).foregroundStyle(Color.mutedInk)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: channel.name).font(.headline).lineLimit(1)
                    Text(visibility).font(.caption).foregroundStyle(channel.allowsAgents ? Color.brand : Color.mutedInk)
                }
                Spacer(minLength: 4)
                if session.loading || session.sharing { ProgressView().controlSize(.small) }
                if status.isHost && !channel.isDirect {
                    Button(channel.allowsAgents ? "Stop Sharing" : "Share with Agents…") {
                        if channel.allowsAgents { Task { await session.share(false) } }
                        else { confirming = true }
                    }
                    .disabled(!writable || session.sharing)
                    .help("Stopping sharing leaves previously published messages on the project board.")
                }
            }.padding(.horizontal, 16).frame(height: 54)
            Line()
            transcript
            if let error = project.humanChat.error ?? session.loadError {
                HStack {
                    Text(verbatim: error).foregroundStyle(Color.trouble)
                    Spacer()
                    Button("Reload", action: project.humanChat.reload)
                }.font(.callout).padding(.horizontal)
            }
            composer
        }
        .alert("Share \(title) with agents?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Share History and Future Messages") { Task { await session.share(true) } }
        } message: {
            Text("All existing and future messages in this channel will be published to the project board. Stopping sharing won’t remove messages already published.")
        }
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 16) {
                    if session.hasEarlier {
                        Button(session.paging ? "Loading…" : "Load Earlier Messages") {
                            let anchor = session.messages.first?.sequence
                            Task {
                                await session.load(earlier: true)
                                if let anchor { proxy.scrollTo(anchor, anchor: .top) }
                            }
                        }.disabled(session.paging || session.loading)
                    }
                    // Size the newest rows and bottom anchor together. A lazy stack can
                    // otherwise leave the last row unrealized as Markdown tables grow.
                    let recent = 8
                    if session.messages.count > recent {
                        LazyVStack(spacing: 16) {
                            ForEach(session.messages.dropLast(recent), id: \.sequence) { message in
                                row(message)
                            }
                        }
                    }
                    ForEach(session.messages.suffix(recent), id: \.sequence) { message in
                        row(message)
                    }
                    Color.clear.frame(height: 1).id("end")
                        .onGeometryChange(for: Bool.self) { proxy in
                            guard let viewport = proxy.bounds(of: .scrollView) else { return false }
                            return viewport.intersects(CGRect(origin: .zero, size: proxy.size))
                        } action: { visible in
                            following = visible
                            if visible, let last = session.messages.last { session.markRead(last.sequence) }
                        }
                }.padding(.horizontal, 18).padding(.top, 14)
            }
            .defaultScrollAnchor(.bottom)
            .overlay {
                if session.messages.isEmpty && !session.loading && session.loadError == nil {
                    ContentUnavailableView("No messages yet", systemImage: "bubble.left.and.bubble.right",
                                           description: Text("Start the conversation in \(title)."))
                }
            }
            .overlay(alignment: .bottom) {
                if !following, !session.messages.isEmpty {
                    Button("Jump to Latest") { proxy.scrollTo("end", anchor: .bottom) }
                        .padding(.bottom, 6)
                }
            }
            .onChange(of: session.messages.last?.sequence, initial: true) { old, next in
                guard let next, old == nil || following || session.messages.last?.senderID == status.machineID else { return }
                proxy.scrollTo("end", anchor: .bottom)
                session.markRead(next)
            }
        }
    }

    private func row(_ message: HumanChatMessage) -> some View {
        let own = message.senderID == status.machineID
        return VStack(alignment: own ? .trailing : .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(verbatim: own ? "You" : message.senderName).fontWeight(.semibold)
                Text(message.date, format: .dateTime.month().day().hour().minute()).foregroundStyle(Color.mutedInk)
            }.font(.caption)
            TranscriptMarkdown(text: message.text, streaming: false, compact: true,
                               onLocalLink: nil, onRevealLocalLink: nil, onRunShell: onRunShell)
                .padding(.horizontal, own ? 14 : 0).padding(.vertical, own ? 10 : 0)
                .background(own ? Color.messageSurface : .clear, in: RoundedRectangle(cornerRadius: 17))
        }
        .padding(own ? .leading : .trailing, 24)
        .frame(maxWidth: .infinity, alignment: own ? .trailing : .leading)
    }

    private var composer: some View {
        let tooLong = session.draft.text.utf8.count > 16_384
        let ready = writable && session.draft.canSend && !session.sending && !tooLong
        return VStack(alignment: .leading, spacing: 6) {
            if let error = session.actionError { Text(verbatim: error).foregroundStyle(Color.trouble).textSelection(.enabled) }
            if tooLong { Text("Shorten your message to 16 KiB or less.").foregroundStyle(Color.trouble) }
            if !writable { Text("Sending is unavailable while disconnected or read-only.").foregroundStyle(Color.warn) }
            HStack(alignment: .bottom, spacing: 8) {
                ComposerEditor(draft: session.draft, placeholder: "Message \(title)", height: $height,
                               accessibilityLabel: "Message \(title)", maximumHeight: 150) { _ in
                    if ready { Task { await session.send() } }
                }.frame(height: height)
                Button { Task { await session.send() } } label: {
                    if session.sending { ProgressView().controlSize(.small).frame(width: 30, height: 30) }
                    else {
                        Symbol("arrow.up", size: 15, weight: .semibold).foregroundStyle(Color.canvas)
                            .frame(width: 30, height: 30).background(ready ? Color.ink : Color.faintInk, in: Circle())
                    }
                }.buttonStyle(.plain).disabled(!ready).accessibilityLabel("Send message")
            }.padding(9).background(Color.raised, in: RoundedRectangle(cornerRadius: 18))
                .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.strongStroke))
        }.font(.callout).padding(14)
    }
}

struct HumanChatCreate: View {
    let project: ProjectWindow
    let onCreated: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var issue: String?
    @State private var creating = false
    @State private var scope: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("New channel").font(.title2.bold())
            TextField("Channel name", text: $name).textFieldStyle(.roundedBorder)
            Text("Use letters, numbers, dashes or underscores. Only people can read a new channel until the host shares it with agents.")
                .foregroundStyle(Color.mutedInk).fixedSize(horizontal: false, vertical: true)
            if let issue { Text(verbatim: issue).foregroundStyle(Color.trouble) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(creating)
                Button("Create Channel") { Task { await create() } }.keyboardShortcut(.defaultAction)
                    .disabled(creating || name.isEmpty || project.reconnecting || project.humanChat.status?.canSend != true)
            }
        }.padding(22).frame(width: 390).interactiveDismissDisabled(creating)
            .onAppear { scope = project.humanChat.status?.scope }
            .onChange(of: project.humanChat.status?.scope) { dismiss() }
    }

    private func create() async {
        guard !creating, let scope else { return }
        creating = true
        defer { creating = false }
        do {
            let result = try await project.client.createHumanChatChannel(scope: scope, name: name)
            guard project.humanChat.status?.scope == scope else { return }
            project.humanChat.reload()
            dismiss()
            onCreated(result.id)
        } catch { issue = error.localizedDescription }
    }
}

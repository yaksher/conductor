import ConductorCore
import SwiftUI

struct SideChatPanel: View {
    let project: ProjectWindow
    let chat: SideChat
    let draft: Draft
    @State private var expanded = false
    @State private var confirmingClose = false
    @State private var editorHeight: CGFloat = 45

    var body: some View {
        VStack(spacing: 0) {
            header
            Line()
            chatMenu
            if !chat.context.isEmpty { contextPreview }
            transcript
            composer
        }
        .background(Color.tintPanel)
        .confirmationDialog("Close this side chat?", isPresented: $confirmingClose, titleVisibility: .visible) {
            Button("Close Side Chat", role: .destructive) {
                project.run { try await project.client.closeSideChat(chat.id) }
            }
        } message: {
            Text("This discards the chat and draft and stops any reply. Hide the panel to keep them.")
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Symbol("bubble.left.and.bubble.right", size: 15).foregroundStyle(Color.brand)
            Text("Side chats").font(.system(size: 14, weight: .semibold))
            Spacer()
            IconButton("plus", "New side chat (⌥⌘J)") { project.newSideChat() }
            IconButton("trash", "Close and discard this side chat", size: 13) { confirmingClose = true }
            IconButton("xmark", "Hide side chats", size: 12) { project.sideChats.visible = false }
        }
        .padding(.horizontal, 15).frame(height: 49)
        .background(TitlebarBackground())
    }

    private var chatMenu: some View {
        Menu {
            ForEach(Array(project.snapshot.sideChats.enumerated().reversed()), id: \.element.id) { index, item in
                Button {
                    project.showSideChat(item.id)
                } label: {
                    let status = item.isRunning ? " (replying)" : item.error != nil ? " (retry available)" : ""
                    let name = Text(verbatim: "\(index + 1). " + item.displayTitle + status)
                    if item.id == chat.id { Label { name } icon: { Image(systemName: "checkmark") } }
                    else { name }
                }
            }
            Divider()
            Button("New Side Chat") { project.newSideChat() }
        } label: {
            HStack {
                Text(verbatim: chat.displayTitle).fontWeight(.medium).lineLimit(1)
                Spacer(minLength: 5)
                Symbol("chevron.up.chevron.down", size: 11).foregroundStyle(Color.mutedInk)
            }
            .padding(8).background(Color.raised, in: RoundedRectangle(cornerRadius: 8))
        }
        .menuStyle(.button).menuIndicator(.hidden).buttonStyle(HoverStyle())
        .help("Switch side chats").accessibilityLabel("Switch side chats")
        .padding(.horizontal, 14).padding(.vertical, 11)
    }

    private var contextPreview: some View {
        VStack(alignment: .leading, spacing: 5) {
            Button {
                expanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    Symbol(chat.approvalID == nil ? "text.quote" : "terminal", size: 12)
                    Text(chat.approvalID == nil ? "Message context" : "Command context").fontWeight(.medium)
                    if chat.context.hasSuffix(TranscriptItem.sideChatTruncation) {
                        Text("Truncated").foregroundStyle(Color.warn)
                    }
                    Spacer()
                    Symbol(expanded ? "chevron.up" : "chevron.down", size: 10)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).foregroundStyle(Color.brand)
            .help(expanded ? "Collapse context" : "Show the full context sent with each message")
            if expanded {
                if chat.approvalID == nil { Text(verbatim: chat.title).lineLimit(1).foregroundStyle(Color.mutedInk) }
                OverflowScrollView {
                    Text(verbatim: reviewText(chat.context)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.frame(height: 106)
            } else {
                Text(verbatim: reviewText(chat.context)).lineLimit(2).foregroundStyle(Color.mutedInk)
            }
            if chat.approvalID != nil {
                Text("Advice only. This chat closes when the request is resolved.").foregroundStyle(Color.mutedInk)
            }
        }
        .font(.callout)
        .padding(10).background(Color.brandSurface, in: RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal, 14).padding(.bottom, 6)
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            OverflowScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if chat.messages.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(chat.context.isEmpty ? "Ask a separate question" : "Ask about this message")
                                .font(.headline)
                            Text("Codex can read messages in \(chat.parentName) and text files in its checkout, including uncommitted edits. It can’t run commands or change files.")
                                .foregroundStyle(Color.mutedInk)
                        }
                    }
                    ForEach(chat.messages) { message in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 5) {
                                GroupHeading(message.isUser ? "You" : "Codex")
                                Spacer()
                                IconButton("doc.on.doc", "Copy message", size: 12) {
                                    project.copy(chat.approvalID != nil && !message.isUser ? reviewText(message.text) : message.text)
                                }.foregroundStyle(Color.faintInk)
                            }
                            if chat.approvalID != nil && !message.isUser {
                                Text(verbatim: reviewText(message.text)).textSelection(.enabled)
                            } else {
                                TranscriptMarkdown(text: message.text)
                            }
                        }
                        .padding(message.isUser ? 10 : 0)
                        .background(message.isUser ? Color.messageSurface : Color.clear, in: RoundedRectangle(cornerRadius: 12))
                        .id(message.id)
                    }
                    if chat.isRunning {
                        HStack {
                            ProgressView().controlSize(.mini)
                            Text("Waiting for Codex…").font(.callout).foregroundStyle(Color.mutedInk)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16).padding(.vertical, 10)
            }
            .onChange(of: chat.messages.last?.id, initial: true) {
                if let message = chat.messages.last {
                    proxy.scrollTo(message.id, anchor: message.isUser ? .bottom : .top)
                }
            }
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let error = chat.error {
                HStack {
                    Text(verbatim: error).foregroundStyle(Color.warn).textSelection(.enabled)
                    Spacer(minLength: 4)
                    Button("Retry") { project.run { try await project.client.retrySideChat(chat.id) } }
                        .buttonStyle(.borderless)
                }.font(.callout)
            }
            if draft.text.utf8.count > SideChat.maxMessageBytes {
                Text("Shorten your message to 16 KiB or less.").font(.callout).foregroundStyle(Color.trouble)
            }
            VStack(spacing: 6) {
                MentionList(picker: draft.mentions)
                ComposerEditor(draft: draft, placeholder: chat.messages.isEmpty ? "Ask a question…" : "Ask a follow-up…",
                               height: $editorHeight, accessibilityLabel: "Side chat message", maximumHeight: 106,
                               resources: (project, chat.parentID)) { _ in send() }
                    .frame(height: editorHeight)
                HStack {
                    modelMenu.disabled(chat.isRunning)
                    if project.snapshot.models.contains(where: { $0.id == chat.model.model && $0.supportsFast == true }) {
                        FastModeButton(selection: chat.model) { choose($0) }.disabled(chat.isRunning)
                    }
                    Spacer()
                    if chat.isRunning {
                        Button { project.run { try await project.client.cancelSideChat(chat.id) } } label: {
                            Label("Stop", systemImage: "stop.fill")
                        }.controlSize(.small).help("Stop side chat reply")
                    } else {
                        let canSend = !project.reconnecting && draft.canSend && draft.text.utf8.count <= SideChat.maxMessageBytes
                        Button(action: send) {
                            Symbol("arrow.up", size: 15, weight: .semibold)
                                .frame(width: 28, height: 28).foregroundStyle(Color.canvas)
                                .background(canSend ? Color.brand : Color.gray.opacity(0.45), in: Circle())
                        }
                        .buttonStyle(.plain).disabled(!canSend)
                        .help("Send to side chat (Return)").accessibilityLabel("Send to side chat")
                    }
                }.frame(height: 28)
            }
            .padding(11).background(Color.raised, in: RoundedRectangle(cornerRadius: 15))
            .overlay(RoundedRectangle(cornerRadius: 15).strokeBorder(Color.strongStroke))
            Text("Read-only · \(chat.parentName) and its checkout")
                .lineLimit(1).truncationMode(.middle).font(.caption).foregroundStyle(Color.mutedInk)
                .help("This side chat can read messages and checkout files for \(chat.parentName).")
                .frame(maxWidth: .infinity)
        }
        .padding(14)
    }

    private func choose(_ selection: ModelSelection?) {
        project.run { try await project.client.selectSideChatModel(chat.id, selection: selection) }
    }

    private var modelMenu: some View {
        let models = project.snapshot.models
        let selected = models.first { $0.id == chat.model.model }
        return Menu {
            Button { choose(nil) } label: {
                if chat.usesProjectDefault { Label("Use project default", systemImage: "checkmark") }
                else { Text("Use project default") }
            }
            Divider()
            ForEach(models) { model in
                Button {
                    let effort = chat.model.effort.flatMap { model.supports($0) ? $0 : nil }
                    choose(.init(model: model.id, effort: effort ?? model.validDefaultEffort, fastMode: model.supportsFast == true ? chat.model.fastMode : nil))
                } label: {
                    if !chat.usesProjectDefault, selected?.id == model.id { Label(model.name, systemImage: "checkmark") }
                    else { Text(model.name) }
                }
            }
            if let selected, !selected.efforts.isEmpty {
                Menu("Reasoning effort") {
                    ForEach(selected.efforts, id: \.self) { effort in
                        Button { choose(.init(model: selected.id, effort: effort, fastMode: chat.model.fastMode)) } label: {
                            if effort == chat.model.effort { Label(effort.capitalized, systemImage: "checkmark") }
                            else { Text(effort.capitalized) }
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(selected?.name ?? chat.model.model ?? "Choose model").lineLimit(1).truncationMode(.middle)
                if let effort = chat.model.effort { Text(effort.capitalized).lineLimit(1).foregroundStyle(Color.mutedInk) }
                Symbol("chevron.down", size: 9)
            }.font(.callout)
        }.discreetMenu().accessibilityLabel("Side chat model and reasoning effort")
            .help(selected?.name ?? chat.model.model ?? "Choose model")
    }

    private func send() {
        project.sendSideChat(chat, draft: draft)
    }
}

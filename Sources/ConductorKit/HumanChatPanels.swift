import ConductorCore
import SwiftUI

extension ProjectWindow {
    func canSplitChat(_ id: String) -> Bool {
        switch page {
        case .conversation: true
        case .humanChat(let primary): primary != id
        default: false
        }
    }

    func openChatBeside(_ id: String) {
        guard canSplitChat(id) else { return }
        inspectorVisible = false
        sideChats.visible = false
        splitChannelID = id
    }
}

struct HumanChatSidebar: View {
    let project: ProjectWindow
    @AppStorage("humanChatExpanded") private var expanded = true
    @State private var creating = false
    private var chat: HumanChatSessions { project.humanChat }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 2) {
                Button { expanded.toggle() } label: {
                    HStack {
                        Symbol(expanded ? "chevron.down" : "chevron.right", size: 10)
                        GroupHeading("Channels")
                        Spacer()
                        if !expanded && chat.channels.contains(where: { chat.unread($0) > 0 }) {
                            Circle().fill(Color.brand).frame(width: 7, height: 7)
                        }
                    }.padding(.horizontal, 9).frame(height: 27)
                }.buttonStyle(HoverStyle())
                if chat.loading { ProgressView().controlSize(.mini) }
                IconButton("plus", "New channel", size: 13) { creating = true }
                    .disabled(chat.status?.canSend != true || project.reconnecting)
            }.foregroundStyle(Color.mutedInk).padding(.trailing, 5)
            if expanded {
                if let error = chat.error {
                    Button("Retry loading chats", action: chat.reload).help(error).padding(.leading, 10)
                } else if !chat.loading && !chat.channels.contains(where: { !$0.isDirect }) {
                    Text("No channels yet").font(.callout).foregroundStyle(Color.mutedInk).padding(.leading, 10)
                }
                ForEach(chat.channels.filter { !$0.isDirect }) { row($0) }
                let direct = chat.channels.filter(\.isDirect)
                if !direct.isEmpty {
                    GroupHeading("Direct messages").padding(.leading, 10).padding(.vertical, 6)
                    ForEach(direct) { row($0) }
                }
            }
        }
        .sheet(isPresented: $creating) {
            HumanChatCreate(project: project) { id in
                expanded = true
                project.select(.humanChat(id))
            }
        }
    }

    private func row(_ channel: HumanChatChannel) -> some View {
        let unread = chat.unread(channel)
        let secondary = project.splitChannelID == channel.id
        let primary = project.page == .humanChat(channel.id)
        return HStack(spacing: 1) {
            Button { project.select(.humanChat(channel.id)) } label: {
                HStack(spacing: 8) {
                    Symbol(channel.isDirect ? "person.circle" : "number", size: 13)
                        .foregroundStyle(Color.mutedInk).frame(width: 18)
                    Text(verbatim: channel.name).lineLimit(1).fontWeight(unread > 0 ? .semibold : .regular)
                    Spacer(minLength: 0)
                    if unread > 0 {
                        Text(unread > 99 ? "99+" : String(unread)).font(.caption.bold())
                            .foregroundStyle(Color.brand).accessibilityLabel("\(unread) unread")
                    }
                }.padding(.horizontal, 10).frame(height: 31)
            }.buttonStyle(HoverStyle(selected: primary || secondary))
            if project.canSplitChat(channel.id) {
                IconButton(secondary ? "xmark" : "rectangle.split.2x1",
                           secondary ? "Close split" : "Open alongside current conversation", size: 12) {
                    if secondary { project.splitChannelID = nil }
                    else { project.openChatBeside(channel.id) }
                }.foregroundStyle(secondary ? Color.brand : Color.mutedInk)
            }
        }
    }
}

struct SplitHumanChat: View {
    let project: ProjectWindow
    let id: String

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Menu("Switch chat") {
                    ForEach(project.humanChat.channels) { channel in
                        if project.canSplitChat(channel.id) {
                            Button { project.openChatBeside(channel.id) } label: {
                                Label(channel.name, systemImage: channel.isDirect ? "person.circle" : "number")
                            }.disabled(channel.id == id)
                        }
                    }
                }.fixedSize()
                Spacer()
                IconButton("rectangle", "Open in main pane") { project.select(.humanChat(id)) }
                IconButton("xmark", "Close split") { project.splitChannelID = nil }
            }.padding(.horizontal, 12).frame(height: 36).foregroundStyle(Color.mutedInk)
            Line()
            HumanChatThread(project: project, channelID: id, onRunShell: project.onRunProjectShell).id(id)
        }
    }
}

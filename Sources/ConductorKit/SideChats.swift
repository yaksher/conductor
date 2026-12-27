import ConductorCore
import Foundation
import Observation

extension TranscriptItem {
    static let sideChatTruncation = "\n[… message truncated for side chat]"

    /// Capture only the source text the user chose, even for commands with
    /// separate tool output, or messages that also have attachments.
    var sideChatContext: String {
        guard text.utf8.count > SideChat.maxContextBytes else { return text }
        let suffix = Self.sideChatTruncation
        var prefix = text.utf8.prefix(SideChat.maxContextBytes - suffix.utf8.count)
        // A byte limit may cut through the last scalar.
        while !prefix.isEmpty {
            if let valid = String(bytes: prefix, encoding: .utf8) { return valid + suffix }
            prefix = prefix.dropLast()
        }
        return suffix
    }
}

extension SideChat {
    var displayTitle: String {
        guard approvalID == nil, let first = messages.first else { return title }
        return String(first.text.clean.prefix(60)).replacingOccurrences(of: "\n", with: " ")
    }
}

/// A snapshot owns the history. The window owns unsent text and selection so
/// rebuilding a conversation or opening another project doesn't discard either.
@MainActor @Observable
final class SideChatSessions {
    private(set) var selectedID: UUID?
    private(set) var drafts = [UUID: Draft]()
    var visible = false

    func show(_ id: UUID) {
        let draft = drafts[id] ?? Draft()
        drafts[id] = draft
        selectedID = id
        visible = true
        draft.focus()
    }

    func reconcile(_ previous: [SideChat], with chats: [SideChat]) {
        // Opening can return its ID before the event loop receives that chat.
        // Only discard drafts for chats actually removed by the client.
        guard !previous.isEmpty else { return }
        let removed = Set(previous.map(\.id)).subtracting(chats.map(\.id))
        for id in removed { drafts[id] = nil }
        if let selectedID, removed.contains(selectedID) {
            self.selectedID = nil
            visible = false
        }
    }
}

extension ProjectWindow {
    var activeSideChat: SideChat? {
        guard sideChats.visible else { return nil }
        return snapshot.sideChats.first { $0.id == sideChats.selectedID }
    }

    func showSideChat(_ id: UUID) {
        inspectorVisible = false
        splitChannelID = nil
        sideChats.show(id)
    }

    func newSideChat(from row: TranscriptItem? = nil) {
        let title = row.map { $0.kind == .user ? "Your message in \(agent.name)" : "Message in \(agent.name)" } ?? "New side chat"
        let parentID = row?.agentID ?? agent.id
        let filtered = streamMode.filters(parentID)
        guard canOpenConversation(parentID), !filtered || row?.isForUser != false else { return }
        let context = row?.sideChatContext ?? ""
        run {
            let id = try await self.client.openSideChat(title: title, context: context, parentID: parentID, forUserOnly: filtered)
            self.showSideChat(id)
        }
    }

    func toggleSideChats() {
        if activeSideChat != nil {
            sideChats.visible = false
        } else if let id = snapshot.sideChats.first(where: { $0.id == sideChats.selectedID })?.id ?? snapshot.sideChats.last?.id {
            showSideChat(id)
        } else {
            newSideChat()
        }
    }

    func sendSideChat(_ chat: SideChat, draft: Draft) {
        guard !reconnecting, draft.canSend, !chat.isRunning, draft.text.utf8.count <= SideChat.maxMessageBytes else { return }
        let text = draft.text
        draft.text = ""
        draft.focus()
        sendDraft {
            do { try await self.client.sendSideChat(chat.id, text: text) }
            catch {
                draft.text = text + draft.text
                throw error
            }
        }
    }
}

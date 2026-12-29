import AppKit
import ConductorCore

enum MetalHumanAction {
    case list, toggle, create, reload, select(String), beside(String), close, switchSplit
    case send(String), share(String, Bool), earlier(String), latest(String), copy(String, UUID)
}

@MainActor final class MetalHumanChat {
    private(set) var directory: MetalHumanSessions?
    private(set) var client: ProjectClient?
    var primary: String?
    var split: String?
    weak var sheet: Dialog?
    var expanded = MetalPreferenceImport.shared.object(forKey: "humanChatExpanded") as? Bool ?? true {
        didSet { MetalPreferenceImport.shared.set(expanded, forKey: "humanChatExpanded") }
    }
    var unsentDraftCount: Int { directory?.unsentDraftCount ?? 0 }
    private var visible = [MetalHumanConversation]()

    func park() {
        sheet?.dismiss()
        for session in visible { session.detach() }
        visible.removeAll()
    }

    func reset() {
        directory?.invalidate()
        visible.removeAll()
        directory = nil
        client = nil
        primary = nil
        split = nil
        sheet?.dismiss()
        sheet = nil
    }

    func update(_ view: Surface, client: ProjectClient?, resync: Bool = false) {
        let scope = client == nil ? nil : view.snapshot.humanChat?.scope
        if directory != nil && (self.client !== client || directory?.status?.scope != scope) {
            view.hits.removeAll()
            reset()
            if view.page == .human { view.page = .overview; view.pageScroll = 0 }
            view.refresh()
        }
        guard let client, view.snapshot.humanChat != nil else { return }
        if directory == nil {
            self.client = client
            directory = MetalHumanSessions(client: client, preferences: MetalPreferenceImport.shared)
            directory?.changed = { [weak view] in view?.refresh() }
        }
        directory?.update(view.snapshot, resync: resync)
    }

    func beginFrame(_ view: Surface) {
        if view.page != .human { primary = nil }
        if view.sideChatVisible || view.inspectorVisible || (view.page != .thread && view.page != .human) {
            split = nil
        }
        for session in visible { session.viewport = .zero }
    }

    func display(_ session: MetalHumanConversation, in view: Surface) {
        if !visible.contains(where: { $0 === session }) { visible.append(session) }
        guard let revision = directory?.refresh, revision != session.loadedRevision else { return }
        session.task?.cancel()
        session.loadedRevision = revision
        session.task = Task { [weak view, weak session] in
            guard let session, !Task.isCancelled else { return }
            view?.refresh()
            await session.load()
            view?.refresh()
        }
    }

    func endFrame(_ view: Surface) {
        visible.removeAll { session in
            guard session.viewport == .zero else { return false }
            if view.window?.firstResponder === session.draft.editor { view.window?.makeFirstResponder(nil) }
            session.detach()
            return true
        }
    }

    func scroll(_ point: CGPoint, delta: CGFloat) -> Bool {
        guard let session = visible.first(where: { $0.viewport.contains(point) }) else { return false }
        session.offset = min(session.limit, max(0, session.offset - delta))
        return true
    }
}

extension Surface {
    var humanWritable: Bool {
        live && !loading && !reconnecting && human.directory?.status?.canSend == true
    }
}

extension Desktop {
    private func openHuman(_ id: String, beside: Bool) {
        let state = view.human
        if beside && (view.page != .thread && view.page != .human || state.primary == id) { return }
        if view.sideChatVisible { view.sideChat.hide(in: view) }
        view.inspectorVisible = false
        if beside { state.split = id }
        else {
            if state.split == id { state.split = nil }
            state.primary = id
            showPage(.human)
        }
        state.directory?.conversation(id)?.draft.focus()
        view.refresh()
    }

    func handleHuman(_ action: MetalHumanAction) {
        let state = view.human
        guard let directory = state.directory, let status = directory.status,
              let client = state.client, engine?.client === client else { return }
        defer { view.refresh() }
        switch action {
        case .toggle: state.expanded.toggle()
        case .close: state.split = nil
        case .reload: directory.reload()
        case .list, .switchSplit:
            let menu = Menu()
            let beside: Bool
            if case .switchSplit = action { beside = true } else { beside = false }
            for channel in directory.channels where !beside || (state.primary != channel.id && state.split != channel.id) {
                menu.add((channel.isDirect ? "DM · " : "#") + channel.name) { [self] in
                    guard view.human === state, state.directory === directory else { return }
                    handleHuman(beside ? .beside(channel.id) : .select(channel.id))
                }
            }
            if !beside && view.humanWritable {
                menu.add("New Channel…") { [self] in if view.human === state, state.directory === directory { handleHuman(.create) } }
            }
            menu.add("Reload") { if state.directory === directory { directory.reload() } }
            menu.show()
        case .create:
            guard view.humanWritable, state.sheet == nil, let engine else { return }
            let dialog = Dialog("New channel", "Use up to 40 bytes of letters, numbers, dashes or underscores. Only people can read a new channel until the host shares it with agents.")
            let field = dialog.field("Channel name")
            state.sheet = dialog
            var created: HumanChatChannel?
            dialog.validate = { _ in
                let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !name.isEmpty, name.utf8.count <= 40,
                      name.allSatisfy({ $0.isLetter || $0.isNumber || "-_".contains($0) }) else {
                    return "Use up to 40 bytes of letters, numbers, dashes or underscores."
                }
                return nil
            }
            presentActionForm(dialog, actions: ["Create Channel"], engine: engine) { [self] _ in
                guard view.human === state, state.directory === directory, view.humanWritable else {
                    throw ConductorError("Creating channels is unavailable while disconnected or read-only.")
                }
                created = try await client.createHumanChatChannel(scope: status.scope, name: field.stringValue)
            } success: { [self] in
                guard let created, view.human === state, state.directory === directory else { return }
                state.expanded = true
                directory.reload()
                openHuman(created.id, beside: false)
            }
        case .select(let id):
            if directory.conversation(id) != nil { openHuman(id, beside: false) }
        case .beside(let id):
            if directory.conversation(id) != nil { openHuman(id, beside: true) }
        case .send(let id):
            guard view.humanWritable, let session = directory.conversation(id), session.viewport != .zero else { return }
            Task { [weak view] in
                guard view?.human === state, view?.humanWritable == true, state.directory === directory else { return }
                await session.send()
                if state.directory === directory { view?.refresh() }
            }
        case let .share(id, enabled):
            guard view.humanWritable, status.isHost, let session = directory.conversation(id), !session.sharing,
                  let channel = directory.channels.first(where: { $0.id == id }), !channel.isDirect,
                  channel.allowsAgents != enabled else { return }
            if enabled {
                let dialog = Dialog("Share #\(channel.name) with agents?",
                    "All existing and future messages in this channel will be published to the project board. Stopping sharing won’t remove messages already published.")
                state.sheet = dialog
                guard dialog.show(["Share History and Future Messages"], cautious: true) == 0 else { return }
            }
            Task { [weak view] in
                guard view?.human === state, state.directory === directory, view?.humanWritable == true, directory.status?.isHost == true,
                      directory.conversation(id) === session,
                      directory.channels.contains(where: { $0.id == id && !$0.isDirect && $0.allowsAgents != enabled }) else { return }
                await session.share(enabled)
                if state.directory === directory { directory.reload(); view?.refresh() }
            }
        case .earlier(let id):
            guard let session = directory.conversation(id), !session.loading, !session.paging else { return }
            let anchor = session.messages.first?.sequence
            session.task = Task { [weak view, weak session] in
                guard let session, !Task.isCancelled else { return }
                await session.load(earlier: true)
                guard !Task.isCancelled else { return }
                if session.loadError == nil { session.anchor = anchor }
                view?.refresh()
            }
        case .latest(let id):
            if let session = directory.conversation(id) { session.offset = session.limit }
        case let .copy(id, messageID):
            guard let message = directory.conversation(id)?.messages.first(where: { $0.id == messageID }) else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(message.text, forType: .string)
        }
    }
}

import ConductorCore
import Foundation
import AppKit

/// The directory is shared only within one window. Never carry a direct
/// conversation, pending send or read cursor across multiplayer scopes.
@MainActor
final class MetalHumanSessions {
    private let client: ProjectClient
    private let preferences: UserDefaults?
    private(set) var status: HumanChatStatus?
    private(set) var channels = [HumanChatChannel]()
    private(set) var people = [HumanChatPerson]()
    private(set) var loading = false
    private(set) var error: String?
    private(set) var refresh = 0
    private var peers = [MultiplayerPeer]()
    private var sessions = [String: MetalHumanConversation]()
    var changed: () -> Void = {}
    private var request: Task<Void, Never>?

    init(client: ProjectClient, preferences: UserDefaults? = nil) {
        self.client = client
        self.preferences = preferences
    }
    deinit { request?.cancel() }

    var unsentDraftCount: Int { sessions.values.filter { $0.draft.canSend }.count }

    func unread(_ channel: HumanChatChannel) -> Int64 {
        max(0, channel.lastSequence - (sessions[channel.id]?.readThrough ?? 0))
    }

    func update(_ snapshot: ProjectSnapshot, resync: Bool = false) {
        let next = snapshot.humanChat
        guard resync || next != status || peers != snapshot.multiplayer.peers else { return }
        if next?.scope != status?.scope {
            invalidate()
            sessions.removeAll()
            channels = []
            people = []
        }
        status = next
        peers = snapshot.multiplayer.peers
        reload()
    }

    func reload() {
        request?.cancel()
        error = nil
        guard let scope = status?.scope else { loading = false; return }
        loading = true
        request = Task { [weak self, client] in
            do {
                let result = try await client.humanChatDirectory(scope: scope)
                guard let self, !Task.isCancelled else { return }
                channels = result.channels
                people = result.people
                let allowed = Set(channels.map(\.id))
                for id in Array(sessions.keys) where !allowed.contains(id) {
                    sessions.removeValue(forKey: id)?.detach()
                }
                for channel in channels where sessions[channel.id] == nil {
                    // The final UUID is a transport generation, not part of the channel identity.
                    let project = scope.lastIndex(of: ":").map { String(scope[..<$0]) } ?? scope
                    let parts = [client.location.id, project, status?.machineID ?? "", channel.id]
                    let key = "humanChatRead." + parts.map { "\($0.utf8.count):\($0)" }.joined()
                    sessions[channel.id] = MetalHumanConversation(client: client, scope: scope, id: channel.id,
                        readThrough: min(channel.lastSequence, Int64(preferences?.integer(forKey: key) ?? 0)),
                        persist: { [preferences] sequence in preferences?.set(Int(sequence), forKey: key) })
                }
                refresh &+= 1
            } catch {
                guard !Task.isCancelled else { return }
                self?.error = error.localizedDescription
            }
            self?.loading = false
            self?.changed()
        }
    }

    func invalidate() {
        request?.cancel()
        for session in sessions.values { session.detach() }
    }

    func conversation(_ id: String) -> MetalHumanConversation? { sessions[id] }
}

@MainActor
final class MetalHumanConversation {
    let draft = MetalHumanDraft()
    var viewport = Rect.zero
    var offset: CGFloat = 0
    var limit: CGFloat = 0
    var lastSequence: Int64?
    var anchor: Int64?
    var loadedRevision: Int?
    var task: Task<Void, Never>?
    func detach() {
        draft.detach()
        task?.cancel()
        task = nil
        loadedRevision = nil
        viewport = .zero
    }
    let scope: String
    let id: String
    let client: ProjectClient
    private(set) var messages = [HumanChatMessage]()
    private(set) var readThrough: Int64 = 0
    private(set) var loading = false
    private(set) var paging = false
    private(set) var sending = false
    private(set) var sharing = false
    private(set) var loadError: String?
    private(set) var actionError: String?
    private var retry: (text: String, id: UUID)?
    private var generation = 0

    private let persist: (Int64) -> Void
    init(client: ProjectClient, scope: String, id: String, readThrough: Int64 = 0,
         persist: @escaping (Int64) -> Void = { _ in }) {
        self.persist = persist
        self.readThrough = readThrough
        self.client = client
        self.scope = scope
        self.id = id
    }

    var hasEarlier: Bool { (messages.first?.sequence ?? 0) > 1 }
    func markRead(_ sequence: Int64) {
        guard sequence > readThrough else { return }
        readThrough = sequence
        persist(sequence)
    }

    func load(earlier: Bool = false) async {
        if earlier {
            guard hasEarlier, !paging, !loading else { return }
            paging = true
        } else {
            generation &+= 1
            loading = true
            paging = false
        }
        let token = generation
        defer {
            if token == generation { loading = false; paging = false }
        }
        loadError = nil
        do {
            let before = earlier ? messages.first?.sequence ?? .max : .max
            let page = try await client.humanChatMessages(scope: scope, channelID: id, before: before)
            guard !Task.isCancelled, token == generation else { return }
            if earlier {
                messages = page + messages
            } else if let first = page.first, let last = messages.last, first.sequence <= last.sequence + 1 {
                messages = messages.prefix { $0.sequence < first.sequence } + page
            } else {
                // A replay gap can be larger than one page. Never stitch
                // disjoint ranges together and hide missing messages.
                messages = page
            }
        } catch {
            if !Task.isCancelled, token == generation { loadError = error.localizedDescription }
        }
    }

    func send() async {
        guard draft.canSend, !sending, draft.text.utf8.count <= 16_384 else { return }
        let text = draft.text
        let key = retry?.text == text ? retry?.id ?? UUID() : UUID()
        retry = (text, key)
        sending = true
        actionError = nil
        defer { sending = false }
        do {
            _ = try await client.sendHumanChatMessage(scope: scope, channelID: id, text: text, id: key)
            retry = nil
            if draft.text == text { draft.text = "" }
            draft.focus()
            await load()
        } catch {
            actionError = error.localizedDescription
        }
    }

    func share(_ enabled: Bool) async {
        guard !sharing else { return }
        sharing = true
        actionError = nil
        defer { sharing = false }
        do {
            _ = try await client.setHumanChatSharing(scope: scope, channelID: id, enabled: enabled, confirmed: enabled)
        } catch { actionError = error.localizedDescription }
    }
}

@MainActor final class MetalHumanDraft {
    private var controls: MetalHumanEditor?
    private var storedText = ""
    private var ui: MetalHumanEditor {
        if let controls { return controls }
        let created = MetalHumanEditor()
        created.editor.string = storedText
        storedText = ""
        controls = created
        return created
    }
    var editor: Input { ui.editor }
    var scroll: NSScrollView { ui.scroll }
    func detach() { controls?.scroll.removeFromSuperview() }
    var wantsFocus = false
    var text: String {
        get { controls?.editor.string ?? storedText }
        set {
            if let controls {
                controls.editor.string = newValue
                controls.undo.removeAllActions()
            } else { storedText = newValue }
        }
    }
    var canSend: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var tooLong: Bool { text.utf8.count > 16_384 }
    func focus() { wantsFocus = true }
}

@MainActor private final class MetalHumanEditor: NSObject, NSTextViewDelegate {
    let editor = Input()
    let scroll = NSScrollView()
    let undo = UndoManager()

    override init() {
        super.init()
        editor.isRichText = false
        editor.importsGraphics = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.drawsBackground = false
        editor.textColor = ink.native
        editor.insertionPointColor = ink.native
        editor.font = .systemFont(ofSize: 14)
        editor.textContainer?.widthTracksTextView = true
        editor.isHorizontallyResizable = false
        editor.isVerticallyResizable = true
        editor.autoresizingMask = [.width]
        editor.maxSize = NSSize(width: 10000, height: CGFloat.greatestFiniteMagnitude)
        editor.delegate = self
        editor.allowsUndo = true
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = editor
    }

    func undoManager(for view: NSTextView) -> UndoManager? { undo }
    func textDidChange(_ notification: Notification) {
        (scroll.superview as? Surface)?.refresh()
    }
}

import ConductorCore
import Foundation
import Observation

/// The directory is shared only within one window. Never carry a direct
/// conversation, pending send or read cursor across multiplayer scopes.
@MainActor @Observable
final class HumanChatSessions {
    private let client: ProjectClient
    private let preferences: UserDefaults?
    private(set) var status: HumanChatStatus?
    private(set) var channels = [HumanChatChannel]()
    private(set) var people = [HumanChatPerson]()
    private(set) var loading = false
    private(set) var error: String?
    private(set) var refresh = 0
    private var peers = [MultiplayerPeer]()
    private var sessions = [String: HumanConversation]()
    @ObservationIgnored private var request: Task<Void, Never>?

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
                for channel in channels where sessions[channel.id] == nil {
                    // The final UUID is a transport generation, not part of the channel identity.
                    let project = scope.lastIndex(of: ":").map { String(scope[..<$0]) } ?? scope
                    let parts = [client.location.id, project, status?.machineID ?? "", channel.id]
                    let key = "humanChatRead." + parts.map { "\($0.utf8.count):\($0)" }.joined()
                    sessions[channel.id] = HumanConversation(client: client, scope: scope, id: channel.id,
                        readThrough: min(channel.lastSequence, Int64(preferences?.integer(forKey: key) ?? 0)),
                        persist: { [preferences] sequence in preferences?.set(Int(sequence), forKey: key) })
                }
                refresh &+= 1
            } catch {
                guard !Task.isCancelled else { return }
                self?.error = error.localizedDescription
            }
            self?.loading = false
        }
    }

    func conversation(_ id: String) -> HumanConversation? { sessions[id] }
}

@MainActor @Observable
final class HumanConversation {
    let draft = Draft()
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

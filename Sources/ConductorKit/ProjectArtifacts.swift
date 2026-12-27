import ConductorCore
import Foundation
import Observation

@MainActor @Observable
final class ProjectArtifacts {
    private var storedPins = [ProjectArtifact]()
    private var forUserOnly = false
    private var generation = 0
    var pins: [ProjectArtifact] {
        storedPins.filter { !forUserOnly || $0.agentID != Agent.mainID || $0.sourceIsForUser == true }
    }

    func setAudience(forUserOnly: Bool) {
        guard self.forUserOnly != forUserOnly else { return }
        self.forUserOnly = forUserOnly
        resetHistory()
    }

    func resetHistory() {
        generation += 1
        cursor = .max
        recents = []
        capacity = 100
        isLoading = false
        hasEarlier = true
        cache.removeAll()
    }

    private(set) var recents = [ProjectArtifact]()
    private(set) var isLoading = false
    private(set) var hasEarlier = true
    private let location: ProjectLocation
    private var pinFile: URL { location.storage.appending(path: "artifact-pins.json", directoryHint: .notDirectory) }
    @ObservationIgnored private var cursor: Int64 = .max
    @ObservationIgnored private var capacity = 100
    @ObservationIgnored private var cache = [String: [ProjectArtifact]]()

    init(location: ProjectLocation) {
        self.location = location
    }

    func restore() throws {
        do {
            storedPins = try JSONDecoder().decode([ProjectArtifact].self, from: Data(contentsOf: pinFile))
        } catch CocoaError.fileReadNoSuchFile {
            storedPins = []
        }
    }

    func setPinned(_ artifact: ProjectArtifact, _ pinned: Bool) throws {
        var updated = storedPins.filter { $0.id != artifact.id }
        if pinned { updated.insert(artifact, at: 0) }
        try JSONEncoder().encode(updated).write(to: pinFile, options: .atomic)
        storedPins = updated
    }

    func files(for row: TranscriptItem, state: ProjectState) -> [ProjectArtifact] {
        guard !row.streaming, !forUserOnly || row.agentID != Agent.mainID || row.isForUser else { return [] }
        // Persisted message IDs are unique within a thread. Live replacements
        // invalidate their entry before the corresponding row is rendered.
        let key = row.agentID + "/" + row.id
        if let files = cache[key] { return files }
        let files = ProjectArtifact.extract(from: row, state: state, location: location)
        if cache.count >= 160 { cache.removeAll(keepingCapacity: true) }
        cache[key] = files
        return files
    }

    func receive(_ rows: [TranscriptItem], state: ProjectState) {
        for row in rows where !row.streaming {
            cache.removeValue(forKey: row.agentID + "/" + row.id)
            let files = files(for: row, state: state)
            if recents.contains(where: { $0.sequence == row.sequence }) {
                recents.removeAll { $0.sequence == row.sequence }
            }
            if !files.isEmpty { merge(files) }
        }
    }

    func load(state: ProjectState) async throws {
        guard !isLoading, hasEarlier else { return }
        isLoading = true
        let version = generation
        defer { if version == generation { isLoading = false } }
        let seen = Set(recents.map(\.id))
        let start = cursor
        let task = Task.detached(priority: .utility) { [location, forUserOnly] in
            try ArtifactPage.read(location: location, state: state, before: start, excluding: seen, forUserOnly: forUserOnly)
        }
        let page = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: { task.cancel() }
        guard generation == version else { return }
        // If live traffic displaced entries while we were reading, preserve
        // the newer cursor so the displaced paths can be requested again.
        if cursor == start {
            hasEarlier = page.before != nil
            cursor = page.before ?? 0
        }
        capacity = max(capacity, recents.count + page.items.count)
        merge(page.items)
    }

    private func merge(_ additional: [ProjectArtifact]) {
        // A completed stream may predate both a live event and a page that
        // was being read. Keep the latest occurrence of each path by sequence.
        var seen = Set<String>()
        var next = (recents + additional).sorted { $0.sequence > $1.sequence }.filter { seen.insert($0.id).inserted }
        if next.count > capacity {
            // Only explicit requests for older history grow the retained set.
            cursor = next[capacity].sequence + 1
            hasEarlier = true
            next.removeLast(next.count - capacity)
        }
        recents = next
    }
}

extension ProjectWindow {
    func artifacts(for row: TranscriptItem) -> [ProjectArtifact] { artifacts.files(for: row, state: state) }
    func isPinned(_ artifact: ProjectArtifact) -> Bool { artifacts.pins.contains { $0.id == artifact.id } }

    func pin(_ artifact: ProjectArtifact) {
        do { try artifacts.setPinned(artifact, true) }
        catch { self.error = error.localizedDescription }
    }

    func unpin(_ artifact: ProjectArtifact) {
        do { try artifacts.setPinned(artifact, false) }
        catch { self.error = error.localizedDescription }
    }

    func pinFile(_ url: URL) {
        guard let artifact = ProjectArtifact(selectedFile: url), artifact.availableURL != nil else {
            error = "Choose a local file, folder or app without symbolic or hard links."
            return
        }
        pin(artifact)
    }

    func showSource(_ artifact: ProjectArtifact) {
        guard let id = artifact.agentID, let message = artifact.messageID,
              artifact.sequence > 0, artifact.sequence < .max, state.agents[id] != nil, canOpenConversation(id) else {
            error = "This conversation is no longer available."
            return
        }
        guard !streamMode.filters(id) || artifact.sourceIsForUser == true else {
            error = "Open Full Stream to see this source."
            return
        }
        select(.conversation(id), jump: .init(id: message, sequence: artifact.sequence,
                                               isForUser: artifact.sourceIsForUser == true))
    }

    func loadEarlierArtifacts() {
        run { try await self.artifacts.load(state: self.state) }
    }
}

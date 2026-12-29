import AppKit
import ConductorCore
import MetalKit

/// The inspector stays short even when the project has years of history.
/// Pinned items are shown only once, in their own section.
struct ArtifactSections {
    let pins: [ProjectArtifact]
    let recent: [ProjectArtifact]
    let hasMore: Bool

    init(pins: [ProjectArtifact], recents: [ProjectArtifact], hasEarlier: Bool, expanded: Bool) {
        let pinned = Set(pins.map(\.id))
        let visible = recents.lazy.filter { !pinned.contains($0.id) }
        let pinLimit = 2, recentLimit = 3
        // A manually pinned build can later be shared in chat or replaced
        // in place. Keep its position, but link to the newest shared copy.
        let messages = Dictionary(recents.lazy.filter { pinned.contains($0.id) }.map { ($0.id, $0) },
                                  uniquingKeysWith: { first, _ in first })
        self.pins = pins.prefix(expanded ? pins.count : pinLimit).map { pin in
            guard let latest = messages[pin.id], latest.sequence > pin.sequence else { return pin }
            return latest
        }
        recent = expanded ? Array(visible) : Array(visible.prefix(recentLimit))
        hasMore = hasEarlier || pins.count > pinLimit || visible.dropFirst(recentLimit).first != nil
    }
}

@MainActor
final class InspectorArtifacts {
    private var storedPins = [ProjectArtifact]()
    private var forUserOnly = false
    private var generation = 0
    var pins: [ProjectArtifact] {
        storedPins.filter { !forUserOnly || $0.agentID != Agent.mainID || $0.sourceIsForUser == true }
    }

    func resetHistory(forUserOnly: Bool) {
        self.forUserOnly = forUserOnly
        generation += 1
        cursor = .max
        recents = []
        capacity = 100
        isLoading = false
        hasEarlier = true
    }

    private(set) var recents = [ProjectArtifact]()
    private(set) var isLoading = false
    private(set) var hasEarlier = true
    private let location: ProjectLocation
    private var pinFile: URL { location.storage.appending(path: "artifact-pins.json", directoryHint: .notDirectory) }
    private var cursor: Int64 = .max
    private var capacity = 100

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
        return ProjectArtifact.extract(from: row, state: state, location: location)
    }

    func receive(_ rows: [TranscriptItem], state: ProjectState) {
        for row in rows where !row.streaming {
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

@MainActor final class MetalInspector {
    private(set) var branch = ""
    private(set) var files: InspectorArtifacts?
    private(set) var problem: String?
    private var page: Task<Void, Never>?
    private var filtered = true
    var ticketIndex: TicketAgents?
    var expanded = false
    var jump: Task<Void, Never>?
    private var thumbnails = [ProjectArtifact: MTLTexture]()
    private var checked = Set<ProjectArtifact>()
    private(set) var missing = Set<ProjectArtifact>()

    deinit { page?.cancel(); jump?.cancel() }

    func start(_ view: Surface, location: ProjectLocation) {
        let files = InspectorArtifacts(location: location)
        self.files = files
        do { try files.restore() } catch { problem = error.localizedDescription }
        reload(view)
        Task { [weak self, weak view] in
            let name = await Task.detached(priority: .utility) { try? location.branch() }.value
            self?.branch = name ?? ""
            view?.refresh()
        }
    }

    func reload(_ view: Surface) {
        page?.cancel()
        jump?.cancel()
        filtered = view.filtered
        files?.resetHistory(forUserOnly: filtered)
        expanded = false
        load(view)
    }

    func load(_ view: Surface) {
        guard let files else { return }
        let state = view.snapshot.state
        page = Task { [weak self, weak view] in
            guard !Task.isCancelled else { return }
            do { try await files.load(state: state) }
            catch { if !Task.isCancelled { self?.problem = error.localizedDescription } }
            view?.refresh()
        }
    }

    func receive(_ rows: [TranscriptItem], view: Surface) {
        files?.receive(rows, state: view.snapshot.state)
        if rows.contains(where: { !$0.streaming }) { view.refresh() }
    }

    func sections(_ view: Surface) -> ArtifactSections {
        if filtered != view.filtered { reload(view) }
        let visibleIDs = Set(view.threads.map(\.id))
        func visible(_ item: ProjectArtifact) -> Bool {
            guard let id = item.agentID else { return true }
            return visibleIDs.contains(id)
        }
        return ArtifactSections(pins: files?.pins.filter(visible) ?? [],
                                recents: files?.recents.filter(visible) ?? [],
                                hasEarlier: files?.hasEarlier == true, expanded: expanded)
    }

    func thumbnail(_ file: ProjectArtifact, view: Surface) -> MTLTexture? {
        if checked.count >= 256 && !checked.contains(file) {
            thumbnails.removeAll()
            checked.removeAll()
            missing.removeAll()
        }
        guard checked.insert(file).inserted else { return thumbnails[file] }
        Task { [weak self, weak view] in
            let preview = await InspectorMedia.shared.preview(file, pixels: 64)
            guard let self, let view, self === view.inspectorState, checked.contains(file) else { return }
            if preview.failure == .missing { missing.insert(file) }
            if let image = preview.image {
                thumbnails[file] = try? await MTKTextureLoader(device: view.canvas.device)
                    .newTexture(cgImage: image, options: [.SRGB: false])
            }
            view.refresh()
        }
        return nil
    }
}

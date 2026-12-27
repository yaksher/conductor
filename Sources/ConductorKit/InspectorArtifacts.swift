import AppKit
import ConductorCore
import SwiftUI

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

struct InspectorArtifacts: View {
    let project: ProjectWindow
    @State private var browsing = false
    @State private var media: ProjectArtifact?

    var body: some View {
        let summary = sections(expanded: false)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Artifacts").fontWeight(.semibold)
                Spacer()
                if summary.hasMore {
                    Button("See all") { browsing = true }.buttonStyle(.borderless).font(.callout)
                        .accessibilityLabel("See all artifacts")
                }
                IconButton("plus", "Pin a file, folder or app…", size: 14, action: choosePin)
                IconButton("xmark", "Close inspector", size: 12) { project.inspectorVisible = false }
            }
            contents(summary)
        }
        .popover(isPresented: $browsing, arrowEdge: .leading) {
            VStack(spacing: 8) {
                HStack {
                    Text("All artifacts").font(.headline)
                    Spacer()
                    IconButton("xmark", "Close artifacts", size: 12) { browsing = false }
                }
                Line()
                OverflowScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        contents(sections(expanded: true))
                        if project.artifacts.hasEarlier && !project.artifacts.isLoading {
                            Button("Load older artifacts") { project.loadEarlierArtifacts() }
                                .buttonStyle(.borderless).padding(.vertical, 8)
                        }
                    }.padding(.trailing, 8)
                }
            }.padding(14).frame(width: 350, height: 390)
        }
        .sheet(item: $media) { MediaPreview(artifact: $0) }
    }

    private func sections(expanded: Bool) -> ArtifactSections {
        ArtifactSections(pins: project.artifacts.pins, recents: project.artifacts.recents,
                         hasEarlier: project.artifacts.hasEarlier, expanded: expanded)
    }

    @ViewBuilder private func contents(_ sections: ArtifactSections) -> some View {
        if !sections.pins.isEmpty {
            GroupHeading("Pinned")
            ForEach(sections.pins) { row($0, pinned: true) }
        }
        if !sections.recent.isEmpty {
            GroupHeading("Recent in chat")
            ForEach(sections.recent) { row($0, pinned: false) }
        }
        if project.artifacts.isLoading {
            ProgressView().controlSize(.mini).frame(maxWidth: .infinity)
        } else if sections.pins.isEmpty && sections.recent.isEmpty {
            Text("Files shared in chat appear here.").font(.callout).foregroundStyle(Color.mutedInk)
            Button("Pin a file or app…", action: choosePin).buttonStyle(.borderless).font(.callout)
        }
    }

    private func row(_ artifact: ProjectArtifact, pinned: Bool) -> some View {
        InspectorArtifactRow(project: project, artifact: artifact, pinned: pinned,
                             browsing: $browsing, media: $media)
    }

    private func choosePin() {
        let panel = NSOpenPanel()
        panel.title = "Pin a file, folder or app"
        panel.prompt = "Pin"
        panel.directoryURL = project.directory
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.treatsFilePackagesAsDirectories = false
        if panel.runModal() == .OK, let url = panel.url { project.pinFile(url) }
    }
}

private struct InspectorArtifactRow: View {
    let project: ProjectWindow
    let artifact: ProjectArtifact
    let pinned: Bool
    @Binding var browsing: Bool
    @Binding var media: ProjectArtifact?
    @State private var preview: LocalMedia.Preview?

    private var canPreview: Bool {
        [.image, .video, .audio].contains(artifact.kind) || htmlRoot != nil
    }

    private var htmlRoot: URL? {
        guard ["htm", "html"].contains(artifact.url.pathExtension.lowercased()) else { return nil }
        return (project.state.workspaces.map(\.git.path) + [project.location.root]).first {
            (try? PreviewFiles(file: artifact.url, root: $0)) != nil
        }
    }

    var body: some View {
        HStack(spacing: 1) {
            Button { open(reveal: false) } label: {
                HStack(spacing: 8) {
                    Group {
                        if let image = preview?.image {
                            Image(decorative: image, scale: 2).resizable().scaledToFill()
                        } else { Symbol(artifact.kind.attachmentSymbol, size: 15).foregroundStyle(Color.mutedInk) }
                    }
                    .frame(width: 30, height: 30)
                    .background(Color.panel).clipShape(RoundedRectangle(cornerRadius: 6))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: artifact.name).font(.system(size: 12, weight: .medium))
                            .truncationMode(.middle)
                        if preview?.failure == .missing {
                            Text("Unavailable").foregroundStyle(Color.warn)
                        } else if let name = artifact.senderName {
                            HStack(spacing: 4) {
                                Text(verbatim: name)
                                Text("·")
                                Text(artifact.timestamp, style: .relative).layoutPriority(1)
                            }.foregroundStyle(Color.mutedInk)
                        } else {
                            Text(verbatim: artifact.url.deletingLastPathComponent().path)
                                .truncationMode(.head).foregroundStyle(Color.mutedInk)
                        }
                    }.font(.caption).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                }.padding(.vertical, 2)
            }
            .buttonStyle(HoverStyle())
            .help((canPreview ? "Preview" : "Show in Finder") + "\n" + artifact.url.path)
            IconButton(pinned ? "pin.fill" : "pin", pinned ? "Unpin \(artifact.name)" : "Pin \(artifact.name)", size: 12) {
                if pinned { project.unpin(artifact) } else { project.pin(artifact) }
            }
            .foregroundStyle(pinned ? Color.brand : Color.mutedInk)
            .disabled(!pinned && preview?.failure == .missing)
            Menu { actions } label: {
                Symbol("ellipsis", size: 13).frame(width: 22, height: 25)
            }.discreetMenu().accessibilityLabel("Actions for \(artifact.name)")
        }
        .contextMenu { actions }
        .task(id: artifact) {
            let result = await LocalMedia.shared.preview(artifact, pixels: 64)
            if !Task.isCancelled { preview = result }
        }
    }

    @ViewBuilder private var actions: some View {
        if canPreview { Button("Preview") { open(reveal: false) } }
        Button("Show in Finder") { open(reveal: true) }
        if artifact.messageID != nil, let id = artifact.agentID, project.canOpenConversation(id) {
            Button("Show in Chat") {
                browsing = false
                project.showSource(artifact)
            }
        }
        Button("Copy Path") { project.copy(artifact.url.path) }
    }

    private func open(reveal: Bool) {
        browsing = false
        guard let file = artifact.availableURL else {
            project.error = "This artifact is missing or unavailable.\n" + artifact.url.path
            return
        }
        if !reveal, [.image, .video, .audio].contains(artifact.kind) {
            media = artifact
        } else if !reveal, let root = htmlRoot {
            project.follow(file.path, in: root)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([file])
        }
    }
}

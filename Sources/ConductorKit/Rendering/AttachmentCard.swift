import AppKit
import ConductorCore
import SwiftUI

struct MessageAttachments: View {
    let project: ProjectWindow
    let artifacts: [ProjectArtifact]
    @State private var count = 4

    var body: some View {
        ForEach(artifacts.prefix(count)) { artifact in
            AttachmentCard(project: project, artifact: artifact)
        }
        if artifacts.count > count {
            Button("Show more files (\(artifacts.count - count))") { count += 4 }
                .buttonStyle(.borderless).font(.callout)
        }
    }
}

extension ProjectArtifact.Kind {
    var attachmentSymbol: String {
        switch self {
        case .image: "photo"
        case .video: "film"
        case .audio: "waveform"
        case .pdf: "doc.richtext"
        case .folder: "folder"
        case .app: "app.dashed"
        case .file: "doc"
        }
    }
}

struct AttachmentCard: View {
    let project: ProjectWindow
    let artifact: ProjectArtifact
    @State private var preview: LocalMedia.Preview?
    @State private var expanded = false
    @State private var playing = false

    private var playable: Bool { artifact.kind == .audio || artifact.kind == .video }
    private var unavailable: Bool { preview?.failure == .missing }
    private var subtitle: String {
        let ext = artifact.url.pathExtension
        let type = ext.isEmpty || artifact.kind == .folder ? artifact.kind.rawValue.capitalized : ext.uppercased()
        if let failure = preview?.failure { return "\(type) · \(failure.rawValue)" }
        if let bytes = preview?.bytes {
            return "\(type) · \(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))"
        }
        return type
    }

    var body: some View {
        VStack(spacing: 0) {
            if let image = preview?.image {
                Button { expanded = true } label: {
                    Image(decorative: image, scale: 1).resizable().scaledToFit()
                        .frame(maxHeight: 240).fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity)
                        .background(Color.tintPanel).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel("Expand \(artifact.name)").help("Expand image")
            } else if playing {
                MediaPlayback(artifact: artifact)
                    .frame(maxWidth: .infinity)
                    .frame(height: artifact.kind == .video ? 218 : 46)
                    .clipped()
            }
            HStack(spacing: 5) {
                Button(action: primaryAction) {
                    HStack(spacing: 9) {
                        Symbol(playable && !playing ? "play.circle.fill" : artifact.kind.attachmentSymbol,
                               size: playable && !playing ? 26 : 19)
                            .foregroundStyle(Color.brand).frame(width: 30)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: artifact.name).font(.system(size: 13, weight: .medium))
                                .foregroundStyle(Color.ink).lineLimit(1).truncationMode(.middle)
                            Text(verbatim: subtitle).font(.system(size: 11)).foregroundStyle(Color.mutedInk)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(primaryLabel + " · " + artifact.url.path)
                .accessibilityLabel(primaryLabel + " " + artifact.name + ", " + subtitle)
                if playing {
                    IconButton("stop.fill", "Stop playback", size: 11) { playing = false }
                }
                let pinned = project.isPinned(artifact)
                IconButton(pinned ? "pin.fill" : "pin", pinned ? "Unpin" : "Pin", size: 13) {
                    if pinned { project.unpin(artifact) } else { project.pin(artifact) }
                }
                .foregroundStyle(pinned ? Color.brand : Color.mutedInk)
                .disabled(unavailable && !pinned)
                IconButton("folder", "Reveal in Finder", size: 13) { reveal() }
                    .foregroundStyle(Color.mutedInk).disabled(unavailable)
            }
            .padding(.horizontal, 9).padding(.vertical, 9)
        }
        .frame(maxWidth: 410)
        .background(Color.raised)
        .clipShape(RoundedRectangle(cornerRadius: 11))
        .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(Color.stroke))
        .sheet(isPresented: $expanded) { MediaPreview(artifact: artifact) }
        .task(id: artifact.id) { await refresh() }
        .onDisappear {
            playing = false
            preview = nil
        }
    }

    private var primaryLabel: String {
        if unavailable { return "Check again" }
        if playable { return playing ? "Stop playback" : "Play" }
        if preview?.image != nil { return "Expand" }
        if htmlRoot != nil { return "Preview HTML" }
        return "Reveal in Finder"
    }

    private var htmlRoot: URL? {
        guard ["html", "htm"].contains(artifact.url.pathExtension.lowercased()) else { return nil }
        return ([project.location.root] + project.state.workspaces.map(\.git.path))
            .first { artifact.id.hasPrefix($0.path + "/") }
    }

    private func primaryAction() {
        if unavailable { Task { await refresh() } }
        else if playable { playing.toggle() }
        else if preview?.image != nil { expanded = true }
        else if let root = htmlRoot, let url = artifact.availableURL { project.follow(url.path, in: root) }
        else { reveal() }
    }

    private func reveal() {
        guard let url = artifact.availableURL else {
            preview = .init(bytes: nil, failure: .missing)
            project.toast("File unavailable")
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func refresh() async {
        let result = await LocalMedia.shared.preview(artifact, pixels: 820)
        if !Task.isCancelled { preview = result }
    }
}

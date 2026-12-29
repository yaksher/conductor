import AppKit
import ConductorCore
import SwiftUI

struct MessageAttachments: View {
    let project: ProjectWindow
    let artifacts: [ProjectArtifact]
    @State private var count = 4

    var body: some View {
        let visible = Array(artifacts.prefix(count))
        ForEach(runs(in: visible), id: \.lowerBound) { range in
            if visible[range.lowerBound].kind == .image {
                AttachmentImageFlow {
                    ForEach(visible[range]) { artifact in
                        AttachmentCard(project: project, artifact: artifact)
                    }
                }
            } else {
                AttachmentCard(project: project, artifact: visible[range.lowerBound])
                    .id(visible[range.lowerBound].id)
            }
        }
        if artifacts.count > count {
            Button("Show more files (\(artifacts.count - count))") { count += 4 }
                .buttonStyle(.borderless).font(.callout)
        }
    }

    private func runs(in visible: [ProjectArtifact]) -> [Range<Int>] {
        var runs = [Range<Int>]()
        for index in visible.indices {
            if visible[index].kind == .image, let last = runs.last, visible[last.lowerBound].kind == .image {
                runs[runs.count - 1] = last.lowerBound..<(index + 1)
            } else {
                runs.append(index..<(index + 1))
            }
        }
        return runs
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
    @Environment(\.colorScheme) private var colorScheme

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
        Group {
            if let image = preview?.image {
                AttachmentThumbnail(image: image, name: artifact.name, height: 108) { expanded = true }
                    .overlay(alignment: .topTrailing) {
                        imageMenu
                            .padding(4)
                    }
            } else {
                fileCard
            }
        }
        .draggable(artifact.url)
        .contextMenu {
            if artifact.kind == .app || artifact.isDocument {
                Button(artifact.openLabel) { project.openFile(artifact) }
            }
            Button("Show in Finder") { project.openFile(artifact, revealOnly: true) }
            Button("Copy Path") { project.copy(artifact.id) }
        }
        .sheet(isPresented: $expanded) { MediaPreview(artifact: artifact) }
        .task(id: artifact.id) { await refresh() }
        .onDisappear {
            playing = false
            preview = nil
        }
    }

    private var fileCard: some View {
        VStack(spacing: 0) {
            if playing {
                MediaPlayback(artifact: artifact)
                    .frame(maxWidth: .infinity)
                    .frame(height: artifact.kind == .video ? 218 : 46)
                    .clipped()
            }
            HStack(spacing: 5) {
                Button(action: primaryAction) { fileLabel }
                    .buttonStyle(.plain)
                    .help(primaryLabel + " · " + artifact.url.path)
                    .accessibilityLabel(primaryLabel + " " + artifact.name + ", " + subtitle)
                if playing {
                    IconButton("stop.fill", "Stop playback", size: 11) { playing = false }
                }
                if artifact.kind == .image {
                    imageMenu
                } else {
                    IconButton(pinned ? "pin.fill" : "pin", pinned ? "Unpin" : "Pin", size: 13, action: togglePin)
                        .foregroundStyle(pinned ? Color.brand : Color.mutedInk)
                        .disabled(unavailable && !pinned)
                    IconButton("folder", "Show in Finder", size: 13) { project.openFile(artifact, revealOnly: true) }
                        .foregroundStyle(Color.mutedInk).disabled(unavailable)
                }
            }
            .padding(.horizontal, 9).padding(.vertical, 9)
        }
        .frame(maxWidth: 410)
        .background(Color.raised)
        .clipShape(RoundedRectangle(cornerRadius: 11))
        .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(Color.stroke))
    }

    private var fileLabel: some View {
        let subtitleLines: Int = artifact.kind == .image ? 2 : 1
        return HStack(spacing: 9) {
            if artifact.kind != .image {
                Symbol(playable && !playing ? "play.circle.fill" : artifact.kind.attachmentSymbol,
                       size: playable && !playing ? 26 : 19)
                    .foregroundStyle(Color.brand).frame(width: 30)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: artifact.name).font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color.ink).lineLimit(1).truncationMode(.middle)
                Text(verbatim: subtitle).font(.system(size: 11)).foregroundStyle(Color.mutedInk)
                    .lineLimit(subtitleLines)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }

    private var pinned: Bool { project.isPinned(artifact) }

    private func togglePin() {
        if pinned { project.unpin(artifact) } else { project.pin(artifact) }
    }

    private var imageMenu: some View {
        Menu {
            Button(pinned ? "Unpin" : "Pin", action: togglePin)
                .disabled(unavailable && !pinned)
            Button("Show in Finder") { project.openFile(artifact, revealOnly: true) }.disabled(unavailable)
            Button("Copy Path") { project.copy(artifact.id) }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 25, height: 25)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .frame(width: 25, height: 25)
        .background {
            if preview?.image != nil {
                Circle().fill(.black.opacity(0.65)).frame(width: 25, height: 25)
            }
        }
        .environment(\.colorScheme, preview?.image == nil ? colorScheme : .dark)
        .accessibilityLabel("Actions for \(artifact.name)")
        .help("Image actions")
    }

    private var primaryLabel: String {
        if unavailable { return "Check again" }
        if playable { return playing ? "Stop playback" : "Play" }
        if preview?.image != nil { return "Expand" }
        if project.canPreviewHTML(artifact) { return "Preview HTML" }
        return artifact.openLabel
    }

    private func primaryAction() {
        if unavailable { Task { await refresh() } }
        else if playable { playing.toggle() }
        else if preview?.image != nil { expanded = true }
        else { project.openFile(artifact) }
    }

    private func refresh() async {
        let result = await LocalMedia.shared.preview(artifact, pixels: 480)
        if !Task.isCancelled { preview = result }
    }
}

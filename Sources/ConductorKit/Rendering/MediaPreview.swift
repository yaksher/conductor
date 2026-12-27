import AVKit
import ConductorCore
import SwiftUI

/// The inspector and chat both present this sheet for an explicit, local
/// selection. A preview never opens another app or follows a transcript URL.
struct MediaPreview: View {
    let artifact: ProjectArtifact
    @Environment(\.dismiss) private var dismiss
    @State private var preview: LocalMedia.Preview?

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text(verbatim: artifact.name).font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Group {
                if artifact.kind == .video || artifact.kind == .audio {
                    MediaPlayback(artifact: artifact)
                } else if let image = preview?.image {
                    Image(decorative: image, scale: 1).resizable().scaledToFit()
                        .accessibilityLabel(artifact.name)
                } else if let failure = preview?.failure {
                    Text(failure.rawValue).foregroundStyle(.secondary)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(16)
        .frame(minWidth: 260, idealWidth: artifact.kind == .audio ? 480 : 760, maxWidth: 1100,
               minHeight: 116, idealHeight: artifact.kind == .audio ? 116 : 540, maxHeight: 900)
        .task(id: artifact.id) {
            guard artifact.kind == .image else { return }
            let result = await LocalMedia.shared.preview(artifact, pixels: 2400)
            if !Task.isCancelled { preview = result }
        }
    }
}

struct MediaPlayback: View {
    let artifact: ProjectArtifact
    @State private var player: AVPlayer?
    @State private var failure: LocalMedia.Failure?

    var body: some View {
        ZStack {
            if let failure {
                Label(failure.rawValue, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.secondary).font(.callout)
            } else if let player, let item = player.currentItem {
                NativePlayer(player: player, video: artifact.kind == .video)
                    .onReceive(item.publisher(for: \.status)) { status in
                        if status == .failed { failure = .unsupported }
                    }
                    .onReceive(NotificationCenter.default.publisher(for: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)) { _ in
                        failure = .unsupported
                    }
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: artifact.id) {
            do {
                let asset = try await LocalMedia.shared.playableAsset(artifact)
                guard !Task.isCancelled else { return }
                let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
                player.allowsExternalPlayback = false
                self.player = player
                player.play()
            } catch {
                if !Task.isCancelled { failure = error as? LocalMedia.Failure ?? .unsupported }
            }
        }
        .onDisappear {
            player?.pause()
            player = nil
        }
    }
}

private struct NativePlayer: NSViewRepresentable {
    let player: AVPlayer
    let video: Bool

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.showsFullScreenToggleButton = video
        view.allowsVideoFrameAnalysis = false
        view.updatesNowPlayingInfoCenter = false
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) {
        view.player?.pause()
        view.player = nil
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: AVPlayerView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 320, height: video ? 180 : 42))
    }
}

import AVFoundation
import ConductorCore
import ImageIO
import UniformTypeIdentifiers

/// Serialize ImageIO work so a long transcript cannot launch dozens of
/// concurrent decodes. The view retains only a downsampled first frame.
actor InspectorMedia {
    static let shared = InspectorMedia()
    static let imageByteLimit = 64 * 1024 * 1024

    enum Failure: String, Error {
        case missing = "File unavailable"
        case tooLarge = "Too large to preview"
        case unsupported = "Preview unavailable"
    }

    struct Preview {
        let bytes: Int?
        var image: CGImage?
        var failure: Failure?
    }

    func preview(_ artifact: ProjectArtifact, pixels: Int) -> Preview {
        guard !Task.isCancelled, let url = artifact.availableURL,
              let info = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]) else {
            return Preview(bytes: nil, failure: .missing)
        }
        var result = Preview(bytes: info.isRegularFile == true ? info.fileSize : nil)
        guard artifact.kind == .image else { return result }
        guard let size = result.bytes, size > 0 else {
            result.failure = .unsupported
            return result
        }
        guard size <= Self.imageByteLimit else {
            result.failure = .tooLarge
            return result
        }
        guard let data = artifact.imageData(maxBytes: Self.imageByteLimit),
              let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            result.failure = .unsupported
            return result
        }
        do { result.image = try thumbnail(source, pixels: pixels) }
        catch { result.failure = error as? Failure ?? .unsupported }
        return result
    }

    private func thumbnail(_ source: CGImageSource, pixels: Int) throws -> CGImage {
        guard let type = CGImageSourceGetType(source) as String?,
              ["public.png", "public.jpeg", "public.heic", "public.heif", "public.tiff", "public.avif",
               "com.compuserve.gif", "com.microsoft.bmp", "org.webmproject.webp"].contains(type),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0 else {
            throw Failure.unsupported
        }
        guard width <= 80_000_000 / height else { throw Failure.tooLarge }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels
        ]
        guard !Task.isCancelled, let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { throw Failure.unsupported }
        return image
    }

    /// No playlists, external tracks, or aliases. Even local containers can
    /// reference remote resources or files outside the approved artifact.
    func playableAsset(_ artifact: ProjectArtifact) async throws -> AVURLAsset {
        guard artifact.kind == .video || artifact.kind == .audio,
              let url = artifact.availableURL, url.isFileURL,
              try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw Failure.missing
        }
        let asset = AVURLAsset(url: url, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue,
            AVURLAssetShouldSupportAliasDataReferencesKey: false
        ])
        guard try await asset.load(.isPlayable) else { throw Failure.unsupported }
        return asset
    }
}

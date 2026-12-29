import Foundation
import ImageIO
import UniformTypeIdentifiers

struct ComposerImage: Identifiable, Sendable {
    static let countLimit = 3
    static let byteLimit = 4 * 1024 * 1024
    let id = UUID()
    let jpeg: Data
    var dataURL: String { "data:image/jpeg;base64," + jpeg.base64EncodedString() }

    enum Failure: LocalizedError {
        case invalid, tooLarge, full
        var errorDescription: String? {
            switch self {
            case .invalid: "Choose a still JPEG, PNG, HEIF or WebP image."
            case .tooLarge: "Choose an image up to 20 MiB and 32 megapixels."
            case .full: "Attach up to three images totaling 4 MiB after resizing."
            }
        }
    }
}

/// Serialize decoding so several large selections don't compete for memory.
actor ComposerImageProcessor {
    static let shared = ComposerImageProcessor()

    func prepare(_ data: Data, remaining: Int) throws -> ComposerImage {
        try Task.checkCancellation()
        guard data.count <= 20 * 1024 * 1024 else { throw ComposerImage.Failure.tooLarge }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              CGImageSourceGetStatus(source) == .statusComplete,
              let type = CGImageSourceGetType(source) as String?,
              [UTType.jpeg, .png, .webP, .heic, .heif].contains(where: { $0.identifier == type }),
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0
        else { throw ComposerImage.Failure.invalid }
        guard width <= 32_000_000 / height else { throw ComposerImage.Failure.tooLarge }

        for dimension in [2048, 1536, 1024] {
            try Task.checkCancellation()
            let bytes = try autoreleasepool { () throws -> Data in
                let config: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: dimension
                ]
                guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, config as CFDictionary),
                      image.width <= dimension, image.height <= dimension,
                      let space = CGColorSpace(name: CGColorSpace.sRGB),
                      let context = CGContext(data: nil, width: image.width, height: image.height,
                                              bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
                else { throw ComposerImage.Failure.invalid }
                // Flatten transparency and discard source profiles, metadata and auxiliary images.
                let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
                context.setFillColor(gray: 1, alpha: 1)
                context.fill(rect)
                context.draw(image, in: rect)
                let output = NSMutableData()
                guard let raster = context.makeImage(),
                      let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil)
                else { throw ComposerImage.Failure.invalid }
                CGImageDestinationAddImage(destination, raster, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
                guard CGImageDestinationFinalize(destination), output.length > 0 else { throw ComposerImage.Failure.invalid }
                return output as Data
            }
            if bytes.count <= min(remaining, ComposerImage.byteLimit / ComposerImage.countLimit) {
                return ComposerImage(jpeg: bytes)
            }
        }
        throw ComposerImage.Failure.full
    }
}

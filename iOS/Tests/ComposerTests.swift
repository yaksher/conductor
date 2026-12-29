import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import ConductorMobile

final class ComposerTests: XCTestCase {
    private func fixture() throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: 3200, height: 800, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        let metadata: [CFString: Any] = [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFArtist: "Fixture artist"],
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 12.5, kCGImagePropertyGPSLatitudeRef: "N"]
        ]
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), metadata as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    func testOrientationAppliedAndMetadataRemoved() async throws {
        let source = try fixture()
        let result = try await ComposerImageProcessor.shared.prepare(source, remaining: ComposerImage.byteLimit)
        let image = try XCTUnwrap(CGImageSourceCreateWithData(result.jpeg as CFData, nil))
        let info = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any])
        XCTAssertEqual(info[kCGImagePropertyPixelWidth] as? Int, 512)
        XCTAssertEqual(info[kCGImagePropertyPixelHeight] as? Int, 2048)
        XCTAssertNil(info[kCGImagePropertyGPSDictionary])
        XCTAssertNil(result.jpeg.range(of: Data("Fixture artist".utf8)))
        XCTAssertLessThanOrEqual(result.jpeg.count, ComposerImage.byteLimit)
    }

    @MainActor func testReplyAndImageSurviveFailure() async throws {
        let draft = ComposerDraft()
        let source = try fixture()
        await draft.attach([source]) { $0 }
        draft.reply(to: MobileMessage(id: "feed", kind: "user", text: "Example", timestamp: 0,
                                      streaming: false, truncated: false, itemID: "target"), audience: .forYou)
        XCTAssertFalse(draft.canSubmit(to: .fullStream))
        var submissions = 0
        await draft.submit(to: .forYou) { text, target, urls in
            submissions += 1
            XCTAssertEqual(text, "")
            XCTAssertEqual(target, "target")
            XCTAssertEqual(urls.count, 1)
            XCTAssertTrue(urls.first?.hasPrefix("data:image/jpeg;base64,") == true)
            XCTAssertFalse(draft.canSubmit(to: .forYou))
            return false
        }
        XCTAssertEqual(submissions, 1)
        XCTAssertEqual(draft.quote?.id, "target")
        draft.cancelReply()
        XCTAssertNil(draft.quote)
        XCTAssertTrue(draft.canSubmit(to: .fullStream))
        await draft.submit(to: .fullStream) { _, target, urls in
            XCTAssertNil(target)
            XCTAssertEqual(urls.count, 1)
            draft.text = "New edit"
            return true
        }
        XCTAssertTrue(draft.images.isEmpty)
        XCTAssertEqual(draft.text, "New edit")
    }

    @MainActor func testLimitsAndRemoval() async throws {
        let draft = ComposerDraft()
        draft.text = String(repeating: "é", count: 4096)
        XCTAssertTrue(draft.canSubmit(to: .forYou))
        draft.text += "x"
        XCTAssertFalse(draft.canSubmit(to: .forYou))
        draft.text = "  "
        XCTAssertFalse(draft.canSubmit(to: .forYou))
        let source = try fixture()
        await draft.attach([source, source, source]) { $0 }
        XCTAssertEqual(draft.images.count, 3)
        await draft.attach([source]) { _ in XCTFail("Should not load a fourth image"); return nil }
        XCTAssertNotNil(draft.imageError)
        draft.remove(try XCTUnwrap(draft.images.first?.id))
        await draft.attach([Data([1, 2, 3])]) { $0 }
        XCTAssertEqual(draft.images.count, 2)
        XCTAssertNotNil(draft.imageError)
    }
}

import AppKit
import XCTest
@testable import ConductorCore
@testable import ConductorMetal

final class MetalInspectorMediaTests: XCTestCase {
    func testThumbnailAndOfflineDemoUseOnlyApprovedFiles() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let document = root.appendingPathComponent("index.html")
        let html = Data("<img src='fixture.png'>".utf8)
        try html.write(to: document)
        let file = root.appendingPathComponent("fixture.png")
        let image = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 80, pixelsHigh: 40,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 32))
        let data = try XCTUnwrap(image.representation(using: .png, properties: [:]))
        try data.write(to: file)
        let artifact = try XCTUnwrap(ProjectArtifact(selectedFile: file))
        let preview = await InspectorMedia.shared.preview(artifact, pixels: 32)
        XCTAssertEqual(preview.bytes, data.count)
        XCTAssertEqual(preview.image?.width, 32)
        XCTAssertEqual(preview.image?.height, 16)
        let demo = try PreviewFiles(file: document, root: root)
        let resource = PreviewFiles.entry.deletingLastPathComponent().appendingPathComponent("fixture.png")
        XCTAssertEqual(try demo.read(PreviewFiles.entry).data, html)
        XCTAssertEqual(try demo.read(resource).data, data)
        XCTAssertThrowsError(try demo.read(file))
        XCTAssertThrowsError(try demo.read(XCTUnwrap(URL(string: "https://example.invalid/fixture.png"))))
        try files.removeItem(at: file)
        try files.createSymbolicLink(at: file, withDestinationURL: document)
        XCTAssertThrowsError(try demo.read(resource))
        let replaced = await InspectorMedia.shared.preview(artifact, pixels: 32)
        XCTAssertNil(replaced.image)
        XCTAssertEqual(replaced.failure, .missing)
    }
}

import AppKit
import SwiftUI
import XCTest
@testable import ConductorCore
@testable import ConductorKit

final class AttachmentThumbnailTests: XCTestCase {
    @MainActor
    func testTranscriptTilesFitTogetherAndWrapWithAReply() async throws {
        try await withProject { project, root in
            let blue = try makeImage(named: "Coastal study.png", color: .blue, in: root)
            let orange = try makeImage(named: "Desert study.png", color: .orange, in: root)
            var row = TranscriptItem(agentID: Agent.mainID, kind: .user, text: "Two directions for the cover.")
            var original = TranscriptItem(agentID: Agent.mainID, kind: .assistant, text: "Could you share both studies?")
            original.sequence = 1
            row.files = [blue, orange]
            row.reply = ReplyReference(original, in: project.agent)

            for width: CGFloat in [500, 300] {
                let host = NSHostingView(rootView: MessageRow(project: project, row: row)
                    .padding(12).frame(width: width).background(Color.canvas).environment(\.colorScheme, .light))
                let shot = try await capture(host, width: width)
                let blueBounds = try XCTUnwrap(bounds(of: .blue, in: shot))
                let orangeBounds = try XCTUnwrap(bounds(of: .orange, in: shot))
                XCTAssertGreaterThan(blueBounds.height, 70)
                XCTAssertLessThanOrEqual(blueBounds.width, 170)
                XCTAssertLessThan(orangeBounds.maxX, width)
                if width == 500 {
                    XCTAssertLessThan(blueBounds.maxX, orangeBounds.minX)
                    XCTAssertEqual(blueBounds.minY, orangeBounds.minY, accuracy: 6)
                } else {
                    XCTAssertLessThan(blueBounds.maxY, orangeBounds.minY)
                    XCTAssertEqual(blueBounds.midX, orangeBounds.midX, accuracy: 6)
                }
                try writeCapture(shot, named: width == 500 ? "transcript-images" : "transcript-images-narrow")
            }
        }
    }

    @MainActor
    func testComposerRendersImageTilesAlongsideFileAndMissingImage() async throws {
        try await withProject { project, root in
            let blue = try makeImage(named: "Coastal study.png", color: .blue, in: root)
            let orange = try makeImage(named: "Desert study.png", color: .orange, in: root)
            let notes = root.appendingPathComponent("Cover notes.txt")
            try Data("Synthetic notes".utf8).write(to: notes)
            let missing = root.appendingPathComponent("Missing reference.png")
            XCTAssertTrue(project.draft.addAttachments([blue, orange, missing, notes]))
            project.draft.text = "Both cover studies are ready for review."

            let width: CGFloat = 760
            let host = NSHostingView(rootView: Composer(project: project)
                .padding(12).frame(width: width).background(Color.canvas).environment(\.colorScheme, .light))
            let shot = try await capture(host, width: width)
            let blueBounds = try XCTUnwrap(bounds(of: .blue, in: shot))
            let orangeBounds = try XCTUnwrap(bounds(of: .orange, in: shot))
            XCTAssertGreaterThan(blueBounds.height, 45)
            XCTAssertGreaterThan(blueBounds.width, 85)
            XCTAssertLessThan(blueBounds.maxX, orangeBounds.minX)
            XCTAssertEqual(blueBounds.minY, orangeBounds.minY, accuracy: 6)
            XCTAssertEqual(project.draft.files.map(\.lastPathComponent),
                           ["Coastal study.png", "Desert study.png", "Missing reference.png", "Cover notes.txt"])
            try writeCapture(shot, named: "composer-images")
        }
    }

    @MainActor
    private func withProject(_ body: (ProjectWindow, URL) async throws -> Void) async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let git = try GitCommand(root: root)
        try git.run(["init", "--template=", "-b", "main"])
        try git.run(["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                     "commit", "--no-gpg-sign", "--allow-empty", "-m", "Fixture"])
        let storage = root.appendingPathComponent("state", isDirectory: true)
        let engine = try await ProjectEngine.open(ProjectLocation(root: root, storage: storage))
        do {
            var snapshot = await engine.snapshot()
            snapshot.connection = .ready
            try await body(ProjectWindow(engine: engine, initial: snapshot), root)
            await engine.shutdown()
        } catch {
            await engine.shutdown()
            throw error
        }
    }

    @MainActor
    private func capture<Content: View>(_ host: NSHostingView<Content>, width: CGFloat) async throws -> NSBitmapImageRep {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 550),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        let deadline = ContinuousClock.now + .seconds(3)
        repeat {
            host.layoutSubtreeIfNeeded()
            window.setContentSize(host.fittingSize)
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            if bounds(of: .blue, in: bitmap) != nil && bounds(of: .orange, in: bitmap) != nil { return bitmap }
            try await Task.sleep(for: .milliseconds(30))
        } while ContinuousClock.now < deadline
        throw ConductorError("The native view did not draw both fixture images.")
    }

    private enum Tint { case blue, orange }

    private func bounds(of tint: Tint, in image: NSBitmapImageRep) -> CGRect? {
        let width = image.pixelsWide
        let height = image.pixelsHigh
        let scale = CGFloat(width) / image.size.width
        guard let cgImage = image.cgImage,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let rgba = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                   bytesPerRow: width * 4, space: colorSpace,
                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue |
                                       CGBitmapInfo.byteOrder32Big.rawValue),
              let data = rgba.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        rgba.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        var rect = CGRect.null
        for y in stride(from: 0, to: height, by: 2) {
            var start: Int?
            for x in 0...width {
                let match: Bool
                if x < width {
                    let pixel = data + y * rgba.bytesPerRow + x * 4
                    let red = Int(pixel[0]), green = Int(pixel[1]), blue = Int(pixel[2])
                    switch tint {
                    case .blue: match = blue > 165 && blue - red > 102 && blue - green > 51
                    case .orange: match = red > 204 && red - green > 51 && green - blue > 56
                    }
                } else {
                    match = false
                }
                if match {
                    if start == nil { start = x }
                } else if let left = start {
                    // Skip text and icons that happen to contain similar colors.
                    if CGFloat(x - left) >= 24 * scale {
                        rect = rect.union(CGRect(x: CGFloat(left) / scale, y: CGFloat(y) / scale,
                                                 width: CGFloat(x - left) / scale, height: 1))
                    }
                    start = nil
                }
            }
        }
        return rect.isNull ? nil : rect
    }

    private func makeImage(named name: String, color: Tint, in root: URL) throws -> URL {
        let context = try XCTUnwrap(CGContext(data: nil, width: 320, height: 210, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let sky = color == .blue ? CGColor(red: 0.04, green: 0.40, blue: 0.87, alpha: 1)
                                 : CGColor(red: 0.96, green: 0.48, blue: 0.07, alpha: 1)
        context.setFillColor(sky)
        context.fill(CGRect(x: 0, y: 0, width: 320, height: 210))
        context.setFillColor(CGColor(red: 1, green: 0.88, blue: 0.61, alpha: 1))
        context.fillEllipse(in: CGRect(x: 205, y: 115, width: 52, height: 52))
        context.setFillColor(color == .blue ? CGColor(red: 0.02, green: 0.22, blue: 0.37, alpha: 1)
                                             : CGColor(red: 0.52, green: 0.15, blue: 0.14, alpha: 1))
        context.move(to: CGPoint(x: 0, y: 0))
        for point in [CGPoint(x: 0, y: 45), CGPoint(x: 80, y: 112), CGPoint(x: 154, y: 52),
                      CGPoint(x: 231, y: 94), CGPoint(x: 320, y: 41), CGPoint(x: 320, y: 0)] {
            context.addLine(to: point)
        }
        context.closePath()
        context.fillPath()
        let image = try XCTUnwrap(context.makeImage())
        let data = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        let url = root.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    private func writeCapture(_ shot: NSBitmapImageRep, named name: String) throws {
        guard let path = ProcessInfo.processInfo.environment["CONDUCTOR_THUMBNAIL_CAPTURE_DIR"] else { return }
        let output = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let data = try XCTUnwrap(shot.representation(using: .png, properties: [:]))
        try data.write(to: output.appendingPathComponent("\(name).png"))
    }
}

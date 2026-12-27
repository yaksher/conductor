import AppKit
@testable import ConductorCore
@testable import ConductorKit
import SwiftUI
import XCTest

@MainActor final class ChatIntegrationTests: XCTestCase {
    func testSplitChatAndLocalReview() async throws {
        _ = NSApplication.shared
        var snapshot = ProjectSnapshot(connection: .ready)
        snapshot.multiplayer.mode = .hosting
        snapshot.humanChat = .init(scope: "fixture", revision: 1, machineID: "host", isHost: true, canSend: true)
        let location = ProjectLocation(root: FileManager.default.temporaryDirectory)
        let source = "git status --short"
        let client = ProjectClient(location: location, initialSnapshot: snapshot, events: AsyncStream { $0.finish() }) { request in
            switch request {
            case .humanChat(_, .directory):
                return .humanChat(.directory(.init(channels: [
                    .init(id: "general", name: "general", participantIDs: [], allowsAgents: false, lastSequence: 2),
                    .init(id: "dm", name: "Alex", participantIDs: ["host", "alex"], allowsAgents: false, lastSequence: 1)
                ], people: [])))
            case .humanChat(_, .messages(let id, _, _)):
                let messages = id == "dm" ? ["I'll check the release notes."] : [
                    "Here are the **test results**.\n\n| Build | Tests |\n| --- | --- |\n| Debug | Passed |\n| Release | Passed |",
                    "Check the working tree before packaging.\n\n```sh\n\(source)\n```"
                ]
                return .humanChat(.messages(messages.enumerated().map { index, text in
                    .init(id: UUID(), channelID: id, senderID: index == 0 ? "alex" : "host",
                          senderName: index == 0 ? "Alex" : "Owner", text: text, date: .now, sequence: Int64(index + 1))
                }))
            default: throw ConductorError("Unexpected request")
            }
        }
        let project = ProjectWindow(client: client)
        let deadline = ContinuousClock.now + .seconds(3)
        while project.humanChat.loading && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let channel = try XCTUnwrap(project.humanChat.conversation("general"))
        let direct = try XCTUnwrap(project.humanChat.conversation("dm"))
        project.select(.humanChat("general"))
        project.openChatBeside("dm")
        channel.draft.text = "**Ready** to package"
        direct.draft.text = "Thanks, Alex!"
        let studio = Studio()
        try await render(HStack(spacing: 0) {
            Sidebar(studio: studio, project: project).frame(width: 230)
            MainPane(studio: studio, project: project)
        }.frame(width: 1200, height: 670), name: "chat-split", visibleCode: source)
        XCTAssertEqual(channel.messages.count, 2)
        XCTAssertEqual(direct.messages.count, 1)
        XCTAssertEqual(project.unsentDraftCount, 2)
        let review = try XCTUnwrap(project.onRunProjectShell)
        review(source)
        guard case let .localCommand(command) = project.sheet else { return XCTFail("Missing review") }
        XCTAssertEqual(command.source, source)
        XCTAssertEqual(command.directory, location.root.resolvingSymlinksInPath())
        try await render(LocalCommandSheet(project: project, command: command), name: "chat-command")
    }

    private func render<Content: View>(_ content: Content, name: String, visibleCode: String? = nil) async throws {
        let host = NSHostingView(rootView: content.background(Color.canvas))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        for _ in 0..<6 {
            try await Task.sleep(for: .milliseconds(90))
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
        }
        host.layoutSubtreeIfNeeded()
        if let visibleCode {
            func containsCode(_ view: NSView) -> Bool {
                if let text = view as? TranscriptTextView, text.string == visibleCode,
                   text.visibleRect.intersects(text.bounds) { return true }
                return view.subviews.contains(where: containsCode)
            }
            XCTAssertTrue(containsCode(host), "The latest code block must remain visible below the table")
        }
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        if let path = ProcessInfo.processInfo.environment["CONDUCTOR_CAPTURE_DIR"] {
            let directory = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                .write(to: directory.appendingPathComponent(name + ".png"))
        }
    }
}

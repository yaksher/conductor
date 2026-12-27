import AppKit
import XCTest
@testable import ConductorCore
@testable import ConductorKit

@MainActor
final class FileOpeningTests: XCTestCase {
    private enum Event: Equatable {
        case confirm(String, FileOpening.Action), reveal(String), preview(String, String)
        case document(String), launch(String, separate: Bool)
    }

    private var events: [Event] = []
    private var choice = FileOpening.Choice.cancel

    private var opener: FileOpening {
        FileOpening(confirm: { self.events.append(.confirm($0.path, $1)); return self.choice },
                    reveal: { self.events.append(.reveal($0.path)) },
                    preview: { self.events.append(.preview($0.path, $1.path)) },
                    openDocument: { self.events.append(.document($0.path)); return true },
                    launch: { self.events.append(.launch($0.path, separate: $1)) },
                    currentApp: URL(fileURLWithPath: "/Applications/Conductor.app", isDirectory: true),
                    currentID: "local.conductor.desktop")
    }

    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return try XCTUnwrap(ProjectArtifact(selectedFile: folder)?.availableURL)
    }

    private func click(_ markdown: String, root: URL) throws -> ProjectArtifact {
        guard case let .prose(text)? = MarkdownDocument(markdown, dark: false).blocks.first else {
            throw ConductorError("Expected prose")
        }
        let url = try XCTUnwrap(text.attribute(.link, at: 0, effectiveRange: nil) as? URL)
        var clicked: String?
        let view = TranscriptTextView()
        view.onLocalLink = { clicked = $0 }
        view.display(text)
        view.clicked(onLink: url, at: 0)
        return try XCTUnwrap(ProjectArtifact(linkPath: try XCTUnwrap(clicked), relativeTo: root))
    }

    func testSiblingBuildFromNativeMarkdownAndArtifactList() async throws {
        let folder = try temporaryFolder()
        let root = folder.appending(path: "checkout", directoryHint: .isDirectory)
        let location = ProjectLocation(root: root, storage: folder.appending(path: "Library/Application Support/Conductor/Projects/sample"))
        let tree = location.worktrees.appending(path: "wt-9cddf18f-664", directoryHint: .isDirectory)
        let app = tree.appending(path: "dist/Conductor.app", directoryHint: .notDirectory)
        let contents = app.appending(path: "Contents", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist = ["CFBundleIdentifier": "local.conductor.desktop", "CFBundlePackageType": "APPL",
                     "CFBundleExecutable": "Conductor"] as NSDictionary
        try plist.write(to: contents.appending(path: "Info.plist"))
        var state = ProjectState()
        state.workspaces = [Workspace(id: "wt-9cddf18f-664", name: "Preview",
                                      git: .init(path: tree, branch: "preview", base: "main", clonedFiles: 0))]
        let relative = try click("[Build](dist/Conductor.app)", root: tree)
        let absolute = try click("[Build](<\(app.path)>)", root: root)
        let encoded = try click("[Build](\(app.absoluteString))", root: root)
        let message = TranscriptItem(agentID: "main", kind: .assistant, text: "[Build](<\(app.path)>) [again](\(app.absoluteString))")
        let shares = ProjectArtifact.extract(from: message, state: state, location: location)
        XCTAssertEqual(shares.map(\.id), [app.path])
        XCTAssertTrue(events.isEmpty)
        XCTAssertEqual([relative.id, absolute.id, encoded.id], Array(repeating: app.path, count: 3))

        try opener.open(relative, checkout: tree, roots: [tree])
        XCTAssertEqual(events, [.confirm(app.path, .application)])
        events.removeAll()
        choice = .reveal
        try opener.open(absolute, checkout: root, roots: [root, tree])
        XCTAssertEqual(events, [.confirm(app.path, .application), .reveal(app.path)])
        events.removeAll()
        choice = .open
        for artifact in [encoded, try XCTUnwrap(shares.first)] {
            try opener.open(artifact, checkout: root, roots: [root, tree])
            XCTAssertEqual(events, [.confirm(app.path, .application), .launch(app.path, separate: true)])
            events.removeAll()
        }
        var same = opener
        same.currentApp = app
        try same.open(absolute, checkout: root, roots: [root])
        XCTAssertEqual(events, [.confirm(app.path, .application), .launch(app.path, separate: false)])
    }

    func testLocalContextMenuUsesCheckedCallbacks() async throws {
        let view = TranscriptTextView()
        let file = try XCTUnwrap(URL(string: "file:///tmp/Build%20Preview.app"))
        view.display(NSAttributedString(string: "Build", attributes: [.link: file]))
        var actions = [String]()
        view.onLocalLink = { actions.append("open " + $0) }
        view.onRevealLocalLink = { actions.append("reveal " + $0) }
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [],
                                                    timestamp: 0, windowNumber: 0, context: nil,
                                                    eventNumber: 1, clickCount: 1, pressure: 1))
        let menu = try XCTUnwrap(view.delegate?.textView?(view, menu: NSMenu(), for: click, at: 0))
        XCTAssertEqual(menu.items.map(\.title), ["Open Link", "Show in Finder", "Copy Path"])
        menu.performActionForItem(at: 0)
        menu.performActionForItem(at: 1)
        XCTAssertEqual(actions, ["open /tmp/Build Preview.app", "reveal /tmp/Build Preview.app"])
    }

    func testDocumentsOutsideLinksFinderAndOfflineHTML() async throws {
        let folder = try temporaryFolder()
        let tree = folder.appending(path: "Project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        let pdf = try click("[Read](report%20final.pdf)", root: tree)
        let html = try click("[Demo](index.html)", root: tree)
        let outside = try click("[Notes](<\(folder.path)/notes.txt>)", root: tree)
        for file in [pdf, html, outside] { try Data("test".utf8).write(to: file.url) }
        try opener.open(pdf, checkout: tree, roots: [tree])
        try opener.open(pdf, checkout: tree, roots: [tree], revealOnly: true)
        try opener.open(html, checkout: folder, roots: [folder, tree])
        try opener.open(outside, checkout: tree, roots: [tree])
        choice = .open
        try opener.open(outside, checkout: tree, roots: [tree])
        XCTAssertEqual(events, [.document(pdf.id), .reveal(pdf.id), .preview(html.id, tree.path),
                                .confirm(outside.id, .document), .confirm(outside.id, .document), .document(outside.id)])
    }

    func testUnsafeFilesNeverReachLaunchServices() async throws {
        let folder = try temporaryFolder()
        for path in ["../foo.app", "%2e%2e/foo.app", "docs/../foo.pdf"] {
            let url = try XCTUnwrap(URL(string: path))
            XCTAssertNil(ProjectArtifact(linkPath: try XCTUnwrap(ProjectArtifact.linkPath(url)), relativeTo: folder))
        }
        for path in ["file://host/public/file.pdf", "//remote/x",
                     "file:relative.txt", "%2F%2Fserver/a", "javascript:run", "a%00b", "a%5Cb"] {
            XCTAssertNil(TranscriptLink(try XCTUnwrap(URL(string: path))), path)
        }
        XCTAssertNil(ProjectArtifact(linkPath: "dist/file.txt", relativeTo: nil))
        XCTAssertNil(ProjectArtifact(linkPath: ".git/secret.txt", relativeTo: folder))
        choice = .open
        for name in ["tool", "go.command", "shell.sh", "code.py", "file.js", "run.scpt", "fake.pdf"] {
            let item = try XCTUnwrap(ProjectArtifact(linkPath: name, relativeTo: folder))
            try Data("#!/bin/sh".utf8).write(to: item.url)
            if name == "fake.pdf" { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: item.id) }
            try opener.open(item, checkout: folder, roots: [folder])
            XCTAssertEqual(events, [.reveal(item.id)])
            events.removeAll()
        }
        let missing = try click("[Build](gone.app)", root: folder)
        do {
            try opener.open(missing, checkout: folder, roots: [folder])
            XCTFail("Expected a missing-file error")
        } catch { XCTAssertTrue(error.localizedDescription.contains(missing.id)) }
        XCTAssertTrue(events.isEmpty)
        try FileManager.default.createDirectory(at: missing.url, withIntermediateDirectories: true)
        var swapped = opener
        swapped.confirm = { file, _ in
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.createSymbolicLink(at: file, withDestinationURL: folder)
            return .open
        }
        do {
            try swapped.open(missing, checkout: folder, roots: [folder])
            XCTFail("Expected symlink rejection after confirmation")
        } catch { XCTAssertTrue(error.localizedDescription.contains(missing.id)) }
        XCTAssertTrue(events.isEmpty)
    }
}

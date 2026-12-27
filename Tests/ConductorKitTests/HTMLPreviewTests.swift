import AppKit
import Darwin
import SwiftUI
import WebKit
import XCTest
@testable import ConductorKit

final class HTMLPreviewTests: XCTestCase {
    private struct Demo {
        let root: URL
        let folder: URL
        let file: URL

        var files: PreviewFiles { get throws { try PreviewFiles(file: file, root: root) } }

        func write(_ path: String, _ contents: String) throws {
            let url = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: url)
        }
    }

    private func makeDemo(_ html: String = "<p>hello</p>") throws -> Demo {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: temp) }
        let root = temp.appendingPathComponent("Project")
        let folder = root.appendingPathComponent("Feature demo")
        let demo = Demo(root: root, folder: folder, file: folder.appendingPathComponent("Preview.HTM"))
        try demo.write("Preview.HTM", html)
        return demo
    }

    func testOnlyEntryAndLocalStaticFiles() throws {
        let demo = try makeDemo()
        try demo.write("assets/Red fox.js", "window.valid = true")
        try demo.write("assets/theme.css", "p { color: red }")
        let files = try demo.files
        let entry = try files.read(PreviewFiles.entry)
        XCTAssertEqual(entry.mime, "text/html")
        XCTAssertEqual(entry.data, Data("<p>hello</p>".utf8))
        XCTAssertTrue(PreviewFiles.isDocument(URL(string: "conductor-preview://demo/index.html#features")))
        XCTAssertFalse(PreviewFiles.isDocument(URL(string: "conductor-preview://demo/index.html?other=page")))
        let js = try files.read(XCTUnwrap(URL(string: "conductor-preview://demo/assets/Red%20fox.js?v=7")))
        XCTAssertEqual(js.mime, "text/javascript")
        XCTAssertEqual(js.data, Data("window.valid = true".utf8))
        XCTAssertEqual(try files.read(XCTUnwrap(URL(string: "conductor-preview://demo/assets/theme.css"))).mime, "text/css")
    }

    func testDocumentBoundaryAndFileTypes() throws {
        let demo = try makeDemo()
        let sibling = demo.root.deletingLastPathComponent().appendingPathComponent("Project-elsewhere/test.html")
        for url in [
            sibling,
            demo.root.appendingPathComponent(".git/index.html"),
            demo.root.appendingPathComponent(".secrets.html"),
            demo.root.appendingPathComponent("../project.html"),
            demo.root.appendingPathComponent("demo.pdf"),
            try XCTUnwrap(URL(string: "file://remote-host/index.html")),
            try XCTUnwrap(URL(string: "https://example.invalid/index.html"))
        ] {
            XCTAssertThrowsError(try PreviewFiles(file: url, root: demo.root), "\(url)")
        }
        XCTAssertThrowsError(try PreviewFiles(file: demo.file, root: URL(fileURLWithPath: "/")))
    }

    func testAssetsMustStayInsideDemoFolder() throws {
        let demo = try makeDemo()
        try demo.write("../outside.js", "private")
        try demo.write(".private.js", "private")
        try demo.write(".hidden/script.js", "private")
        try demo.write("ok.js", "script")
        try demo.write("other.html", "private")
        try demo.write("notes.txt", "private")
        try demo.write("config.json", "private")
        let files = try demo.files
        for address in [
            "https://demo/ok.js", "file:///ok.js", "conductor-preview://spoof/ok.js",
            "conductor-preview://me@demo/ok.js", "conductor-preview://demo:8000/ok.js",
            "conductor-preview://demo/.private.js", "conductor-preview://demo/%2ehidden/script.js",
            "conductor-preview://demo/../outside.js", "conductor-preview://demo/%2E%2E/outside.js",
            "conductor-preview://demo/..%2foutside.js", "conductor-preview://demo/..%5coutside.js",
            "conductor-preview://demo/ok.js%00x.js", "conductor-preview://demo/other.html",
            "conductor-preview://demo/notes.txt", "conductor-preview://demo/config.json"
        ] {
            XCTAssertThrowsError(try files.read(XCTUnwrap(URL(string: address))), address)
        }
    }

    func testSymbolicAndHardLinksCannotEscapeIncludingAfterOpening() throws {
        let demo = try makeDemo()
        let manager = FileManager.default
        let files = try demo.files
        let outside = demo.root.appendingPathComponent("outside.js")
        try demo.write("../outside.js", "secret")
        try manager.createSymbolicLink(at: demo.folder.appendingPathComponent("sym.js"), withDestinationURL: outside)
        try manager.linkItem(at: outside, to: demo.folder.appendingPathComponent("hard.js"))
        try manager.createSymbolicLink(at: demo.folder.appendingPathComponent("a"), withDestinationURL: demo.root)
        for path in ["sym.js", "hard.js", "a/outside.js"] {
            let url = try XCTUnwrap(URL(string: "conductor-preview://demo/\(path)"))
            XCTAssertThrowsError(try files.read(url), path)
        }
        try manager.removeItem(at: demo.file)
        try manager.createSymbolicLink(at: demo.file, withDestinationURL: outside)
        XCTAssertThrowsError(try files.read(PreviewFiles.entry))
    }

    func testWorktreeReplacedByLinkCannotRetargetAnExistingOrNewPreview() throws {
        let demo = try makeDemo()
        let files = try demo.files
        let manager = FileManager.default
        let renamed = demo.root.deletingLastPathComponent().appendingPathComponent("Renamed")
        try manager.moveItem(at: demo.root, to: renamed)
        try manager.createSymbolicLink(at: demo.root, withDestinationURL: renamed)
        XCTAssertThrowsError(try files.read(PreviewFiles.entry))
        XCTAssertThrowsError(try demo.files.read(PreviewFiles.entry))
    }

    func testRejectsPipesDirectoriesAndOversizeDocuments() throws {
        let demo = try makeDemo()
        let files = try demo.files
        try FileManager.default.createDirectory(at: demo.folder.appendingPathComponent("directory.js"), withIntermediateDirectories: false)
        let fifo = demo.folder.appendingPathComponent("fifo.js")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        for name in ["directory.js", "fifo.js"] {
            let url = try XCTUnwrap(URL(string: "conductor-preview://demo/\(name)"))
            XCTAssertThrowsError(try files.read(url))
        }
        let handle = try FileHandle(forWritingTo: demo.file)
        try handle.truncate(atOffset: 16 * 1024 * 1024 + 1)
        try handle.close()
        XCTAssertThrowsError(try files.read(PreviewFiles.entry)) { error in
            XCTAssertEqual(error as? PreviewFiles.Failure, .tooLarge)
        }
    }

    @MainActor
    func testSheetHasAUsableDefaultSize() throws {
        _ = NSApplication.shared
        let demo = try makeDemo()
        let view = NSHostingView(rootView: HTMLPreview(file: demo.file, root: demo.root))
        let size = view.fittingSize
        XCTAssertGreaterThanOrEqual(size.width, 600)
        XCTAssertGreaterThanOrEqual(size.height, 420)
        XCTAssertLessThanOrEqual(size.width, 960)
        XCTAssertLessThanOrEqual(size.height, 680)
    }

    @MainActor
    func testWebKitShowsErrorWhenFileDisappears() async throws {
        _ = NSApplication.shared
        let demo = try makeDemo()
        try FileManager.default.removeItem(at: demo.file)
        let failed = expectation(description: "Preview reports a missing file")
        var reported = false
        let session = PreviewSession(file: demo.file, root: demo.root) { error in
            guard !reported else { return }
            reported = true
            XCTAssertEqual(error, PreviewFiles.Failure.unreadable.localizedDescription)
            failed.fulfill()
        }
        let view = session.makeWebView()
        defer { session.close(view) }
        await fulfillment(of: [failed], timeout: 15)
    }

    @MainActor
    func testWebKitExecutesLocalScriptsAndBlocksRemoteResources() async throws {
        _ = NSApplication.shared
        let demo = try makeDemo("""
        <!doctype html><html><head>
        <link rel="stylesheet" href="style.css">
        <script src="code/counter.js"></script>
        <script type="module" src="code/module.mjs"></script>
        <script>
        window.blocked = [];
        document.addEventListener('securitypolicyviolation', e => blocked.push(e.violatedDirective));
        fetch("http://127.0.0.1:0/unreachable").catch(() => {});
        </script></head><body>
        <button onclick="increment()">0</button>
        <img id="local" src="images/icon.svg">
        <img id="remote" src="http://127.0.0.1:0/unreachable">
        </body></html>
        """)
        try demo.write("style.css", "button { color: rgb(1, 23, 45) }")
        try demo.write("code/counter.js", "function increment() { document.querySelector('button').textContent = '1' }")
        try demo.write("code/module.mjs", "import { value } from './value.js'; window.loadedModule = value")
        try demo.write("code/value.js", "export const value = 'module'")
        try demo.write("images/icon.svg", """
        <svg xmlns="http://www.w3.org/2000/svg" width="5" height="6"><rect width="5" height="6"/></svg>
        """)
        let finished = expectation(description: "WebKit loads the isolated preview")
        var reported = false
        var startupError: String?
        let session = PreviewSession(file: demo.file, root: demo.root) { error in
            guard !reported else { return }
            reported = true
            startupError = error
            finished.fulfill()
        }
        let view = session.makeWebView()
        defer { session.close(view) }
        XCTAssertFalse(view.configuration.websiteDataStore.isPersistent)
        XCTAssertFalse(view.configuration.preferences.javaScriptCanOpenWindowsAutomatically)
        await fulfillment(of: [finished], timeout: 15)
        if let startupError { return XCTFail(startupError) }
        let values = try await view.callAsyncJavaScript("""
            if (document.readyState !== "complete") await new Promise((resolve, reject) => {
                window.addEventListener('load', resolve, {once: true});
                setTimeout(() => reject("Document did not finish loading"), 5000);
            });
            document.querySelector('button').click();
            return [document.querySelector('button').textContent,
             getComputedStyle(document.querySelector('button')).color,
             document.querySelector('#local').naturalWidth.toString(),
             document.querySelector('#remote').naturalWidth.toString(),
             typeof window.RTCPeerConnection,
             String(window.open('about:blank') === null),
             String(window.loadedModule),
             ...window.blocked];
        """, arguments: [:], in: nil, contentWorld: .page) as? [String]
        XCTAssertEqual(values.map { Array($0.prefix(7)) }, ["1", "rgb(1, 23, 45)", "5", "0", "undefined", "true", "module"])
        XCTAssertTrue(values?.contains("connect-src") == true, "\(values ?? [])")
        XCTAssertTrue(values?.contains("img-src") == true, "\(values ?? [])")
        XCTAssertEqual(view.url, PreviewFiles.entry)
    }
}

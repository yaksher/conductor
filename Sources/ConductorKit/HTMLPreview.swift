import AppKit
import Darwin
import SwiftUI
import WebKit

/// A local, interactive HTML document. The root is the containing project's worktree.
public struct HTMLPreview: View {
    private let file: URL
    private let root: URL
    @Environment(\.dismiss) private var dismiss
    @State private var revision = 0
    @State private var error: String?
    @State private var loading = true

    public init(file: URL, root: URL) {
        self.file = file
        self.root = root
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Image(systemName: "doc.richtext").foregroundStyle(.secondary)
                Text(file.lastPathComponent).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Spacer()
                Label("Local only", systemImage: "lock")
                    .labelStyle(.titleAndIcon)
                    .font(.callout).foregroundStyle(.secondary)
                    .help("Only local scripts, styles, fonts and images in the demo folder can load.")
                Divider().frame(height: 16)
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([file])
                } label: {
                    Label("Show in Finder", systemImage: "folder")
                }
                .disabled(loading || error != nil)
                .help("Show in Finder")
                Button(action: reload) {
                    Label("Reload", systemImage: "arrow.clockwise")
                }
                .keyboardShortcut("r", modifiers: .command)
                .help("Reload preview (⌘R)")
                Button {
                    dismiss()
                } label: {
                    Label("Close", systemImage: "xmark")
                }
                .keyboardShortcut(.cancelAction)
                .help("Close preview (Esc)")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .padding(.horizontal, 16)
            .frame(height: 44)
            Divider()
            ZStack {
                if let error {
                    ContentUnavailableView {
                        Label("Can’t open preview", systemImage: "doc.badge.ellipsis")
                    } description: {
                        Text(error)
                    } actions: {
                        Button("Try again", action: reload)
                    }
                } else {
                    PreviewBrowser(file: file, root: root) { failure in
                        loading = false
                        error = failure
                    }
                    .id(revision)
                    if loading { ProgressView().controlSize(.small) }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 600, idealWidth: 960, minHeight: 420, idealHeight: 680)
        .onChange(of: file) { reload() }
        .onChange(of: root) { reload() }
    }

    private func reload() {
        loading = true
        error = nil
        revision += 1
    }
}

/// Never grant a web process file:// access. Serve just one document and a limited
/// set of static assets, with the directory containing the document as URL root.
struct PreviewFiles: Sendable {
    enum Failure: LocalizedError {
        case outsideProject, unreadable, tooLarge, unsupported, rules

        var errorDescription: String? {
            switch self {
            case .outsideProject: return "Choose an HTML file inside this worktree, outside hidden folders."
            case .unreadable: return "Use a regular file in the demo folder. Symbolic links and hard links are disabled."
            case .tooLarge: return "This preview supports files up to 16 MB each."
            case .unsupported: return "Choose a .html or .htm file to preview."
            case .rules: return "WebKit couldn’t install the rules that keep this preview offline."
            }
        }
    }

    static let scheme = "conductor-preview"
    static let entry = URL(string: "conductor-preview://demo/index.html")!
    private static let mimeTypes = [
        "css": "text/css", "js": "text/javascript", "mjs": "text/javascript",
        "jpg": "image/jpeg", "jpeg": "image/jpeg", "png": "image/png", "gif": "image/gif",
        "svg": "image/svg+xml", "webp": "image/webp", "ico": "image/x-icon", "avif": "image/avif",
        "woff": "font/woff", "woff2": "font/woff2", "ttf": "font/ttf", "otf": "font/otf"
    ]
    private let document: URL

    init(file: URL, root: URL) throws {
        let base = try Self.localPath(root)
        let file = try Self.localPath(file)
        let parts = file.pathComponents.dropFirst(base.pathComponents.count)
        guard file.pathComponents.starts(with: base.pathComponents), !parts.isEmpty, parts.allSatisfy(Self.safe) else {
            throw Failure.outsideProject
        }
        guard ["html", "htm"].contains(file.pathExtension.lowercased()) else { throw Failure.unsupported }
        document = file
    }

    private static func localPath(_ url: URL) throws -> URL {
        let parts = url.pathComponents
        guard url.isFileURL, url.host()?.isEmpty != false, parts.count > 1,
              !parts.contains(".."), !url.path.utf8.contains(0) else { throw Failure.outsideProject }
        // Darwin aliases. Foundation may shorten /private/var to /var even
        // after resolving symlinks, which conflicts with O_NOFOLLOW_ANY.
        if ["tmp", "var", "etc"].contains(parts[1]) {
            return URL(fileURLWithPath: "/private" + url.path, isDirectory: url.hasDirectoryPath)
        }
        return url
    }

    private static func safe(_ component: String) -> Bool {
        !component.isEmpty && !component.hasPrefix(".") &&
        component.rangeOfCharacter(from: CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/\\:"))) == nil
    }

    static func isDocument(_ url: URL?) -> Bool {
        guard let url, var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        components.fragment = nil
        return components.url == entry
    }

    private func resource(_ url: URL) throws -> (file: URL, mime: String) {
        if Self.isDocument(url) { return (document, "text/html") }
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == Self.scheme, parts.host == "demo", parts.user == nil, parts.password == nil,
              parts.port == nil, parts.percentEncodedPath.hasPrefix("/"),
              let mime = Self.mimeTypes[url.pathExtension.lowercased()] else { throw Failure.unsupported }
        var file = document.deletingLastPathComponent()
        for raw in parts.percentEncodedPath.dropFirst().split(separator: "/", omittingEmptySubsequences: false) {
            guard let component = raw.removingPercentEncoding, Self.safe(component) else { throw Failure.unreadable }
            file.appendPathComponent(component, isDirectory: false)
        }
        return (file, mime)
    }

    func read(_ url: URL) throws -> (data: Data, mime: String) {
        let resource = try resource(url)
        // Enforce the link policy in the same syscall that opens the file. A worker
        // might replace files or whole directories while the preview is loading.
        let fd = open(resource.file.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.unreadable }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            throw Failure.unreadable
        }
        guard (0...16 * 1024 * 1024).contains(info.st_size) else { throw Failure.tooLarge }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let data = try handle.read(upToCount: Int(info.st_size) + 1) ?? Data()
        guard data.count == info.st_size else { throw Failure.unreadable }
        return (data, resource.mime)
    }
}

private struct PreviewBrowser: NSViewRepresentable {
    let file: URL
    let root: URL
    let completion: (String?) -> Void

    func makeCoordinator() -> PreviewSession {
        PreviewSession(file: file, root: root, completion: completion)
    }

    func makeNSView(context: Context) -> WKWebView { context.coordinator.makeWebView() }
    func updateNSView(_ nsView: WKWebView, context: Context) {}

    static func dismantleNSView(_ nsView: WKWebView, coordinator: PreviewSession) {
        coordinator.close(nsView)
    }
}

/// Keep filesystem access off the UI thread. Serialize reads to bound the number
/// of open files even if a page contains thousands of image references.
private actor PreviewReader {
    private let files: Result<PreviewFiles, Error>

    init(file: URL, root: URL) {
        files = Result { try PreviewFiles(file: file, root: root) }
    }

    func resource(at url: URL) throws -> (data: Data, mime: String) {
        try Task.checkCancellation()
        return try files.get().read(url)
    }
}

/// A demo has no reason to upload dropped files or offer Safari's contextual
/// link, share and download actions. Text selection and ⌘C are still native.
private final class PreviewWebView: WKWebView {
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { [] }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool { false }

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        menu.removeAllItems()
    }
}

@MainActor
final class PreviewSession: NSObject, WKURLSchemeHandler, WKNavigationDelegate, WKUIDelegate {
    // Install before the first navigation. Only this view's own resource scheme
    // and in-memory images and fonts can pass both this list and the CSP.
    private static let rules = #"""
    [
      {"trigger":{"url-filter":".*"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^conductor-preview://demo/"},"action":{"type":"ignore-previous-rules"}},
      {"trigger":{"url-filter":"^data:"},"action":{"type":"ignore-previous-rules"}},
      {"trigger":{"url-filter":"^blob:"},"action":{"type":"ignore-previous-rules"}}
    ]
    """#
    private static let policy = [
        "default-src 'none'", "base-uri 'none'", "object-src 'none'", "form-action 'none'",
        "script-src 'unsafe-inline' conductor-preview:", "style-src 'unsafe-inline' conductor-preview:",
        "img-src conductor-preview: data: blob:", "font-src conductor-preview: data:",
        "frame-src 'none'", "frame-ancestors 'none'", "connect-src 'none'", "worker-src 'none'",
        "sandbox allow-scripts"
    ].joined(separator: "; ")

    private let reader: PreviewReader
    private let completion: (String?) -> Void
    private var closed = false
    private var loads: [ObjectIdentifier: Task<Void, Never>] = [:]

    init(file: URL, root: URL, completion: @escaping (String?) -> Void) {
        self.reader = PreviewReader(file: file, root: root)
        self.completion = completion
    }

    func makeWebView() -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.allowsAirPlayForMediaPlayback = false
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.setURLSchemeHandler(self, forURLScheme: PreviewFiles.scheme)
        // CSP's connect-src doesn't cover peer-to-peer connections.
        config.userContentController.addUserScript(WKUserScript(source: """
            for (const key of ['RTCPeerConnection', 'webkitRTCPeerConnection']) {
                Object.defineProperty(window, key, {value: undefined, configurable: false, writable: false});
            }
            """, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        let view = PreviewWebView(frame: .zero, configuration: config)
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsLinkPreview = false
        view.allowsMagnification = true
        guard let store = WKContentRuleListStore.default() else {
            Task { @MainActor [weak self] in
                guard let self, !self.closed else { return }
                self.completion(PreviewFiles.Failure.rules.localizedDescription)
            }
            return view
        }
        store.compileContentRuleList(
            forIdentifier: "ConductorOfflinePreview", encodedContentRuleList: Self.rules
        ) { [weak self, weak view] list, _ in
            guard let self, !self.closed, let view else { return }
            guard let list else {
                self.completion(PreviewFiles.Failure.rules.localizedDescription)
                return
            }
            view.configuration.userContentController.add(list)
            view.load(URLRequest(url: PreviewFiles.entry))
        }
        return view
    }

    func close(_ view: WKWebView) {
        closed = true
        view.navigationDelegate = nil
        view.uiDelegate = nil
        view.stopLoading()
        for task in loads.values { task.cancel() }
        loads.removeAll()
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard !closed, let url = urlSchemeTask.request.url, urlSchemeTask.request.httpMethod == "GET" else {
            urlSchemeTask.didFailWithError(URLError(.unsupportedURL))
            return
        }
        let key = ObjectIdentifier(urlSchemeTask)
        loads[key] = Task { [weak self, reader] in
            do {
                let (data, mime) = try await reader.resource(at: url)
                let headers = [
                    "Content-Type": mime == "text/html" ? "text/html; charset=utf-8" : mime,
                    "Content-Length": String(data.count),
                    "Content-Security-Policy": Self.policy,
                    "Access-Control-Allow-Origin": "null",
                    "X-Content-Type-Options": "nosniff",
                    "X-DNS-Prefetch-Control": "off",
                    "Cache-Control": "no-store",
                    "Referrer-Policy": "no-referrer"
                ]
                guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)
                else { throw PreviewFiles.Failure.unreadable }
                guard let self, self.loads.removeValue(forKey: key) != nil else { return }
                urlSchemeTask.didReceive(response)
                urlSchemeTask.didReceive(data)
                urlSchemeTask.didFinish()
            } catch {
                guard let self, self.loads.removeValue(forKey: key) != nil else { return }
                // Report one error through the navigation delegate, preserving
                // the localized file error across the WebKit process boundary.
                urlSchemeTask.didFailWithError(NSError(domain: "Conductor.Preview", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: error.localizedDescription]))
            }
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        loads.removeValue(forKey: ObjectIdentifier(urlSchemeTask))?.cancel()
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard action.targetFrame?.isMainFrame == true, !action.shouldPerformDownload,
              action.request.httpMethod == "GET", PreviewFiles.isDocument(action.request.url) else { return .cancel }
        return .allow
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        response.isForMainFrame && response.canShowMIMEType && PreviewFiles.isDocument(response.response.url)
            ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        completion(nil)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        completion(error.localizedDescription)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard (error as? URLError)?.code != .cancelled else { return }
        completion(error.localizedDescription)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        completion("The demo stopped unexpectedly. Reload it to try again.")
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo) async -> [URL]? { nil }

    func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
                 initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision { .deny }
}

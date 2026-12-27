import AppKit
import ConductorCore

/// Only called in response to a click. Indexing, pinning, and rendering a link
/// must never prompt, launch an application or send a URL to Launch Services.
@MainActor
struct FileOpening {
    enum Choice { case cancel, reveal, open }
    enum Action { case application, document, reveal }

    var confirm: (URL, Action) -> Choice
    var reveal: (URL) -> Void
    var preview: (URL, URL) -> Void
    var openDocument: (URL) -> Bool
    var launch: (URL, Bool) -> Void
    var currentApp: URL = Bundle.main.bundleURL
    var currentID: String? = Bundle.main.bundleIdentifier

    func open(_ artifact: ProjectArtifact, checkout: URL, roots: [URL], revealOnly: Bool = false) throws {
        let unavailable = ConductorError("This file is missing or unavailable.\n" + artifact.id)
        guard let file = artifact.availableURL else { throw unavailable }
        if revealOnly { return reveal(file) }

        if let root = artifact.htmlRoot(in: roots), let base = ProjectArtifact(selectedFile: root)?.url {
            // Use the checkout's spelling (e.g. /var instead of /private/var)
            // for display. PreviewFiles checks the canonical path again on read.
            let relative = file.pathComponents.dropFirst(base.pathComponents.count).joined(separator: "/")
            return preview(root.appendingPathComponent(relative, isDirectory: false), root)
        }

        let action: Action
        if artifact.kind == .app { action = .application }
        else if artifact.documentURL != nil { action = .document }
        else { action = .reveal }
        if action == .application || !artifact.isInside(checkout) {
            // Even a Finder reveal for an outside link should name the actual
            // destination. A transcript's link label can be arbitrary.
            let choice = confirm(file, action)
            guard choice != .cancel else { return }
            guard artifact.availableURL == file else { throw unavailable }
            if choice == .reveal { return reveal(file) }
        }
        switch action {
        case .application:
            // Launch Services can otherwise focus the running Conductor when
            // the user chose a different build with the same bundle identifier.
            let separate = currentID != nil && Bundle(url: file)?.bundleIdentifier == currentID
                && currentApp.path != file.path
            launch(file, separate)
        case .document:
            guard artifact.documentURL == file else { throw unavailable }
            guard openDocument(file) else {
                throw ConductorError("macOS couldn’t open this file with its default app.\n" + file.path)
            }
        case .reveal:
            reveal(file)
        }
    }

    static func workspace(for project: ProjectWindow) -> Self {
        Self(confirm: { file, action in
            let app = action == .application
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = app ? "Open this application?" : "Follow a link outside this checkout?"
            let message = app
                ? "Only open apps you trust. A different build of Conductor will open separately."
                : "Check the path before continuing."
            alert.informativeText = message + "\n\n" + file.path
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Show in Finder")
            if action != .reveal { alert.addButton(withTitle: app ? "Open App" : "Open File") }
            switch alert.runModal() {
            case .alertSecondButtonReturn: return .reveal
            case .alertThirdButtonReturn: return .open
            default: return .cancel
            }
        }, reveal: { NSWorkspace.shared.activateFileViewerSelecting([$0]) },
        preview: { project.sheet = .preview($0, root: $1) }, openDocument: { NSWorkspace.shared.open($0) },
        launch: { file, separate in
            let config = NSWorkspace.OpenConfiguration()
            config.createsNewApplicationInstance = separate
            NSWorkspace.shared.openApplication(at: file, configuration: config) { running, error in
                Task { @MainActor in
                    if let error {
                        project.error = error.localizedDescription + "\n" + file.path
                    } else if let actual = running?.bundleURL, actual.path != file.path {
                        project.error = "macOS selected a different app at \(actual.path).\nRequested \(file.path)"
                    }
                }
            }
        })
    }
}

extension ProjectWindow {
    func follow(_ path: String, from row: TranscriptItem, revealOnly: Bool = false) {
        let root = ProjectArtifact.checkout(for: row, state: state, location: location)
        guard let file = ProjectArtifact(linkPath: path, relativeTo: root) else {
            error = "This link is unsafe or its checkout is no longer available."
            return
        }
        openFile(file, revealOnly: revealOnly)
    }

    private var checkoutRoots: [URL] { [location.root] + state.workspaces.map(\.git.path) }

    func canPreviewHTML(_ artifact: ProjectArtifact) -> Bool {
        artifact.htmlRoot(in: checkoutRoots) != nil
    }

    func openFile(_ file: ProjectArtifact, revealOnly: Bool = false) {
        do {
            try FileOpening.workspace(for: self).open(file, checkout: directory, roots: checkoutRoots, revealOnly: revealOnly)
        } catch { self.error = error.localizedDescription }
    }
}

extension ProjectArtifact {
    fileprivate func htmlRoot(in roots: [URL]) -> URL? {
        guard ["htm", "html"].contains(url.pathExtension.lowercased()) else { return nil }
        // A checkout may be nested inside the main project. Keep the offline
        // viewer scoped to the most specific matching checkout.
        return roots.filter { (try? PreviewFiles(file: url, root: $0)) != nil }
            .max { $0.pathComponents.count < $1.pathComponents.count }
    }

    var openLabel: String {
        if kind == .app { return "Open App…" }
        if isDocument { return "Open in Default App" }
        return "Show in Finder"
    }
}

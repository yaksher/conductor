import Darwin
import Foundation

/// An explicit file share. Keep just its path and attribution, never the message
/// body or file bytes. A rebuild at the same path is still the same pin.
public struct ProjectArtifact: Identifiable, Hashable, Codable, Sendable {
    public enum Kind: String, Codable, Sendable { case image, video, audio, pdf, app, folder, file }

    public let url: URL
    public var id: String { url.path }
    public var name: String { url.lastPathComponent }
    public let timestamp: Date
    public let agentID: String?
    public let senderID: String?
    public let senderName: String?
    public let messageID: String?
    public let sequence: Int64
    public let sourceIsForUser: Bool?

    public var kind: Kind {
        if url.pathExtension.lowercased() == "app" { return .app }
        if url.hasDirectoryPath { return .folder }
        switch url.pathExtension.lowercased() {
        case "png", "jpg", "jpeg", "gif", "heic", "heif", "webp", "tif", "tiff", "avif", "bmp": return .image
        case "mov", "mp4", "m4v", "webm", "mkv", "avi": return .video
        case "mp3", "wav", "aac", "aiff", "m4a", "flac", "ogg", "caf": return .audio
        case "pdf": return .pdf
        default: return .file
        }
    }

    /// Only for a file explicitly chosen or attached by the user.
    public init?(selectedFile: URL) {
        guard let local = Self.local(selectedFile) else { return nil }
        self.init(url: local, row: nil, senderID: nil, senderName: nil)
    }

    private init(url: URL, row: TranscriptItem?, senderID: String?, senderName: String?) {
        self.url = url
        self.timestamp = row?.timestamp ?? Date()
        self.agentID = row?.agentID
        self.senderID = senderID
        self.senderName = senderName
        self.messageID = row?.id
        self.sequence = row?.sequence ?? 0
        sourceIsForUser = row?.isForUser
    }

    /// Recheck on use, including after a pin is restored or a build replaced.
    /// Never follow symlinks in *any* component, read devices, or accept a
    /// hard-linked regular file. O_EVTONLY doesn't open a FIFO for reading.
    public var availableURL: URL? {
        // Return a fresh URL so Foundation doesn't reuse cached size or
        // resource metadata for the file that used to occupy this path.
        withFile(flags: O_EVTONLY) { file, _, _ in file }
    }

    /// Restrict Launch Services to known document formats. Other attachments,
    /// including executable files and installers, can still be shown in Finder.
    public var isDocument: Bool {
        switch kind {
        case .app, .folder: return false
        case .file:
            let ext = url.pathExtension.lowercased()
            return Self.documents.contains(ext) && !["html", "htm", "dmg", "pkg"].contains(ext)
        default: return true
        }
    }

    public var documentURL: URL? {
        guard isDocument else { return nil }
        return withFile(flags: O_EVTONLY) { file, _, info in
            guard info.st_mode & 0o111 == 0,
                  (try? file.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile) == false else { return nil }
            return file
        }
    }

    /// Automatic thumbnails must read from the descriptor we checked. A
    /// concurrent build could replace the path between validation and decode.
    public func imageData(maxBytes: Int) -> Data? {
        guard kind == .image else { return nil }
        return withFile(flags: O_RDONLY | O_NONBLOCK | O_NOCTTY) { _, fd, info in
            guard info.st_size > 0, info.st_size <= maxBytes else { return nil }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            return try? handle.read(upToCount: Int(info.st_size))
        }
    }

    private func withFile<T>(flags: Int32, _ read: (URL, Int32, stat) -> T?) -> T? {
        guard let file = Self.local(url), file == url else { return nil }
        let fd = open(file.path, flags | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        var volume = statfs()
        guard fstat(fd, &info) == 0, fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0
        else { return nil }
        switch info.st_mode & S_IFMT {
        case S_IFREG: guard info.st_nlink == 1, !file.hasDirectoryPath, kind != .app else { return nil }
        case S_IFDIR: guard kind == .app || kind == .folder else { return nil }
        default: return nil
        }
        return read(file, fd, info)
    }

    /// Normalize Darwin aliases lexically before checking containment. Do not
    /// stat an untrusted destination just to construct its URL or learn its type.
    private static func local(_ input: URL) -> URL? {
        guard input.isFileURL, input.host()?.isEmpty != false, input.user == nil, input.password == nil,
              input.port == nil, input.query == nil, input.fragment == nil else { return nil }
        let path = input.path
        guard path.hasPrefix("/"), !path.hasPrefix("//"), path.utf8.count <= 4096,
              path.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        var parts = path.split(separator: "/").filter { $0 != "." }
        guard let first = parts.first, !parts.contains("..") else { return nil }
        if ["tmp", "var", "etc"].contains(first) { parts.insert("private", at: 0) }
        return URL(fileURLWithPath: "/" + parts.joined(separator: "/"), isDirectory: input.hasDirectoryPath)
    }

    private static let documents: Set<String> = [
        "html", "htm", "svg", "psd", "ai", "sketch", "fig", "blend", "usdz", "stl",
        "doc", "docx", "odt", "pages", "rtf", "md", "txt", "epub", "ppt", "pptx", "key",
        "xls", "xlsx", "numbers", "csv", "tsv", "ods", "odp", "zip", "tar", "gz", "dmg", "pkg"
    ]

    private static var generatedImages: URL {
        let home = ProcessInfo.processInfo.environment["CODEX_HOME"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? URL.homeDirectory.appending(path: ".codex", directoryHint: .isDirectory)
        return home.appending(path: "generated_images", directoryHint: .isDirectory)
    }

    private static func inside(_ file: URL, root: URL) -> Bool {
        guard let root = local(root), file.path.hasPrefix(root.path + "/") else { return false }
        return file.pathComponents.dropFirst(root.pathComponents.count).allSatisfy {
            !$0.hasPrefix(".") && !$0.contains(":") && !$0.contains("\\")
        }
    }

    public static func linkPath(_ link: URL) -> String? {
        guard let parts = URLComponents(url: link, resolvingAgainstBaseURL: false),
              (parts.scheme == nil && parts.host == nil) || (link.isFileURL && parts.path.hasPrefix("/")),
              parts.host?.isEmpty != false || (link.isFileURL && parts.host?.lowercased() == "localhost"),
              parts.user == nil, parts.password == nil, parts.port == nil,
              validLinkPath(parts.path) else { return nil }
        return parts.path
    }

    private static func validLinkPath(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("//") && !path.hasPrefix("~") &&
        !path.contains("\\") && !path.contains(":") && path.rangeOfCharacter(from: .controlCharacters) == nil
    }

    /// The renderer already decoded the Markdown URL. Never decode a second
    /// time or use the process working directory as a missing sender's root.
    public init?(linkPath path: String, relativeTo root: URL?) {
        // Reject traversal here so the click can report an unsafe path instead
        // of leaving the user with a silently inert link.
        guard Self.validLinkPath(path), !path.split(separator: "/").contains("..") else { return nil }
        let target: URL
        if path.hasPrefix("/") {
            target = URL(fileURLWithPath: path, isDirectory: path.hasSuffix("/"))
        } else {
            guard let root else { return nil }
            target = root.appendingPathComponent(path, isDirectory: path.hasSuffix("/"))
        }
        guard let file = Self.local(target) else { return nil }
        if root.map({ Self.inside(file, root: $0) }) != true {
            guard path.hasPrefix("/"), !file.pathComponents.contains(where: { $0.hasPrefix(".") }) else { return nil }
        }
        self.init(url: file, row: nil, senderID: nil, senderName: nil)
    }

    public func isInside(_ root: URL) -> Bool { Self.inside(url, root: root) }

    public static func checkout(for row: TranscriptItem, state: ProjectState, location: ProjectLocation) -> URL? {
        if let workspace = row.author?.workspace {
            return workspace == "root" ? location.root : state.workspaces.first { $0.id == workspace }?.git.path
        }
        let source = state.agents[row.linkedAgent ?? row.author?.id ?? row.agentID]
        if let workspace = source?.workspaceID {
            return state.workspaces.first { $0.id == workspace }?.git.path
        }
        // Removing a workspace clears its agents' workspace IDs.
        if source?.retired == true && source?.role == .worker { return nil }
        return location.root
    }

    public static func extract(from row: TranscriptItem, state: ProjectState, location: ProjectLocation) -> [Self] {
        guard !row.streaming, !row.failed else { return [] }
        switch row.kind {
        case .user, .assistant, .update, .direct, .report, .result, .assignment: break
        default: return []
        }
        let parseMarkdown = row.text.utf8.count <= 128 * 1024 && row.text.utf8.contains(UInt8(ascii: "["))
        guard !row.files.isEmpty || parseMarkdown else { return [] }
        let user = row.kind == .user || row.author?.role == "user"
        let source = state.agents[row.linkedAgent ?? row.author?.id ?? row.agentID]
        let senderID = user ? "user" : row.author?.id ?? source?.id ?? row.agentID
        let senderName = user ? "You" : row.author?.name ?? source?.name
        let workspaces = state.workspaces.map(\.git.path)
        let root = checkout(for: row, state: state, location: location)

        var seen = Set<String>()
        var artifacts = [Self]()
        func add(_ url: URL, attachment: Bool) {
            guard artifacts.count < 64, seen.insert(url.path).inserted else { return }
            let artifact = Self(url: url, row: row, senderID: senderID, senderName: senderName)
            if !(attachment && row.kind == .user) {
                guard artifact.kind != .folder,
                      artifact.kind != .file || documents.contains(url.pathExtension.lowercased()) else { return }
                let generated = attachment && row.kind == .update && artifact.kind == .image
                    && inside(url, root: generatedImages)
                guard generated || inside(url, root: location.root) || workspaces.contains(where: { inside(url, root: $0) })
                else { return }
            }
            artifacts.append(artifact)
        }

        for file in row.files.prefix(64) {
            if let local = local(file) { add(local, attachment: true) }
        }
        // Use the same Markdown semantics as the native renderer, including
        // escaped destinations, reference links, and fenced/inline code.
        if parseMarkdown, let parsed = try? AttributedString(markdown: row.text) {
            for run in parsed.runs {
                for link in [run.imageURL, run.link].compactMap({ $0 }) {
                    guard link.query == nil, link.fragment?.range(of: "^L[0-9]", options: .regularExpression) == nil,
                          let path = linkPath(link), let file = Self(linkPath: path, relativeTo: root) else { continue }
                    add(file.url, attachment: false)
                }
                if artifacts.count >= 64 { break }
            }
        }
        return artifacts
    }
}

public struct ArtifactPage: Sendable {
    public let items: [ProjectArtifact]
    public let before: Int64?

    /// Use a separate read-only connection. Full-history scans for projects
    /// with few shares must not occupy the dispatcher or the UI actor.
    public static func read(location: ProjectLocation, state: ProjectState, before: Int64 = .max,
                            excluding seenIDs: Set<String> = [], forUserOnly: Bool = false) throws -> ArtifactPage {
        let journal = try ProjectJournal(storage: location.storage, readOnly: true)
        var cursor = before
        var items: [ProjectArtifact] = []
        var seen = seenIDs
        while true {
            try Task.checkCancellation()
            let page = try journal.projectHistory(before: cursor, limit: 32)
            for row in page {
                cursor = row.sequence
                if forUserOnly && row.agentID == Agent.mainID && !row.isForUser { continue }
                for file in ProjectArtifact.extract(from: row, state: state, location: location)
                where seen.insert(file.id).inserted {
                    items.append(file)
                }
                // Finish each message before advancing the cursor.
                if items.count >= 40 { return ArtifactPage(items: items, before: cursor) }
            }
            if page.count < 32 { return ArtifactPage(items: items, before: nil) }
        }
    }
}

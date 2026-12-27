import AppKit
import ConductorCore
import UniformTypeIdentifiers

/// Only invoked by the file picker, paste or drop. Draft text, restored
/// messages and failed sends never participate in screenshot recognition.
enum AttachmentIntake {
    static let imageTypes: [NSPasteboard.PasteboardType] = [
        .png, .init(UTType.jpeg.identifier), .tiff, .init(UTType.heic.identifier)
    ]

    private static let temporaryItems = ProjectArtifact(selectedFile: FileManager.default.temporaryDirectory)?
        .url.appending(path: "TemporaryItems", directoryHint: .isDirectory).path

    static func isScreenshot(_ file: ProjectArtifact) -> Bool {
        guard file.kind == .image, let temporaryItems else { return false }
        let parent = file.url.deletingLastPathComponent()
        return parent.deletingLastPathComponent().path == temporaryItems &&
            parent.lastPathComponent.range(of: #"\ANSIRD_screencaptureui_[a-zA-Z0-9_-]+\z"#,
                                           options: .regularExpression) != nil
    }

    /// Text is a much narrower signal than a genuine file URL. Require a
    /// single literal screenshot filename in this user's capture directory.
    static func pastedScreenshot(_ text: String) -> ProjectArtifact? {
        guard text.utf8.count <= 4096, text.hasPrefix("/"), !text.contains("//"),
              !text.contains("/./"), !text.contains("/../"),
              let file = ProjectArtifact(selectedFile: URL(fileURLWithPath: text, isDirectory: false)),
              isScreenshot(file),
              file.name.range(of: #"\A(?:Screenshot|Screen Shot) [0-9]{4}-[0-9]{2}-[0-9]{2} at [0-9]{1,2}\.[0-9]{2}\.[0-9]{2}(?:[ \x{202f}\x{a0}]?[AP]M)?\.png\z"#,
                              options: .regularExpression) != nil else { return nil }
        return file
    }

    /// Keep the original inode alive across the end of a drag, even if macOS
    /// immediately unlinks the temporary item. Decode and copy off the UI thread.
    struct Screenshot: Sendable {
        let handle: FileHandle
        let size: Int

        init?(_ file: ProjectArtifact) {
            guard isScreenshot(file) else { return nil }
            let fd = open(file.id, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK | O_NOCTTY)
            guard fd >= 0 else { return nil }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var info = stat()
            var volume = statfs()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                  info.st_uid == geteuid(), info.st_size > 0, info.st_size <= LocalMedia.imageByteLimit,
                  fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else { return nil }
            if file.url.pathExtension.lowercased() == "png" {
                var magic = [UInt8](repeating: 0, count: 8)
                guard pread(fd, &magic, 8, 0) == 8, magic == [137, 80, 78, 71, 13, 10, 26, 10] else { return nil }
            }
            self.handle = handle
            size = Int(info.st_size)
        }
    }
}

private extension LocalMedia {
    func saveScreenshot(_ source: AttachmentIntake.Screenshot, in storage: URL) throws -> URL {
        defer { try? source.handle.close() }
        guard let bytes = try source.handle.read(upToCount: source.size), bytes.count == source.size else {
            throw Failure.missing
        }
        return try savePaste(bytes, in: storage)
    }
}

extension Draft {
    func receivePaste(_ board: NSPasteboard, in project: ProjectWindow) -> Bool {
        // Don't ask AppKit to coerce arbitrary strings or URLs into files.
        if board.types?.contains(.fileURL) == true,
           let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           receiveAttachments(urls, in: project, fallback: board) { return true }
        if receiveBitmap(board, in: project) { return true }
        guard let text = board.string(forType: .string),
              let file = AttachmentIntake.pastedScreenshot(text),
              let source = AttachmentIntake.Screenshot(file) else { return false }
        importImage(in: project) { try await LocalMedia.shared.saveScreenshot(source, in: $0) }
        return true
    }

    @discardableResult
    func receiveAttachments(_ urls: [URL], in project: ProjectWindow, fallback: NSPasteboard? = nil) -> Bool {
        var stable: [URL] = []
        var seen = Set<String>()
        for url in urls {
            guard let file = ProjectArtifact(selectedFile: url), seen.insert(file.id).inserted else { continue }
            if !AttachmentIntake.isScreenshot(file) {
                stable.append(file.url)
            } else if let source = AttachmentIntake.Screenshot(file) {
                importImage(in: project) { try await LocalMedia.shared.saveScreenshot(source, in: $0) }
            } else if urls.count == 1, let fallback, receiveBitmap(fallback, in: project) {
                return true
            } else {
                project.error = "The temporary screenshot is unavailable or too large. Paste the image again."
            }
        }
        addAttachments(stable)
        return !seen.isEmpty
    }

    private func receiveBitmap(_ board: NSPasteboard, in project: ProjectWindow) -> Bool {
        guard let type = board.availableType(from: AttachmentIntake.imageTypes),
              let data = board.data(forType: type) else { return false }
        importImage(in: project) { try await LocalMedia.shared.savePaste(data, in: $0) }
        return true
    }

    private func importImage(in project: ProjectWindow, save: @escaping (URL) async throws -> URL) {
        pendingAttachments += 1
        project.run { [self] in
            defer { pendingAttachments -= 1 }
            do {
                let file = try await save(project.location.storage)
                addAttachments([file])
            } catch let error as LocalMedia.Failure {
                throw ConductorError(error == .tooLarge ? "Pasted image is too large. Attach the file instead."
                                     : "Couldn’t read the image. Attach the file instead.")
            }
        }
    }
}

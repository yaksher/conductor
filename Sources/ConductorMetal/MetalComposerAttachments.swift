import AppKit
import ImageIO
import ConductorCore
import UniformTypeIdentifiers

/// Only invoked by the file picker, paste or drop. Draft text, restored
/// messages and failed sends never participate in screenshot recognition.
enum MetalAttachmentIntake {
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
                  info.st_uid == geteuid(), info.st_size > 0, info.st_size <= InspectorMedia.imageByteLimit,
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

private extension InspectorMedia {
    func savePaste(_ data: Data, in storage: URL) throws -> URL {
        guard data.count <= Self.imageByteLimit else { throw Failure.tooLarge }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { throw Failure.unsupported }
        let image = try thumbnail(source, pixels: 4096)
        let png: Data
        if CGImageSourceGetType(source) as String? == UTType.png.identifier {
            png = data
        } else {
            let result = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(result, UTType.png.identifier as CFString, 1, nil)
            else { throw Failure.unsupported }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else { throw Failure.unsupported }
            png = result as Data
        }

        let failure = ConductorError("Unable to save the pasted image in the project’s local data.")
        guard let root = ProjectArtifact(selectedFile: storage)?.availableURL else { throw failure }
        let directory = root.appending(path: "Attachments", directoryHint: .isDirectory)
        let name = "Pasted image \(UUID().uuidString).png"
        let parent = open(root.path, O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard parent >= 0 else { throw failure }
        defer { close(parent) }
        guard mkdirat(parent, "Attachments", 0o700) == 0 || errno == EEXIST else { throw failure }
        let folder = openat(parent, "Attachments", O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { throw failure }
        defer { close(folder) }
        let file = openat(folder, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw failure }
        defer { close(file) }
        do {
            try FileHandle(fileDescriptor: file, closeOnDealloc: false).write(contentsOf: png)
        } catch {
            unlinkat(folder, name, 0)
            throw error
        }
        return directory.appending(path: name, directoryHint: .notDirectory)
    }


    func saveScreenshot(_ source: MetalAttachmentIntake.Screenshot, in storage: URL) throws -> URL {
        defer { try? source.handle.close() }
        guard let bytes = try source.handle.read(upToCount: source.size), bytes.count == source.size else {
            throw Failure.missing
        }
        return try savePaste(bytes, in: storage)
    }
}

extension Surface {
    func composerDrop(_ sender: NSDraggingInfo) -> Bool {
        guard editable, showEditor, chatState.composer.contains(convert(sender.draggingLocation, from:nil)) else { return false }
        return sender.draggingPasteboard.availableType(from: [.fileURL] + MetalAttachmentIntake.imageTypes) != nil
    }

    func receivePaste(_ board: NSPasteboard) -> Bool {
        guard editable else { return false }
        if let table = MarkdownTableClipboard.read(board) {
            let range = input.selectedRange()
            let text = input.string as NSString
            let before = range.location > 0 && text.character(at: range.location - 1) != 10
            let after = NSMaxRange(range) < text.length && text.character(at: NSMaxRange(range)) != 10
            input.insertText((before ? "\n\n" : "") + table + (after ? "\n\n" : ""), replacementRange: range)
            return true
        }
        // Don't ask AppKit to coerce arbitrary strings or URLs into files.
        if board.types?.contains(.fileURL) == true,
           let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           receiveAttachments(urls, fallback: board) { return true }
        if receiveBitmap(board) { return true }
        guard let text = board.string(forType: .string),
              let file = MetalAttachmentIntake.pastedScreenshot(text),
              let source = MetalAttachmentIntake.Screenshot(file) else { return false }
        importImage { try await InspectorMedia.shared.saveScreenshot(source, in: $0) }
        return true
    }

    @discardableResult
    func receiveAttachments(_ urls: [URL], fallback: NSPasteboard? = nil) -> Bool {
        var stable: [URL] = []
        var seen = Set<String>()
        for url in urls {
            guard let file = ProjectArtifact(selectedFile: url), seen.insert(file.id).inserted else { continue }
            if !MetalAttachmentIntake.isScreenshot(file) {
                stable.append(file.url)
            } else if let source = MetalAttachmentIntake.Screenshot(file) {
                importImage { try await InspectorMedia.shared.saveScreenshot(source, in: $0) }
            } else if urls.count == 1, let fallback, receiveBitmap(fallback) {
                return true
            } else {
                action?(.chat(.error("The temporary screenshot is unavailable or too large. Paste the image again.")))
            }
        }
        var existing = Set(files.map(\.path))
        files += stable.filter { existing.insert($0.path).inserted }
        if !seen.isEmpty { window?.makeFirstResponder(input); refresh() }
        return !seen.isEmpty
    }

    private func receiveBitmap(_ board: NSPasteboard) -> Bool {
        guard let type = board.availableType(from: MetalAttachmentIntake.imageTypes),
              let data = board.data(forType: type) else { return false }
        importImage { try await InspectorMedia.shared.savePaste(data, in: $0) }
        return true
    }

    private func importImage(_ save: @escaping @Sendable (URL) async throws -> URL) {
        action?(.chat(.importImage(save)))
    }
}

extension Surface {
    func drawAttachments(in box: Rect, top: CGFloat) {
        chatState.artifacts = chatState.artifacts.filter { files.contains($0.key) }
        guard !files.isEmpty else { return }
        let available = box.width-28
        let count = min(files.count,max(1,Int(available/142)))
        let overflow: CGFloat = files.count > count ? 48 : 0
        let w = min(220,(available-overflow)/CGFloat(count))
        for (i,url) in files.prefix(count).enumerated() {
            let r = Rect(x:box.minX+14+CGFloat(i)*w,y:top,width:w-5,height:48)
            canvas.box(r,line,9)
            if chatState.artifacts[url] == nil { chatState.artifacts[url] = ProjectArtifact(selectedFile:url) }
            let file = chatState.artifacts[url]
            if let file, file.kind == .image, let texture = inspectorState.thumbnail(file, view:self) {
                let scale = 34/CGFloat(max(texture.width, texture.height))
                let width = CGFloat(texture.width)*scale
                let height = CGFloat(texture.height)*scale
                canvas.box(Rect(x:r.minX+23-width/2,y:r.midY-height/2,width:width,height:height),MetalColor.white,4,image:texture)
            } else { badge("paperclip",r.minX+14,r.midY-8,16,muted) }
            if let file { hits.append((r,.inspect(.open(file)))) }
            canvas.label(url.lastPathComponent,r.minX+43,r.midY-8,r.width-72,12,ink)
            button(Rect(x:r.maxX-28,y:r.midY-13,width:26,height:26),.chat(.remove(url)),"","xmark.circle",tint:muted)
        }
        if overflow > 0 {
            button(Rect(x:box.maxX-62,y:top,width:48,height:48),.removeFile,"+\(files.count-count)",fill:line,tint:muted)
        }
    }
}

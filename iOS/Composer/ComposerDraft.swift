import Foundation
import Observation

@MainActor @Observable
final class ComposerDraft {
    struct Quote {
        let id: String
        let excerpt: String
        let audience: MobileRequest.Audience
    }

    var text = ""
    private(set) var quote: Quote?
    private(set) var images: [ComposerImage] = []
    private(set) var sending = false
    private(set) var preparing = false
    private(set) var imageError: String?

    func reply(to message: MobileMessage, audience: MobileRequest.Audience) {
        guard !sending, !message.streaming, let id = message.itemID, !id.isEmpty else { return }
        quote = Quote(id: id, excerpt: String(message.text.prefix(240)), audience: audience)
    }

    func cancelReply() {
        if !sending { quote = nil }
    }

    func remove(_ id: UUID) {
        guard !sending else { return }
        images.removeAll { $0.id == id }
        imageError = nil
    }

    func attach<T>(_ items: [T], load: @MainActor (T) async throws -> Data?) async {
        guard !sending, !preparing, !items.isEmpty else { return }
        guard items.count <= ComposerImage.countLimit - images.count else {
            imageError = ComposerImage.Failure.full.localizedDescription
            return
        }
        preparing = true
        defer { preparing = false }
        imageError = nil
        for item in items {
            do {
                try Task.checkCancellation()
                guard let data = try await load(item) else { throw ComposerImage.Failure.invalid }
                let remaining = ComposerImage.byteLimit - images.reduce(0) { $0 + $1.jpeg.count }
                let image = try await ComposerImageProcessor.shared.prepare(data, remaining: remaining)
                try Task.checkCancellation()
                images.append(image)
            } catch is CancellationError {
                return
            } catch {
                imageError = (error as? ComposerImage.Failure)?.localizedDescription ?? "Couldn’t load an image. Try again."
            }
        }
    }

    func warning(for audience: MobileRequest.Audience) -> String? {
        if let quote, quote.audience != audience { return "Return to the original view or cancel the reply." }
        if text.utf8.count > 8192 { return "Shorten your message to 8,192 bytes." }
        if text.utf8.contains(0) { return "Remove the null character from your message." }
        return nil
    }

    func canSubmit(to audience: MobileRequest.Audience) -> Bool {
        !sending && !preparing && warning(for: audience) == nil &&
        (!images.isEmpty || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    func submit(to audience: MobileRequest.Audience,
                perform: @MainActor (String, String?, [String]) async -> Bool) async {
        guard canSubmit(to: audience) else { return }
        sending = true
        defer { sending = false }
        let submittedText = text
        if await perform(submittedText, quote?.id, images.map(\.dataURL)) {
            if text == submittedText { text = "" }
            quote = nil
            images.removeAll()
            imageError = nil
        }
    }
}

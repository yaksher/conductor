import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct ComposerView: View {
    let store: MobileStore
    let thread: MobileThread
    let draft: ComposerDraft

    var body: some View {
        ComposerBar(store: store, thread: thread, draft: draft, scope: store.scopeID)
            .id(ObjectIdentifier(draft))
    }
}

private struct ComposerBar: View {
    let store: MobileStore
    let thread: MobileThread
    @Bindable var draft: ComposerDraft
    let scope: UUID
    @State private var selection: [PhotosPickerItem] = []
    @State private var preview: ComposerImage?
    @State private var loading: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let quote = draft.quote {
                HStack {
                    Image(systemName: "arrowshape.turn.up.left.fill").foregroundStyle(.tint)
                    Text(quote.audience == store.audience ? (quote.excerpt.isEmpty ? "Image" : quote.excerpt) : "Reply in another view")
                        .font(.subheadline).lineLimit(2)
                    Spacer()
                    Button(action: draft.cancelReply) {
                        Image(systemName: "xmark.circle.fill").frame(width: 44, height: 44)
                    }.accessibilityLabel("Cancel reply").disabled(draft.sending)
                }
            }
            if !draft.images.isEmpty || draft.preparing {
                HStack {
                    ForEach(draft.images) { image in
                        Button { preview = image } label: {
                            thumbnail(image).scaledToFill().frame(width: 64, height: 64)
                                .clipShape(.rect(cornerRadius: 10))
                        }
                        .accessibilityLabel("Preview image")
                        .overlay(alignment: .topTrailing) {
                            Button { draft.remove(image.id) } label: {
                                Image(systemName: "xmark.circle.fill").symbolRenderingMode(.palette)
                                    .foregroundStyle(.white, .black.opacity(0.75))
                                    .frame(width: 36, height: 36)
                            }
                            .accessibilityLabel("Remove image").disabled(draft.sending)
                        }
                    }
                    if draft.preparing { ProgressView().accessibilityLabel("Preparing photos") }
                }
            }
            if let warning = draft.warning(for: store.audience) ?? draft.imageError {
                Text(warning).font(.footnote).foregroundStyle(.red)
            }
            HStack(alignment: .bottom, spacing: 6) {
                PhotosPicker(selection: $selection, maxSelectionCount: max(1, ComposerImage.countLimit - draft.images.count),
                             selectionBehavior: .ordered, matching: .images) {
                    Image(systemName: "photo.badge.plus").font(.title3).frame(width: 44, height: 44)
                }
                .accessibilityLabel("Attach images")
                .disabled(draft.preparing || draft.sending || draft.images.count >= ComposerImage.countLimit)
                ComposerEditor(text: $draft.text, editable: !draft.sending) { providers in
                    load(providers) { provider in
                        guard let type = provider.registeredTypeIdentifiers.first(where: {
                            UTType($0)?.conforms(to: .image) == true
                        }) else { return nil }
                        return try await withCheckedThrowingContinuation { continuation in
                            _ = provider.loadDataRepresentation(forTypeIdentifier: type) { data, error in
                                if let error { continuation.resume(throwing: error) }
                                else { continuation.resume(returning: data) }
                            }
                        }
                    }
                }
                .overlay(alignment: .leading) {
                    if draft.text.isEmpty {
                        Text("Message").foregroundStyle(.secondary).padding(.leading, 6).allowsHitTesting(false)
                    }
                }
                .padding(.horizontal, 7)
                .background(.background, in: .rect(cornerRadius: 20))
                .overlay(RoundedRectangle(cornerRadius: 20).stroke(.quaternary))
                actions
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(.bar)
        .onChange(of: selection) { _, items in
            guard !items.isEmpty else { return }
            selection = []
            load(items) { try await $0.loadTransferable(type: Data.self) }
        }
        .onDisappear { loading?.cancel() }
        .sheet(item: $preview) { image in
            NavigationStack {
                thumbnail(image).scaledToFit().navigationTitle("Attachment").navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("Done") { preview = nil } }
            }
        }
    }

    private func thumbnail(_ image: ComposerImage) -> Image {
        Image(uiImage: UIImage(data: image.jpeg) ?? UIImage()).resizable()
    }

    private func load<T>(_ items: [T], data: @escaping @MainActor (T) async throws -> Data?) {
        guard !draft.preparing, !draft.sending else { return }
        loading = Task {
            await draft.attach(items) { item in
                let bytes = try await data(item)
                guard store.scopeID == scope else { throw CancellationError() }
                return bytes
            }
        }
    }

    private var actions: some View {
        let steer = thread.actions.contains(.steer)
        let send = thread.actions.contains(.send)
        return HStack(spacing: 0) {
            if draft.sending {
                ProgressView().frame(width: 44, height: 44)
            } else {
                if steer {
                    Button("Steer") { submit(.steer) }.font(.subheadline.bold()).frame(minHeight: 44)
                }
                if send || !steer {
                    Button { submit(.send) } label: {
                        Image(systemName: thread.running ? "text.badge.plus" : "arrow.up.circle.fill")
                            .font(.title).frame(width: 44, height: 44)
                    }
                    .accessibilityLabel(thread.running ? "Queue as a new turn" : "Send")
                    .disabled(!send)
                }
            }
        }
        .disabled(!store.canWrite || !draft.canSubmit(to: store.audience))
    }

    private func submit(_ action: MobileRequest.Action) {
        let audience = store.audience
        Task {
            guard store.scopeID == scope, store.threadID == thread.id, store.audience == audience,
                  store.canWrite, thread.actions.contains(action) else { return }
            await draft.submit(to: audience) { text, target, images in
                await store.perform(action, thread: thread, text: text, replyingTo: target, images: images, scopeID: scope)
            }
        }
    }
}

private struct ComposerEditor: UIViewRepresentable {
    @Binding var text: String
    let editable: Bool
    let paste: ([NSItemProvider]) -> Void

    final class Editor: UITextView, UITextViewDelegate {
        var onPaste: (([NSItemProvider]) -> Void)?
        var onChange: ((String) -> Void)?

        override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
            if action == #selector(paste(_:)), isEditable, UIPasteboard.general.hasImages { return true }
            return super.canPerformAction(action, withSender: sender)
        }

        override func paste(_ sender: Any?) {
            guard isEditable else { return }
            let providers = UIPasteboard.general.itemProviders.filter { $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) }
            if providers.isEmpty { super.paste(sender) }
            else { onPaste?(providers) }
        }

        func textViewDidChange(_ textView: UITextView) {
            onChange?(textView.text)
            invalidateIntrinsicContentSize()
        }
    }

    func makeUIView(context: Context) -> Editor {
        let editor = Editor()
        editor.delegate = editor
        editor.font = .preferredFont(forTextStyle: .body)
        editor.adjustsFontForContentSizeCategory = true
        editor.backgroundColor = .clear
        editor.accessibilityLabel = "Message"
        editor.textContainerInset = .init(top: 11, left: 0, bottom: 11, right: 0)
        editor.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return editor
    }

    func updateUIView(_ editor: Editor, context: Context) {
        editor.onPaste = paste
        editor.onChange = { text = $0 }
        if editor.text != text { editor.text = text }
        if editor.isEditable != editable { editor.isEditable = editable }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: Editor, context: Context) -> CGSize? {
        guard let width = proposal.width else { return nil }
        let height = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        return CGSize(width: width, height: min(144, max(44, height)))
    }
}

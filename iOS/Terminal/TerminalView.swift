import SwiftUI
import SwiftTerm

struct TerminalView: View {
    @Environment(AppSession.self) private var app
    @Environment(\.scenePhase) private var scenePhase
    @State private var shell = TerminalSession()
    @State private var screen: TerminalScreen?

    var body: some View {
        ZStack {
            if let screen, shell.phase == .starting || shell.phase == .running {
                TerminalSurface(screen: screen)
                    .background(Color.black)
                    .overlay {
                        if shell.phase == .starting { ProgressView().tint(.white) }
                    }
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("Close", role: .destructive) { shell.stop() }
                        }
                    }
            } else if shell.phase == .closing {
                ProgressView("Closing shell…")
            } else {
                ContentUnavailableView {
                    Label("Mac Terminal", systemImage: "terminal")
                } description: {
                    VStack(spacing: 12) {
                        if let origin = app.connection?.origin { Text(origin).font(.caption) }
                        Text("Start a shell in the Mac user’s home folder. Commands run as that user and can affect files outside Conductor projects.")
                        Text("Enable Terminal separately for this device in Mobile Control on your Mac. Leaving this screen or putting the app in the background closes the shell.")
                        if let message = shell.message { Text(message).foregroundStyle(.primary) }
                    }
                } actions: {
                    Button("Start Shell", action: start)
                        .buttonStyle(.borderedProminent)
                        .disabled(scenePhase != .active || app.connection == nil)
                }
            }
        }
        .navigationTitle("Terminal")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { shell.stop() }
        .onChange(of: app.store.sessionID) { shell.stop() }
        .onChange(of: scenePhase) { if scenePhase == .background { shell.stop() } }
        .onChange(of: shell.phase) {
            if shell.phase == .running { _ = screen?.becomeFirstResponder() }
            if shell.phase == .ended { screen = nil }
        }
        .sheet(item: Binding(
            get: { shell.paste },
            set: { [review = shell.paste] value in
                if value == nil, let review { shell.cancelPaste(review) }
            }
        )) { review in
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text("Line breaks or control characters may run commands immediately. Hidden characters are escaped and literal backslashes are doubled.")
                            .foregroundStyle(.secondary)
                        Text(verbatim: review.preview)
                            .font(.system(.body, design: .monospaced))
                            .lineLimit(nil)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .environment(\.layoutDirection, .leftToRight)
                    }
                    .padding()
                }
                .navigationTitle("Review Paste (\(review.byteCount) bytes)")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { shell.cancelPaste(review) }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Paste", role: .destructive) {
                            shell.confirmPaste(review) { screen?.pasteText($0) }
                        }
                    }
                }
            }
        }
        .alert("Paste too large", isPresented: Binding(
            get: { shell.notice != nil }, set: { if !$0 { shell.notice = nil } }
        )) { Button("OK") {} } message: { Text(shell.notice ?? "") }
    }

    private func start() {
        let store = app.store
        let id = store.sessionID
        let session = TerminalSession()
        var options = TerminalOptions.default
        options.scrollback = 2000
        options.enableOsc8Hyperlinks = false
        options.maximumOscBytes = 64 * 1024
        options.kittyGraphics.localMediaPolicy = []
        options.kittyGraphics.maximumImageBytes = 8 * 1024 * 1024
        options.inlineImages.maximumDecodedBytes = 8 * 1024 * 1024
        let terminal = TerminalScreen(frame: .zero, font: .monospacedSystemFont(ofSize: 13, weight: .regular),
                                      options: options)
        terminal.configure(session)
        screen = terminal
        shell = session
        session.start { try await store.terminal($0, sessionID: id) }
    }
}

private struct TerminalSurface: UIViewRepresentable {
    let screen: TerminalScreen
    func makeUIView(context: Context) -> TerminalScreen { screen }
    func updateUIView(_ uiView: TerminalScreen, context: Context) {}
    static func dismantleUIView(_ view: TerminalScreen, coordinator: ()) {
        _ = view.resignFirstResponder()
        view.terminalDelegate = nil
        if !view.updateUiClosed() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                dismantleUIView(view, coordinator: ())
            }
        }
    }
}

// Keep SwiftTerm's native keyboard accessory (Esc, Ctrl, Tab and cursor keys).
private final class TerminalScreen: SwiftTerm.TerminalView, TerminalViewDelegate {
    private weak var shell: TerminalSession?

    func configure(_ session: TerminalSession) {
        shell = session
        nativeBackgroundColor = .black
        nativeForegroundColor = .white
        linkReporting = .none
        copyOnSelect = .off
        terminalDelegate = self
        session.display = { [weak self] bytes in self?.feed(byteArray: Array(bytes)[...]) }
    }

    override func paste(_ sender: Any?) {
        guard let text = UIPasteboard.general.string else { return }
        shell?.requestPaste(text) { pasteText($0) }
    }

    override func insertText(_ text: String) {
        if text.utf8.count > 1 && TerminalPaste.requiresReview(text) {
            shell?.requestPaste(text) { pasteText($0) }
        } else {
            super.insertText(text)
        }
    }

    func send(source: SwiftTerm.TerminalView, data: ArraySlice<UInt8>) { shell?.input(Data(data)) }
    func sizeChanged(source: SwiftTerm.TerminalView, newCols: Int, newRows: Int) {
        shell?.resize(columns: newCols, rows: newRows)
    }

    func scrolled(source: SwiftTerm.TerminalView, position: Double) {}
    func rangeChanged(source: SwiftTerm.TerminalView, startY: Int, endY: Int) {}
    func setTerminalTitle(source: SwiftTerm.TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: SwiftTerm.TerminalView, directory: String?) {}
    func requestOpenLink(source: SwiftTerm.TerminalView, request: TerminalLinkRequest) {}
    func clipboardCopy(source: SwiftTerm.TerminalView, content: Data) {}
    func clipboardRead(source: SwiftTerm.TerminalView) -> Data? { nil }
    func kittyClipboardCapabilities(source: SwiftTerm.TerminalView) -> KittyClipboardCapabilities { [] }
}

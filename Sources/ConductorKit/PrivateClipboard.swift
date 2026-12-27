import AppKit

/// The host can keep an invite valid after the GUI quits. Keep only the
/// pasteboard revision so expiration cannot discard a subsequent copy.
@MainActor
final class PrivateClipboard: NSObject {
    static let shared = PrivateClipboard(board: .general)

    private let board: NSPasteboard
    private let lifetime: Duration
    private var revision: Int?
    private var timer: Task<Void, Never>?

    init(board: NSPasteboard, notifications: NotificationCenter = .default, lifetime: Duration = .seconds(120)) {
        self.board = board
        self.lifetime = lifetime
        super.init()
        notifications.addObserver(self, selector: #selector(willTerminate(_:)),
                                  name: NSApplication.willTerminateNotification, object: nil)
    }

    deinit { timer?.cancel() }

    func copy(_ value: String) -> Bool {
        let item = NSPasteboardItem()
        item.setString(value, forType: .string)
        item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        timer?.cancel()
        revision = nil
        board.clearContents()
        guard board.writeObjects([item]) else { return false }
        revision = board.changeCount
        timer = Task { [weak self, lifetime] in
            do { try await Task.sleep(for: lifetime) } catch { return }
            self?.clear()
        }
        return true
    }

    @objc private func willTerminate(_ notification: Notification) { clear() }

    private func clear() {
        timer?.cancel()
        if let revision, board.changeCount == revision { board.clearContents() }
        revision = nil
    }
}

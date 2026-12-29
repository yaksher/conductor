import AppKit

@MainActor protocol MetalPrivatePasteboard: AnyObject {
    var changeCount: Int { get }
    @discardableResult func clearContents() -> Int
    func writeObjects(_ objects: [NSPasteboardWriting]) -> Bool
}

extension NSPasteboard: MetalPrivatePasteboard {}

/// The host can keep an invite valid after the GUI quits. Keep only the
/// pasteboard revision so expiration cannot discard a subsequent copy.
@MainActor
final class MetalPrivateClipboard: NSObject {
    static let shared = MetalPrivateClipboard(board: (NSPasteboard.general as NSPasteboard?))

    private let board: (any MetalPrivatePasteboard)?
    private let lifetime: Duration
    private var revision: Int?
    private var timer: Task<Void, Never>?

    init(board: (any MetalPrivatePasteboard)?, notifications: NotificationCenter = .default, lifetime: Duration = .seconds(120)) {
        self.board = board
        self.lifetime = lifetime
        super.init()
        notifications.addObserver(self, selector: #selector(willTerminate(_:)),
                                  name: NSApplication.willTerminateNotification, object: nil)
    }

    deinit { timer?.cancel() }

    func copy(_ value: String) -> Bool {
        guard let board else { return false }
        let item = NSPasteboardItem()
        guard item.setString(value, forType: .string),
              item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType")),
              item.setData(Data(), forType: .init("org.nspasteboard.TransientType")) else { return false }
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
        if let board, let revision, board.changeCount == revision { board.clearContents() }
        revision = nil
    }
}

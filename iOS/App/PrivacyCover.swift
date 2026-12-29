import SwiftUI

/// Cover the entire app window, including sheets, before the switcher takes
/// its snapshot. A SwiftUI overlay on the root would sit behind presentations.
struct PrivacyCover: UIViewRepresentable {
    final class Observer: UIView {
        private let cover = UIView()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            let notifications = NotificationCenter.default
            notifications.removeObserver(self)
            cover.removeFromSuperview()
            guard let scene = window?.windowScene else { return }
            notifications.addObserver(self, selector: #selector(conceal),
                                      name: UIScene.willDeactivateNotification, object: scene)
            notifications.addObserver(self, selector: #selector(reveal),
                                      name: UIScene.didActivateNotification, object: scene)
            if scene.activationState != .foregroundActive { conceal() }
        }

        @objc private func conceal() {
            guard let window else { return }
            cover.backgroundColor = .systemBackground
            cover.frame = window.bounds
            cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            window.addSubview(cover)
        }

        @objc private func reveal() { cover.removeFromSuperview() }
    }

    func makeUIView(context: Context) -> Observer { Observer() }
    func updateUIView(_ view: Observer, context: Context) {}
}

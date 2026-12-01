import SwiftUI
import UIKit

struct OutsideTap: UIViewRepresentable {
    let active: Bool
    let onDismiss: () -> Void

    func makeUIView(context: Context) -> Host {
        let view = Host()
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        return view
    }

    func updateUIView(_ view: Host, context: Context) {
        view.update(active: active, onDismiss: onDismiss)
    }

    static func dismantleUIView(_ view: Host, coordinator: ()) {
        view.update(active: false, onDismiss: {})
    }

    final class Host: UIView, UIGestureRecognizerDelegate {
        private var active = false
        private var onDismiss: () -> Void = {}
        private var tap: UITapGestureRecognizer?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            updateRecognizer()
        }

        func update(active: Bool, onDismiss: @escaping () -> Void) {
            self.active = active
            self.onDismiss = onDismiss
            updateRecognizer()
        }

        private func updateRecognizer() {
            guard active, let window else {
                removeRecognizer()
                return
            }
            if let tap, tap.view === window { return }
            removeRecognizer()
            let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
            tap.cancelsTouchesInView = false
            tap.delaysTouchesBegan = false
            tap.delaysTouchesEnded = false
            tap.delegate = self
            window.addGestureRecognizer(tap)
            self.tap = tap
        }

        private func removeRecognizer() {
            if let tap { tap.view?.removeGestureRecognizer(tap) }
            tap = nil
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            active && !bounds.contains(touch.location(in: self))
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true
        }

        @objc private func tapped(_ recognizer: UITapGestureRecognizer) {
            guard active, recognizer.state == .ended else { return }
            let dismiss = onDismiss
            // Let the tapped control finish its own action before removing a menu.
            DispatchQueue.main.async { [weak self] in
                guard self?.active == true else { return }
                dismiss()
            }
        }
    }
}

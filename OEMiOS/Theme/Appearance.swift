import SwiftUI
import UIKit

struct Appearance: UIViewRepresentable {
    let scheme: ColorScheme?
    var animated = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var style: UIUserInterfaceStyle {
        switch scheme {
        case .dark: .dark
        case .light: .light
        case nil: .unspecified
        @unknown default: .unspecified
        }
    }

    func makeUIView(context: Context) -> Host {
        let view = Host()
        view.isUserInteractionEnabled = false
        view.setStyle(style, animated: false)
        return view
    }

    func updateUIView(_ view: Host, context: Context) {
        view.setStyle(style, animated: animated && !reduceMotion)
    }

    final class Host: UIView {
        private var style: UIUserInterfaceStyle = .unspecified
        private weak var styledWindow: UIWindow?
        private weak var transitionView: UIView?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil {
                transitionView?.removeFromSuperview()
                transitionView = nil
                styledWindow = nil
                return
            }
            updateWindow(animated: false)
        }

        func setStyle(_ style: UIUserInterfaceStyle, animated: Bool) {
            guard self.style != style else { return }
            self.style = style
            // Let SwiftUI finish its update before changing the hosting window's traits.
            DispatchQueue.main.async { [weak self] in self?.updateWindow(animated: animated) }
        }

        private func updateWindow(animated: Bool) {
            guard let window else { return }
            let firstApplication = styledWindow !== window
            styledWindow = window
            guard window.overrideUserInterfaceStyle != style else { return }

            let shouldAnimate = animated && !firstApplication && window.windowScene?.activationState == .foregroundActive
            let snapshot = shouldAnimate && window.rootViewController?.presentedViewController != nil
                ? window.snapshotView(afterScreenUpdates: false) : nil
            transitionView?.layer.removeAllAnimations()
            transitionView?.removeFromSuperview()
            transitionView = nil
            let style = style
            let update = {
                window.overrideUserInterfaceStyle = style
                window.layoutIfNeeded()
            }
            if let snapshot {
                // Presented system controls resolve their colors on different passes.
                // Fade their complete old appearance together; map controls stay live.
                UIView.performWithoutAnimation(update)
                snapshot.frame = window.bounds
                snapshot.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                snapshot.isUserInteractionEnabled = false
                snapshot.accessibilityElementsHidden = true
                window.addSubview(snapshot)
                transitionView = snapshot
                DispatchQueue.main.async { [weak self, weak snapshot] in
                    guard let self, let snapshot, self.transitionView === snapshot else { return }
                    window.layoutIfNeeded()
                    UIView.animate(withDuration: 0.35, delay: 0, options: [.curveEaseInOut, .allowUserInteraction]) {
                        snapshot.alpha = 0
                    } completion: { [weak self] _ in
                        snapshot.removeFromSuperview()
                        if self?.transitionView === snapshot { self?.transitionView = nil }
                    }
                }
            } else if shouldAnimate {
                // Keep control animations live instead of freezing them in a window snapshot.
                UIView.transition(with: window, duration: 0.35,
                                  options: [.transitionCrossDissolve, .allowAnimatedContent, .allowUserInteraction, .beginFromCurrentState, .curveEaseInOut],
                                  animations: update)
            } else {
                UIView.performWithoutAnimation(update)
            }
        }
    }
}

import SwiftUI
import UIKit

@MainActor enum OEMDisplayRefresh {
    static func maximum(for view: UIView?) -> Int {
        let scene = view?.window?.windowScene ?? UIApplication.shared.connectedScenes
            .first { $0.activationState == .foregroundActive } as? UIWindowScene
        return min(120, scene?.screen.maximumFramesPerSecond ?? 60)
    }

    static func configure(_ link: CADisplayLink, for view: UIView?) {
        let rate = Float(maximum(for: view))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, rate), maximum: rate, preferred: rate)
    }
}

struct Appearance: UIViewRepresentable {
    let scheme: ColorScheme?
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
        view.setStyle(style, animated: !reduceMotion)
    }

    final class Host: UIView {
        private var style: UIUserInterfaceStyle = .unspecified
        private var disableRefreshPreference: (() -> Void)?
        private var transitionView: UIView?
        private var transitionLink: CADisplayLink?
        private var transitionFrames = 0
        private var transitionAnimator: UIViewPropertyAnimator?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            disableRefreshPreference?()
            disableRefreshPreference = nil
            guard let scene = window?.windowScene else { cancelTransition(); return }
            #if !targetEnvironment(macCatalyst)
            if #available(iOS 18.0, *) {
                // Carry the preference across map, scene and panel transitions.
                // A passive update link requests no updates while content is idle.
                let link = UIUpdateLink(windowScene: scene)
                let rate = Float(OEMDisplayRefresh.maximum(for: self))
                link.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, rate), maximum: rate, preferred: rate)
                link.isEnabled = true
                disableRefreshPreference = { link.isEnabled = false }
            }
            #endif
            updateWindow(animated: false)
        }

        func setStyle(_ style: UIUserInterfaceStyle, animated: Bool) {
            if !animated { cancelTransition() }
            guard self.style != style else { return }
            self.style = style
            // Let SwiftUI finish its update before changing the hosting window's traits.
            DispatchQueue.main.async { [weak self] in self?.updateWindow(animated: animated) }
        }

        private func updateWindow(animated: Bool) {
            guard let window, window.overrideUserInterfaceStyle != style else { return }
            let shouldAnimate = animated && window.windowScene?.activationState == .foregroundActive
            // Capture the displayed old appearance before changing any traits.
            // During an interrupted fade this also retains its current mixture.
            let snapshot = shouldAnimate ? window.snapshotView(afterScreenUpdates: false) : nil
            cancelTransition()
            if let snapshot {
                snapshot.frame = window.bounds
                snapshot.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                snapshot.isUserInteractionEnabled = false
                snapshot.accessibilityElementsHidden = true
                window.addSubview(snapshot)
                transitionView = snapshot
            }
            UIView.performWithoutAnimation {
                window.overrideUserInterfaceStyle = self.style
                window.layoutIfNeeded()
            }
            guard snapshot != nil else { return }
            // Native materials commit their new masks after trait propagation.
            // Keep the old image opaque for two display-link callbacks, then reveal the
            // live hierarchy; never freeze a partially rebuilt target snapshot.
            transitionFrames = 0
            let link = CADisplayLink(target: self, selector: #selector(advanceTransition(_:)))
            OEMDisplayRefresh.configure(link, for: self)
            transitionLink = link
            link.add(to: .main, forMode: .common)
        }

        @objc private func advanceTransition(_ link: CADisplayLink) {
            guard link === transitionLink, let window, let snapshot = transitionView,
                  snapshot.superview === window else { cancelTransition(); return }
            UIView.performWithoutAnimation { window.layoutIfNeeded() }
            transitionFrames += 1
            guard transitionFrames >= 2 else { return }
            link.invalidate()
            transitionLink = nil
            let animator = UIViewPropertyAnimator(duration: 0.35, curve: .easeInOut) { snapshot.alpha = 0 }
            animator.addCompletion { [weak self, weak snapshot] _ in
                snapshot?.removeFromSuperview()
                if self?.transitionView === snapshot {
                    self?.transitionView = nil
                    self?.transitionAnimator = nil
                }
            }
            transitionAnimator = animator
            animator.startAnimation()
        }

        private func cancelTransition() {
            transitionLink?.invalidate()
            transitionLink = nil
            transitionAnimator?.stopAnimation(true)
            transitionAnimator = nil
            transitionView?.removeFromSuperview()
            transitionView = nil
        }
    }
}

extension EnvironmentValues {
    @Entry var mapChromeForcesDark = false
}

struct MapChromePresentation: ViewModifier {
    let preferredScheme: ColorScheme
    let forcesDark: Bool
    let dimmed: Bool
    let fade: Animation?

    func body(content: Content) -> some View {
        content
            .transformEnvironment(\.colorScheme) { if forcesDark { $0 = .dark } }
            .environment(\.mapChromeForcesDark, forcesDark)
            .animation(fade) { $0.opacity(dimmed ? 0.12 : 1) }
    }
}

struct MapChromeAppearance<Content: View>: View {
    @Environment(\.colorScheme) private var inheritedScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(MapState.self) private var map
    @Environment(LayerPreviewState.self) private var preview
    @State private var appliedOverride: Bool?
    @State private var dimmed = false
    @ViewBuilder let content: (MapChromePresentation) -> Content

    private static var fadeDuration: Double { 0.12 }

    private struct Request: Equatable {
        let forcesDark: Bool
        let animated: Bool
    }

    var body: some View {
        let preferredScheme = map.colorScheme ?? inheritedScheme
        let request = Request(forcesDark: preview.usesDarkChrome, animated: !reduceMotion && preferredScheme == .light)
        content(MapChromePresentation(preferredScheme: preferredScheme,
                                      forcesDark: (request.animated ? appliedOverride : nil) ?? request.forcesDark,
                                      dimmed: request.animated && dimmed,
                                      fade: request.animated ? .easeInOut(duration: Self.fadeDuration) : nil))
            .task(id: request) { await apply(request) }
    }

    @MainActor private func apply(_ request: Request) async {
        guard !Task.isCancelled else { return }
        if appliedOverride != nil, appliedOverride != request.forcesDark, request.animated {
            // Keep the chrome in place while its SwiftUI materials and UIKit traits refresh.
            dimmed = true
            try? await Task.sleep(for: .seconds(Self.fadeDuration))
            guard !Task.isCancelled else { return }
            appliedOverride = request.forcesDark
            // Give the live materials time to commit the new appearance before revealing them.
            try? await Task.sleep(for: .milliseconds(34))
            guard !Task.isCancelled else { return }
        } else {
            appliedOverride = request.forcesDark
        }
        dimmed = false
    }
}

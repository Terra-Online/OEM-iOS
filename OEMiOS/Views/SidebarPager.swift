import SwiftUI
import UIKit

struct SidebarPager<Sidebar: View, Content: View>: UIViewControllerRepresentable {
    @Binding var showingSidebar: Bool
    var enabled = true
    @ViewBuilder let sidebar: () -> Sidebar
    @ViewBuilder let content: () -> Content
    @Environment(MapState.self) private var map
    @Environment(AccountState.self) private var account
    @Environment(ProgressSync.self) private var sync
    @Environment(LocatorState.self) private var locator
    @Environment(NotificationsState.self) private var notifications
    @Environment(\.locale) private var locale
    @Environment(\.layoutDirection) private var direction
    @Environment(\.colorScheme) private var scheme

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIViewController(context: Context) -> UIViewController { context.coordinator.controller }
    func updateUIViewController(_ controller: UIViewController, context: Context) { context.coordinator.update(self) }
    static func dismantleUIViewController(_ controller: UIViewController, coordinator: Coordinator) { coordinator.dispose() }

    @MainActor final class Coordinator: NSObject, UIScrollViewDelegate {
        let controller = UIViewController()
        private let scroll = PagerScrollView()
        private let sidebarHost = UIHostingController(rootView: AnyView(EmptyView()))
        private let contentHost = UIHostingController(rootView: AnyView(EmptyView()))
        private var parent: SidebarPager
        private var requestedSidebar: Bool
        private var settledSidebar: Bool
        private var size = CGSize.zero
        private var generation = 0
        private var alive = true
        private var layingOut = false

        init(_ parent: SidebarPager) {
            self.parent = parent
            requestedSidebar = parent.showingSidebar
            settledSidebar = parent.showingSidebar
            super.init()
            controller.view = scroll
            scroll.delegate = self
            scroll.isPagingEnabled = true
            scroll.bounces = false
            scroll.showsHorizontalScrollIndicator = false
            scroll.showsVerticalScrollIndicator = false
            scroll.contentInsetAdjustmentBehavior = .never
            scroll.scrollsToTop = false
            scroll.semanticContentAttribute = .forceLeftToRight
            scroll.panGestureRecognizer.maximumNumberOfTouches = 1
            scroll.backgroundColor = .clear
            for host in [sidebarHost, contentHost] {
                host.view.backgroundColor = .clear
                host.view.isOpaque = false
                controller.addChild(host)
                scroll.addSubview(host.view)
                host.didMove(toParent: controller)
            }
            scroll.onLayout = { [weak self] in self?.layout() }
            update(parent)
        }

        func update(_ parent: SidebarPager) {
            guard alive else { return }
            self.parent = parent
            scroll.pagingAllowed = parent.enabled
            scroll.isScrollEnabled = parent.enabled
            controller.overrideUserInterfaceStyle = parent.scheme == .dark ? .dark : .light
            sidebarHost.rootView = bridge(parent.sidebar())
            contentHost.rootView = bridge(parent.content())
            if requestedSidebar != parent.showingSidebar {
                requestedSidebar = parent.showingSidebar
                settledSidebar = parent.showingSidebar
                generation += 1
                controller.view.endEditing(true)
                if size.width > 0 {
                    scroll.setContentOffset(CGPoint(x: requestedSidebar ? 0 : size.width, y: 0),
                                            animated: controller.view.window != nil && !UIAccessibility.isReduceMotionEnabled)
                }
            }
            updateAccessibility()
            layout()
        }

        private func bridge<V: View>(_ view: V) -> AnyView {
            AnyView(view.environment(parent.map).environment(parent.account).environment(parent.sync)
                .environment(parent.locator).environment(parent.notifications)
                .environment(\.locale, parent.locale).environment(\.layoutDirection, parent.direction)
                .environment(\.colorScheme, parent.scheme))
        }

        private func layout() {
            guard alive, !layingOut, scroll.bounds.width > 0, scroll.bounds.height > 0 else { return }
            layingOut = true
            defer { layingOut = false }
            let next = scroll.bounds.size
            let resized = size != next
            size = next
            sidebarHost.view.frame = CGRect(origin: .zero, size: next)
            contentHost.view.frame = CGRect(x: next.width, y: 0, width: next.width, height: next.height)
            scroll.contentSize = CGSize(width: next.width * 2, height: next.height)
            if resized {
                generation += 1
                scroll.setContentOffset(CGPoint(x: settledSidebar ? 0 : next.width, y: 0), animated: false)
            }
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            generation += 1
            controller.view.endEditing(true)
        }
        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate { publishPage() }
        }
        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { publishPage() }
        func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) { publishPage() }

        private func publishPage() {
            guard alive, !layingOut, size.width > 0 else { return }
            let sidebar = scroll.contentOffset.x < size.width / 2
            settledSidebar = sidebar
            updateAccessibility()
            let generation = generation
            DispatchQueue.main.async { [weak self] in
                guard let self, self.alive, self.generation == generation,
                      !self.scroll.isDragging, !self.scroll.isDecelerating else { return }
                self.requestedSidebar = sidebar
                if self.parent.showingSidebar != sidebar { self.parent.showingSidebar = sidebar }
            }
        }

        private func updateAccessibility() {
            sidebarHost.view.accessibilityElementsHidden = !settledSidebar
            contentHost.view.accessibilityElementsHidden = settledSidebar
        }

        func dispose() {
            alive = false
            generation += 1
            scroll.delegate = nil
            scroll.onLayout = nil
            for host in [sidebarHost, contentHost] {
                host.willMove(toParent: nil)
                host.view.removeFromSuperview()
                host.removeFromParent()
            }
        }
    }
}

// The built-in pan keeps UIKit's interactive paging and deceleration. Admission
// alone distinguishes a deliberate page flick from an ordinary map pan.
final class PagerScrollView: UIScrollView {
    var onLayout: (() -> Void)?
    var pagingAllowed = true

    override func layoutSubviews() { super.layoutSubviews(); onLayout?() }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === panGestureRecognizer else { return super.gestureRecognizerShouldBegin(gestureRecognizer) }
        guard pagingAllowed, panGestureRecognizer.numberOfTouches == 1, bounds.width > 0 else { return false }
        let velocity = panGestureRecognizer.velocity(in: self)
        guard abs(velocity.x) >= 1.8 * abs(velocity.y) else { return false }
        if contentOffset.x >= bounds.width / 2 {
            return velocity.x >= 700 && super.gestureRecognizerShouldBegin(gestureRecognizer)
        }
        return velocity.x < 0 && super.gestureRecognizerShouldBegin(gestureRecognizer)
    }
}

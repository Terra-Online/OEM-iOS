import SwiftUI
import UIKit

@Observable final class SidebarActivity {
    var visible = false
}

extension EnvironmentValues {
    @Entry var sidebarActivity: SidebarActivity? = nil
}

struct SidebarPager<Sidebar: View, Content: View>: UIViewControllerRepresentable {
    @Binding var showingSidebar: Bool
    var enabled = true
    var contentRevision: AnyHashable? = nil
    @ViewBuilder let sidebar: () -> Sidebar
    @ViewBuilder let content: () -> Content
    @Environment(MapState.self) private var map
    @Environment(LayerPreviewState.self) private var preview
    @Environment(AccountState.self) private var account
    @Environment(ProgressSync.self) private var sync
    @Environment(LocatorState.self) private var locator
    @Environment(NotificationsState.self) private var notifications
    @Environment(\.locale) private var locale
    @Environment(\.layoutDirection) private var direction

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIViewController(context: Context) -> UIViewController { context.coordinator.controller }
    func updateUIViewController(_ controller: UIViewController, context: Context) { context.coordinator.update(self) }
    static func dismantleUIViewController(_ controller: UIViewController, coordinator: Coordinator) { coordinator.dispose() }

    @MainActor final class Coordinator: NSObject, UIScrollViewDelegate {
        let controller = UIViewController()
        private let scroll = PagerScrollView()
        private let sidebarHost = UIHostingController(rootView: AnyView(EmptyView()))
        private let contentHost = UIHostingController(rootView: AnyView(EmptyView()))
        private let sidebarActivity = SidebarActivity()
        private var renderedEnvironment: HostEnvironment?
        private var renderedRevision: AnyHashable?
        private var parent: SidebarPager
        private var requestedSidebar: Bool
        private var settledSidebar: Bool
        private var size = CGSize.zero
        private var generation = 0
        private var alive = true
        private var layingOut = false

        private struct HostEnvironment: Equatable {
            let objects: [ObjectIdentifier]
            let locale: Locale
            let direction: LayoutDirection

            @MainActor init(_ parent: SidebarPager) {
                objects = [ObjectIdentifier(parent.map), ObjectIdentifier(parent.preview), ObjectIdentifier(parent.account),
                           ObjectIdentifier(parent.sync), ObjectIdentifier(parent.locator), ObjectIdentifier(parent.notifications)]
                locale = parent.locale
                direction = parent.direction
            }
        }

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
            #if DEBUG
            MapPanProbe.record("pager.update", seconds: 0)
            #endif
            self.parent = parent
            scroll.pagingAllowed = parent.enabled
            scroll.isScrollEnabled = parent.enabled
            // Child hosts inherit the window appearance. A second explicit
            // override can temporarily pin them to the previous trait value.
            let environment = HostEnvironment(parent)
            let environmentChanged = renderedEnvironment != environment
            if environmentChanged || parent.contentRevision == nil {
                sidebarHost.rootView = bridge(parent.sidebar().environment(\.sidebarActivity, sidebarActivity))
                #if DEBUG
                MapPanProbe.record("pager.sidebarRoot", seconds: 0)
                #endif
            }
            if environmentChanged || parent.contentRevision == nil || parent.contentRevision != renderedRevision {
                contentHost.rootView = bridge(parent.content())
                #if DEBUG
                MapPanProbe.record("pager.contentRoot", seconds: 0)
                #endif
            }
            renderedEnvironment = environment
            renderedRevision = parent.contentRevision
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
            updateSidebarActivity()
        }

        private func bridge<V: View>(_ view: V) -> AnyView {
            AnyView(view.environment(parent.map).environment(parent.account).environment(parent.sync)
                .environment(parent.locator).environment(parent.notifications).environment(parent.preview)
                .environment(\.locale, parent.locale).environment(\.layoutDirection, parent.direction))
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

        func scrollViewDidScroll(_ scrollView: UIScrollView) { updateSidebarActivity() }

        private func updateSidebarActivity() {
            let visible = requestedSidebar || (size.width > 0 && scroll.contentOffset.x < size.width - 1)
            guard sidebarActivity.visible != visible else { return }
            // Scroll layout can be nested inside a representable update.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let current = requestedSidebar || (size.width > 0 && scroll.contentOffset.x < size.width - 1)
                if sidebarActivity.visible != current { sidebarActivity.visible = current }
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
// distinguishes a deliberate page flick from an ordinary map pan.
final class PagerScrollView: UIScrollView {
    var onLayout: (() -> Void)?
    var pagingAllowed = true
    weak var mapQuickZoom: UIGestureRecognizer?
    weak var mapCanvas: UIView?
    weak var categoryReorder: UILongPressGestureRecognizer?

    override func layoutSubviews() { super.layoutSubviews(); onLayout?() }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === panGestureRecognizer else { return super.gestureRecognizerShouldBegin(gestureRecognizer) }
        guard pagingAllowed, panGestureRecognizer.numberOfTouches == 1, bounds.width > 0 else { return false }
        if mapQuickZoom?.state == .began || mapQuickZoom?.state == .changed { return false }
        // A reordered card can move away from the original hit view.
        if categoryReorder?.state == .began || categoryReorder?.state == .changed { return false }
        let velocity = panGestureRecognizer.velocity(in: self)
        let showingSidebar = contentOffset.x < bounds.width / 2
        guard showingSidebar || velocity.x > 0 else { return false }

        // Classify the originating control even if the finger has already
        // crossed a view boundary when the pan reaches its recognition slop.
        let current = panGestureRecognizer.location(in: self)
        let translation = panGestureRecognizer.translation(in: self)
        let location = CGPoint(x: current.x - translation.x, y: current.y - translation.y)
        let hitView = hitTest(location, with: nil)
        let isMapTouch = mapCanvas.map { canvas in hitView?.isDescendant(of: canvas) ?? false } ?? true
        var ancestor = hitView
        while let view = ancestor, view !== self {
            if view !== mapCanvas, view.gestureRecognizers?.contains(where: {
                $0 is UILongPressGestureRecognizer && ($0.state == .began || $0.state == .changed)
            }) == true { return false }
            ancestor = view.superview
            if showingSidebar { continue }
            if view is UITabBar || view.subviews.contains(where: { $0 is UITabBar })
                || view is UISlider || view is UISwitch
                || (view.isFirstResponder && view is UITextInput) { return false }
            if let search = view as? UISearchBar, search.searchTextField.isFirstResponder { return false }
            if let scroll = view as? UIScrollView, scroll.isScrollEnabled,
               scroll.contentSize.width > scroll.bounds.width + 1 { return false }
        }

        if showingSidebar {
            return velocity.x < 0 && -velocity.x >= 1.5 * abs(velocity.y)
                && super.gestureRecognizerShouldBegin(gestureRecognizer)
        }
        let slope: CGFloat = isMapTouch ? 1.9 : 1.6
        guard velocity.x >= slope * abs(velocity.y) else { return false }
        if isMapTouch, location.x - contentOffset.x > 24, velocity.x < 450 { return false }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }
}

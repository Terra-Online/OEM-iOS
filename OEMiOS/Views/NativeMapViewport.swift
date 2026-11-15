import SwiftUI
import UIKit

struct MapCamera: Equatable {
    let size: CGSize
    let origin: CGPoint
    let factor: Double
    var overdragged: Bool = false
}

struct NativeMapViewport<Content: View>: UIViewControllerRepresentable {
    @Environment(MapState.self) private var map
    @Environment(LocatorState.self) private var locator
    @Environment(\.locale) private var locale
    @Environment(\.layoutDirection) private var direction
    @Environment(\.colorScheme) private var scheme
    @Binding var scale: CGFloat
    let recenterToken: Int
    @ViewBuilder let content: (MapCamera) -> Content

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIViewController(context: Context) -> UIViewController { context.coordinator.controller }
    func updateUIViewController(_ uiViewController: UIViewController, context: Context) { context.coordinator.update(self) }
    static func dismantleUIViewController(_ uiViewController: UIViewController, coordinator: Coordinator) {
        coordinator.dispose()
    }

    @MainActor final class Coordinator: NSObject, UIScrollViewDelegate {
        fileprivate let scroll = Canvas()
        let controller = UIViewController()
        private let world = World()
        private let host = UIHostingController(rootView: AnyView(EmptyView()))
        private var parent: NativeMapViewport
        private var coverage: MapCoverage?
        private var extent = CGRect.zero
        private var key = ""
        private var revision = -1
        private var resetToken: Int?
        private var observedScale: CGFloat
        private var pendingScale: CGFloat?
        private var pendingScaleGeneration = 0
        private var publicationScheduled = false
        private var alive = true
        private var applying = false
        private var lastSize = CGSize.zero
        private var center = CGPoint.zero
        // Admission affects presentation only; UIKit retains its gesture and spring state.
        private var cameraBias = CGPoint.zero
        private var cachedDomain: MapCoverage.Domain?
        private var domainFactor: CGFloat = 0
        private var domainSize = CGSize.zero
        private var renderedCamera: MapCamera?
        private var renderedLocale: Locale?
        private var renderedDirection: LayoutDirection?
        private var renderedScheme: ColorScheme?
        private var pending: Navigation?
        private var animateNavigation = false
        private var quickAnchor = CGPoint.zero
        private var quickScreen = CGPoint.zero
        private var quickStartPoint = CGPoint.zero
        private var quickStartY: CGFloat = 0
        private var quickFactor: CGFloat = 1
        private var quickMoved = false
        private var quickZooming = false
        private var programmaticZoom = false
        fileprivate var generation = 0
        private lazy var quick = UILongPressGestureRecognizer(target: self, action: #selector(quickZoom(_:)))

        private enum Navigation {
            case initial
            case saved(MapState.Viewport)
            case target(MapState.CameraTarget)
            case camera(CGPoint, CGFloat)
        }

        init(_ parent: NativeMapViewport) {
            self.parent = parent
            observedScale = parent.scale
            super.init()
            controller.view = scroll
            scroll.delegate = self
            scroll.backgroundColor = .clear
            scroll.contentInsetAdjustmentBehavior = .never
            scroll.showsHorizontalScrollIndicator = false
            scroll.showsVerticalScrollIndicator = false
            scroll.scrollsToTop = false
            scroll.bounces = true
            scroll.bouncesZoom = true
            scroll.alwaysBounceHorizontal = true
            scroll.alwaysBounceVertical = true
            scroll.decelerationRate = .normal
            scroll.isMultipleTouchEnabled = true
            world.isMultipleTouchEnabled = true
            scroll.addSubview(world)
            host.safeAreaRegions = []
            host.view.backgroundColor = .clear
            host.view.isOpaque = false
            host.view.isMultipleTouchEnabled = true
            controller.addChild(host)
            world.addSubview(host.view)
            host.didMove(toParent: controller)
            world.viewportContent = host.view
            quick.numberOfTapsRequired = 1
            quick.minimumPressDuration = 0
            quick.delaysTouchesEnded = true
            scroll.addGestureRecognizer(quick)
            scroll.quickZoomRecognizer = quick
            scroll.pinchGestureRecognizer?.addTarget(self, action: #selector(pinchEnded(_:)))
            // UIKit recognizes the first tap and second press. The same touch
            // either drags to zoom or finishes as an ordinary double tap.
            scroll.panGestureRecognizer.require(toFail: quick)
            scroll.onLayout = { [weak self] in self?.layout() }
            update(parent)
        }

        func update(_ parent: NativeMapViewport) {
            guard alive else { return }
            self.parent = parent
            let nextKey = "\(parent.map.region)/\(parent.map.tileSource)/\(parent.map.layer)"
            let regionChanged = key.split(separator: "/").first.map(String.init) != parent.map.region
            let changedCoverage = nextKey != key
            let reset = resetToken != nil && resetToken != parent.recenterToken
            let movedCamera = revision != parent.map.cameraRevision
            let externalScale = abs(parent.scale - observedScale) > 0.00001
            observedScale = parent.scale
            resetToken = parent.recenterToken
            revision = parent.map.cameraRevision

            if changedCoverage {
                if regionChanged, let owner = key.split(separator: "/").first.map(String.init),
                   let previous = coverage, let metadata = parent.map.catalog.regions[owner], lastSize != .zero {
                    let factor = max(1, min(scroll.zoomScale, previous.maximumScale * 4))
                    let resting = previous.domain(viewport: scroll.bounds.size, factor: factor).rest(center)
                    let savedOffset = CGSize(width: (metadata.initialCenter.lng - resting.x) * factor,
                                             height: (-metadata.initialCenter.lat - resting.y) * factor + scroll.bounds.height * 0.07)
                    let state = parent.map
                    // This snapshot belongs to the departing region even when a
                    // newer camera generation starts before the queued write runs.
                    DispatchQueue.main.async { state.saveViewport(scale: factor / 4, offset: savedOffset, in: owner) }
                }
                generation += 1
                stop()
                key = nextKey
                cachedDomain = nil
                renderedCamera = nil
                coverage = MapCoverage.load(region: parent.map.region,
                                            source: parent.map.tileSource,
                                            layer: parent.map.layer)
                if regionChanged {
                    if let target = parent.map.cameraTarget, target.region == parent.map.region {
                        pending = .target(target)
                    } else if let saved = parent.map.viewports[parent.map.region] {
                        pending = .saved(saved)
                    } else { pending = .initial }
                } else { pending = .camera(center, scroll.zoomScale / 4) }
                animateNavigation = false
                prepareWorld()
            }
            if reset { stop(); pending = .initial; animateNavigation = false }
            else if movedCamera, let target = parent.map.cameraTarget, target.region == parent.map.region {
                stop()
                pending = .target(target)
                animateNavigation = !changedCoverage && lastSize != .zero && !UIAccessibility.isReduceMotionEnabled
            } else if externalScale && !regionChanged && !reset && pending == nil {
                stop()
                let factor = clampedScale(parent.scale) * 4
                let y = center.y + scroll.bounds.height * 0.07 * (1 / factor - 1 / max(1, scroll.zoomScale))
                pending = .camera(CGPoint(x: center.x, y: y), factor / 4)
                animateNavigation = false
            }
            layout()
        }

        func dispose() {
            alive = false
            stop()
            pendingScale = nil
            scroll.pinchGestureRecognizer?.removeTarget(self, action: #selector(pinchEnded(_:)))
            scroll.delegate = nil
            scroll.onLayout = nil
            host.willMove(toParent: nil)
            host.view.removeFromSuperview()
            host.removeFromParent()
        }

        private func prepareWorld() {
            guard let coverage else { return }
            extent = coverage.extent
            if extent.isEmpty {
                // A missing manifest must still produce a usable finite scroll canvas.
                let initial = initialPoint
                extent = CGRect(x: initial.x - 20_000, y: initial.y - 20_000, width: 40_000, height: 40_000)
            }
            applying = true
            scroll.minimumZoomScale = 1
            scroll.maximumZoomScale = max(1, coverage.maximumScale * 4)
            scroll.setZoomScale(min(scroll.maximumZoomScale, max(1, scroll.zoomScale)), animated: false)
            world.bounds = CGRect(origin: .zero, size: extent.size)
            world.center = CGPoint(x: extent.width * scroll.zoomScale / 2, y: extent.height * scroll.zoomScale / 2)
            scroll.contentSize = CGSize(width: extent.width * scroll.zoomScale, height: extent.height * scroll.zoomScale)
            applying = false
        }

        private var initialPoint: CGPoint {
            guard let region = parent.map.catalog.regions[parent.map.region] else { return .zero }
            return CGPoint(x: region.initialCenter.lng, y: -region.initialCenter.lat)
        }

        private func clampedScale(_ scale: CGFloat) -> CGFloat {
            min(max(0.25, scale), max(0.25, coverage?.maximumScale ?? 4))
        }

        private func domain(_ factor: CGFloat? = nil) -> MapCoverage.Domain? {
            let factor = factor ?? scroll.zoomScale
            if cachedDomain == nil || domainFactor != factor || domainSize != scroll.bounds.size {
                cachedDomain = coverage?.domain(viewport: scroll.bounds.size, factor: factor)
                domainFactor = factor
                domainSize = scroll.bounds.size
            }
            return cachedDomain
        }

        private func layout() {
            guard alive, !applying, scroll.bounds.width > 0, scroll.bounds.height > 0, coverage != nil else { return }
            let resized = lastSize != scroll.bounds.size
            lastSize = scroll.bounds.size
            if let pending {
                self.pending = nil
                let scale: CGFloat
                let destination: CGPoint
                switch pending {
                case .initial:
                    scale = clampedScale(pow(2, parent.map.catalog.regions[parent.map.region]?.initialZoom ?? 2) / 4)
                    destination = CGPoint(x: initialPoint.x, y: initialPoint.y + lastSize.height * 0.07 / (scale * 4))
                case .saved(let saved):
                    let originalScale = saved.scale.isFinite && saved.scale > 0 ? saved.scale : 1
                    scale = clampedScale(originalScale)
                    destination = CGPoint(x: initialPoint.x - saved.x / (originalScale * 4),
                                          y: initialPoint.y + lastSize.height * 0.07 / (scale * 4) - saved.y / (originalScale * 4))
                case .target(let target):
                    scale = clampedScale(target.zoom.map { pow(2, $0) / 4 } ?? scroll.zoomScale / 4)
                    destination = CGPoint(x: target.x, y: target.y + lastSize.height * 0.07 / (scale * 4))
                case .camera(let point, let requested):
                    scale = clampedScale(requested)
                    destination = point
                }
                if animateNavigation { navigate(to: destination, scale: scale) }
                else { move(to: destination, scale: scale); settle() }
                animateNavigation = false
            } else if resized {
                stop()
                move(to: center, scale: clampedScale(scroll.zoomScale / 4))
                settle()
            } else { render() }
        }

        private func updateInsets() {
            guard let domain = domain(), !domain.restingExtent.isEmpty else { scroll.contentInset = .zero; return }
            let resting = domain.restingExtent
            let factor = scroll.zoomScale
            let inset = UIEdgeInsets(top: scroll.bounds.height / 2 - (resting.minY - extent.minY) * factor,
                                     left: scroll.bounds.width / 2 - (resting.minX - extent.minX) * factor,
                                     bottom: (resting.maxY - extent.maxY) * factor + scroll.bounds.height / 2,
                                     right: (resting.maxX - extent.maxX) * factor + scroll.bounds.width / 2)
            let old = scroll.contentInset
            if max(abs(old.top - inset.top), abs(old.left - inset.left),
                   abs(old.bottom - inset.bottom), abs(old.right - inset.right)) > 0.5 {
                scroll.contentInset = inset
            }
        }

        private func cameraCenter(_ offset: CGPoint? = nil) -> CGPoint {
            let offset = offset ?? scroll.contentOffset
            return CGPoint(x: extent.minX + (offset.x + scroll.bounds.width / 2) / scroll.zoomScale,
                           y: extent.minY + (offset.y + scroll.bounds.height / 2) / scroll.zoomScale)
        }

        private func offset(for center: CGPoint) -> CGPoint {
            CGPoint(x: (center.x - extent.minX) * scroll.zoomScale - scroll.bounds.width / 2,
                    y: (center.y - extent.minY) * scroll.zoomScale - scroll.bounds.height / 2)
        }

        private func move(to requested: CGPoint, scale: CGFloat) {
            applying = true
            scroll.setZoomScale(clampedScale(scale) * 4, animated: false)
            updateInsets()
            center = domain()?.rest(requested) ?? requested
            cameraBias = .zero
            scroll.setContentOffset(offset(for: center), animated: false)
            applying = false
            render()
        }

        private func navigate(to requested: CGPoint, scale: CGFloat) {
            applying = true
            cameraBias = .zero
            scroll.setContentOffset(offset(for: center), animated: false)
            applying = false
            let factor = clampedScale(scale) * 4
            let destination = domain(factor)?.rest(requested) ?? requested
            programmaticZoom = true
            if abs(factor - scroll.zoomScale) < 0.00001 {
                let target = offset(for: destination)
                if distance(target, scroll.contentOffset) < 0.5 { programmaticZoom = false; settle() }
                else { scroll.setContentOffset(target, animated: true) }
            } else {
                let size = CGSize(width: scroll.bounds.width / factor, height: scroll.bounds.height / factor)
                let rect = CGRect(x: destination.x - extent.minX - size.width / 2,
                                  y: destination.y - extent.minY - size.height / 2,
                                  width: size.width, height: size.height)
                scroll.zoom(to: rect, animated: true)
            }
        }

        private func stop(cancelQuick: Bool = true) {
            generation += 1
            pendingScale = nil
            applying = true
            if cancelQuick && (quick.state == .began || quick.state == .changed) {
                quick.isEnabled = false
                quick.isEnabled = true
            }
            if #available(iOS 17.4, *) { scroll.stopScrollingAndZooming() }
            else {
                scroll.setZoomScale(scroll.zoomScale, animated: false)
                scroll.setContentOffset(scroll.contentOffset, animated: false)
            }
            programmaticZoom = false
            quickZooming = false
            applying = false
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { world }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            generation += 1
            programmaticZoom = false
            parent.locator.detach()
        }
        func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
            if let pinch = scroll.pinchGestureRecognizer, pinch.state == .began || pinch.state == .changed {
                generation += 1
                programmaticZoom = false
                parent.locator.detach()
            }
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) { changed() }
        func scrollViewDidScroll(_ scrollView: UIScrollView) { changed() }

        private func changed() {
            guard alive, !applying, pending == nil, coverage != nil, scroll.bounds.width > 0 else { return }
            let raw = cameraCenter()
            let requested = CGPoint(x: raw.x - cameraBias.x, y: raw.y - cameraBias.y)
            center = domain()?.zoom(from: center, requested: requested) ?? requested
            // Remember only rejected displacement. The very next reversed delta
            // moves the camera without changing contentOffset or recognizer baselines.
            cameraBias = CGPoint(x: raw.x - center.x, y: raw.y - center.y)
            render()
        }

        func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint,
                                      targetContentOffset: UnsafeMutablePointer<CGPoint>) {
            let raw = cameraCenter(targetContentOffset.pointee)
            let target = CGPoint(x: raw.x - cameraBias.x, y: raw.y - cameraBias.y)
            let admitted = domain()?.pan(from: center, requested: target, elastic: false) ?? target
            let resting = domain()?.rest(admitted) ?? admitted
            targetContentOffset.pointee = offset(for: CGPoint(x: resting.x + cameraBias.x, y: resting.y + cameraBias.y))
        }
        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate { settle() }
        }
        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { settle() }
        func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) { programmaticZoom = false; settle() }
        func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
            programmaticZoom = false
            if !quickZooming { settle() }
        }

        private func settle() {
            guard alive, !applying, pending == nil, scroll.bounds.width > 0, !scroll.isDragging,
                  !scroll.isDecelerating, !scroll.isZooming, !quickZooming else { return }
            let resting = domain()?.rest(center) ?? center
            if distance(resting, center) * scroll.zoomScale > 0.5 {
                let target = CGPoint(x: resting.x + cameraBias.x, y: resting.y + cameraBias.y)
                scroll.setContentOffset(offset(for: target), animated: !UIAccessibility.isReduceMotionEnabled)
                if !UIAccessibility.isReduceMotionEnabled { return }
            }
            center = resting
            // Rebase only at rest, with delegate admission suppressed. During a
            // pinch, changing insets can make UIKit correct the offset repeatedly.
            applying = true
            updateInsets()
            cameraBias = .zero
            scroll.setContentOffset(offset(for: center), animated: false)
            applying = false
            render()
            let factor = scroll.zoomScale
            let initial = initialPoint
            let savedOffset = CGSize(width: (initial.x - center.x) * factor,
                                     height: (initial.y - center.y) * factor + scroll.bounds.height * 0.07)
            let generation = generation
            let region = parent.map.region
            DispatchQueue.main.async { [weak self] in
                guard let self, self.alive, self.generation == generation, self.parent.map.region == region,
                      self.pending == nil, !self.scroll.isDragging, !self.scroll.isDecelerating,
                      !self.scroll.isZooming, !self.quickZooming, !self.programmaticZoom else { return }
                self.parent.map.saveViewport(scale: factor / 4, offset: savedOffset)
            }
        }

        private func render() {
            guard alive, scroll.bounds.width > 0, scroll.bounds.height > 0 else { return }
            let factor = scroll.zoomScale
            // Keep every content hit inside UIKit's zooming hierarchy while
            // cancelling its visual scale so marker artwork stays screen-sized.
            host.view.transform = CGAffineTransform(scaleX: 1 / factor, y: 1 / factor)
            host.view.bounds = CGRect(origin: .zero, size: scroll.bounds.size)
            host.view.center = scroll.convert(CGPoint(x: scroll.bounds.midX, y: scroll.bounds.midY), to: world)
            let resting = domain()?.rest(center) ?? center
            let overdragged = max(abs(center.x - resting.x), abs(center.y - resting.y)) * factor > 1
            let camera = MapCamera(size: scroll.bounds.size,
                                   origin: CGPoint(x: scroll.bounds.width / 2 - center.x * factor,
                                                   y: scroll.bounds.height / 2 - center.y * factor), factor: factor,
                                   overdragged: overdragged)
            if renderedCamera != camera || renderedLocale != parent.locale || renderedDirection != parent.direction
                || renderedScheme != parent.scheme {
                renderedCamera = camera
                renderedLocale = parent.locale
                renderedDirection = parent.direction
                renderedScheme = parent.scheme
                host.rootView = AnyView(parent.content(camera)
                    .environment(parent.map).environment(parent.locator)
                    .environment(\.locale, parent.locale).environment(\.layoutDirection, parent.direction)
                    .environment(\.colorScheme, parent.scheme))
            }
            pendingScale = clampedScale(factor / 4)
            pendingScaleGeneration = generation
            guard !publicationScheduled else { return }
            publicationScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self, self.alive else { return }
                self.publicationScheduled = false
                guard self.generation == self.pendingScaleGeneration, let scale = self.pendingScale else { return }
                self.observedScale = scale
                if abs(self.parent.scale - scale) > 0.00001 { self.parent.scale = scale }
            }
        }

        @objc private func quickZoom(_ gesture: UILongPressGestureRecognizer) {
            guard alive else { return }
            switch gesture.state {
            case .began:
                stop(cancelQuick: false)
                parent.locator.detach()
                quickZooming = true
                applying = true
                cameraBias = .zero
                scroll.setContentOffset(offset(for: center), animated: false)
                applying = false
                quickFactor = scroll.zoomScale
                let point = gesture.location(in: scroll)
                quickAnchor = CGPoint(x: extent.minX + point.x / quickFactor, y: extent.minY + point.y / quickFactor)
                quickScreen = CGPoint(x: point.x - scroll.contentOffset.x, y: point.y - scroll.contentOffset.y)
                quickStartPoint = gesture.location(in: scroll.window)
                quickStartY = quickStartPoint.y
                quickMoved = false
            case .changed:
                let currentPoint = gesture.location(in: scroll.window)
                quickMoved = quickMoved || distance(currentPoint, quickStartPoint) > 4
                guard quickMoved else { return }
                let currentY = currentPoint.y
                let delta = currentY - quickStartY
                let factor = min(scroll.maximumZoomScale, max(scroll.minimumZoomScale, quickFactor * exp(-delta / 180)))
                applying = true
                scroll.setZoomScale(factor, animated: false)
                updateInsets()
                let candidate = CGPoint(x: quickAnchor.x + (scroll.bounds.width / 2 - quickScreen.x) / factor,
                                        y: quickAnchor.y + (scroll.bounds.height / 2 - quickScreen.y) / factor)
                center = domain()?.zoom(from: center, requested: candidate) ?? candidate
                cameraBias = .zero
                scroll.contentOffset = offset(for: center)
                // Rebase at the admitted camera so reversing at a zoom limit or
                // coverage wall responds without undoing an accumulated overshoot.
                quickFactor = factor
                quickStartY = currentY
                quickAnchor = CGPoint(x: center.x + (quickScreen.x - scroll.bounds.width / 2) / factor,
                                      y: center.y + (quickScreen.y - scroll.bounds.height / 2) / factor)
                applying = false
                render()
            case .ended:
                quickZooming = false
                if quickMoved { settle() }
                else { zoom(at: gesture.location(in: world)) }
            case .cancelled, .failed:
                quickZooming = false
                settle()
            default: break
            }
        }

        @objc private func pinchEnded(_ gesture: UIPinchGestureRecognizer) {
            guard gesture.state == .ended, !UIAccessibility.isReduceMotionEnabled else { return }
            let velocity = gesture.velocity
            guard velocity.isFinite, abs(velocity) > 0.35 else { return }
            let point = gesture.location(in: scroll)
            let screen = CGPoint(x: point.x - scroll.contentOffset.x, y: point.y - scroll.contentOffset.y)
            let generation = generation
            DispatchQueue.main.async { [weak self] in
                guard let self, self.alive, self.generation == generation, !self.scroll.isZooming,
                      !self.scroll.isDragging, !self.scroll.isDecelerating, !self.quickZooming, !self.programmaticZoom,
                      self.distance(self.domain()?.rest(self.center) ?? self.center, self.center) * self.scroll.zoomScale <= 0.5 else { return }
                let factor = self.scroll.zoomScale
                guard factor >= self.scroll.minimumZoomScale, factor <= self.scroll.maximumZoomScale else { return }
                let target = min(self.scroll.maximumZoomScale, max(self.scroll.minimumZoomScale,
                    factor * exp(min(0.22, max(-0.22, velocity * 0.08)))))
                guard abs(log(target / factor)) > 0.01 else { return }
                // Preserve the pinch's screen anchor while UIKit animates the tail.
                let anchor = CGPoint(x: self.center.x + (screen.x - self.scroll.bounds.width / 2) / factor,
                                     y: self.center.y + (screen.y - self.scroll.bounds.height / 2) / factor)
                let destination = CGPoint(x: anchor.x + (self.scroll.bounds.width / 2 - screen.x) / target,
                                          y: anchor.y + (self.scroll.bounds.height / 2 - screen.y) / target)
                self.navigate(to: destination, scale: target / 4)
            }
        }

        private func zoom(at point: CGPoint) {
            stop()
            let factor = min(scroll.maximumZoomScale, scroll.zoomScale * 2)
            guard factor > scroll.zoomScale + 0.00001 else { settle(); return }
            let rect = CGRect(x: point.x - scroll.bounds.width / factor / 2,
                              y: point.y - scroll.bounds.height / factor / 2,
                              width: scroll.bounds.width / factor, height: scroll.bounds.height / factor)
            programmaticZoom = true
            scroll.zoom(to: rect, animated: !UIAccessibility.isReduceMotionEnabled)
            if UIAccessibility.isReduceMotionEnabled { programmaticZoom = false; settle() }
        }

        private func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }

    }

    fileprivate final class Canvas: UIScrollView {
        var onLayout: (() -> Void)?
        weak var quickZoomRecognizer: UIGestureRecognizer?
        private weak var registeredPager: PagerScrollView?
        override func layoutSubviews() { super.layoutSubviews(); onLayout?() }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            var ancestor = superview
            while let view = ancestor {
                if let pager = view as? PagerScrollView {
                    guard registeredPager !== pager else { return }
                    // Resolve double-tap/press zoom first, then a deliberate
                    // page flick, then ordinary map panning. Pinch stays native.
                    if let quickZoomRecognizer { pager.panGestureRecognizer.require(toFail: quickZoomRecognizer) }
                    panGestureRecognizer.require(toFail: pager.panGestureRecognizer)
                    registeredPager = pager
                    return
                }
                ancestor = view.superview
            }
        }
    }

    private final class World: UIView {
        weak var viewportContent: UIView?

        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
            if super.point(inside: point, with: event) { return true }
            // Native insets and bounce may put the pinned viewport outside the
            // tile plane. The scroll view still clips hits to its own viewport.
            guard let viewportContent else { return false }
            return viewportContent.bounds.contains(convert(point, to: viewportContent))
        }
    }
}

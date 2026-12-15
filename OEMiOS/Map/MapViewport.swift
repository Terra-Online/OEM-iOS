import SwiftUI
import UIKit

fileprivate struct PinchInput {
    let factor: CGFloat
    let span: CGFloat
    let anchor: CGPoint
    let screen: CGPoint

    init(factor: CGFloat, span: CGFloat, anchor: CGPoint, screen: CGPoint) {
        self.factor = factor
        self.span = span.isFinite && span >= 4 ? span : 0
        self.anchor = anchor
        self.screen = screen
    }

    func requestedFactor(contactCount: Int, contactSpan: CGFloat, gestureScale: CGFloat? = nil) -> CGFloat? {
        guard contactCount >= 2 else { return nil }
        let ratio = span > 0 ? contactSpan / span : gestureScale ?? 0
        let requested = factor * ratio
        return requested.isFinite && requested > 0 ? requested : nil
    }
}

fileprivate struct ScaleObservation {
    static let changeTolerance: CGFloat = 0.00001
    private static let echoTolerance: CGFloat = 0.00005
    private static let echoLifetime: TimeInterval = 0.25
    private var observedScale: CGFloat
    private var lastReceivedParentScale: CGFloat
    private var recentPublishedScales: [(scale: CGFloat, expires: TimeInterval)] = []

    init(_ scale: CGFloat) {
        observedScale = scale
        lastReceivedParentScale = scale
    }

    mutating func receive(_ scale: CGFloat, at time: TimeInterval, acceptsExternal: Bool) -> Bool {
        guard scale.isFinite, abs(scale - lastReceivedParentScale) > Self.changeTolerance else { return false }
        lastReceivedParentScale = scale
        var echoed = abs(scale - observedScale) <= Self.echoTolerance
        recentPublishedScales.removeAll {
            if $0.expires < time { return true }
            guard abs(scale - $0.scale) <= Self.echoTolerance else { return false }
            echoed = true
            return true
        }
        guard acceptsExternal, !echoed else { return false }
        observedScale = scale
        recentPublishedScales.removeAll()
        return true
    }

    mutating func publish(_ scale: CGFloat, at time: TimeInterval) {
        // SwiftUI can still deliver the value that this write superseded,
        // including the original binding value before the viewport's first write.
        let previous = observedScale
        recentPublishedScales.removeAll { $0.expires < time || abs($0.scale - previous) <= Self.echoTolerance }
        recentPublishedScales.append((previous, time + Self.echoLifetime))
        observedScale = scale
    }
}

struct MapViewport<Content: View>: UIViewControllerRepresentable {
    @Environment(MapState.self) private var map
    @Environment(LocatorState.self) private var locator
    @Environment(\.locale) private var locale
    @Environment(\.layoutDirection) private var direction
    @Environment(\.colorScheme) private var scheme
    @Binding var scale: CGFloat
    @Binding var overdragged: Bool
    let recenterToken: Int
    let cameraRevision: Int
    @ViewBuilder let content: (MapPresentation) -> Content

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIViewController(context: Context) -> UIViewController { context.coordinator.controller }
    func updateUIViewController(_ uiViewController: UIViewController, context: Context) { context.coordinator.update(self) }
    static func dismantleUIViewController(_ uiViewController: UIViewController, coordinator: Coordinator) {
        coordinator.dispose()
    }

    @MainActor final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        fileprivate let canvas = Canvas()
        let controller = UIViewController()
        private let host = UIHostingController(rootView: AnyView(EmptyView()))
        private var parent: MapViewport
        private var motion = MapMotion()
        private var center: CGPoint { motion.center }
        private var presentation: MapPresentation?
        private var coverage: MapCoverage?
        private var key = ""
        private var motionCoverageKey: String?
        private var preparingKey: String?
        private var savedDepartureKey: String?
        private var coverageTask: Task<Void, Never>?
        private var revision = -1
        private var resetToken: Int?
        private var scaleObservation: ScaleObservation
        private var pendingScale: CGFloat?
        private var pendingOverdragged = false
        private var pendingScaleGeneration = 0
        private var publicationScheduled = false
        private var alive = true
        private var applying = false
        private var lastSize = CGSize.zero
        private var renderedOwner: ObjectIdentifier?
        private var renderedLocator: ObjectIdentifier?
        private var renderedLocale: Locale?
        private var renderedDirection: LayoutDirection?
        private var renderedScheme: ColorScheme?
        private var pending: Navigation?
        private var animateNavigation = false
        private var animation: CADisplayLink?
        private var anchor = CGPoint.zero
        private var previewPinch = false
        private var pinchInput: PinchInput?
        private var quickPoint = CGPoint.zero
        private var quickStartY: CGFloat = 0
        private var quickFactor: CGFloat = 1
        private var quickMoved = false
        private var quickOwnsSequence = false
        private var multipleTouches = false
        private var continuingPan = false
        private var lastContact = CGPoint.zero
        fileprivate var generation = 0
        private lazy var quick = UILongPressGestureRecognizer(target: self, action: #selector(quickZoom(_:)))
        private enum Navigation { case initial, saved(MapState.Viewport), target(MapState.CameraTarget), camera(CGPoint, CGFloat) }
        #if DEBUG
        private var panBenchmark: PanBenchmark?
        private var benchmarkStarted = false
        private var benchmarkPreparing = false
        private var restoreBenchmarkRegion: (@MainActor @Sendable () -> Void)?
        private var benchmarkReturnRegion: String?
        private var benchmarkActive = false
        private var touchTime = 0.0
        private var moveTime = 0.0
        private var responseMs = 0.0
        private var dispatchMs = 0.0
        private let pointer = CAShapeLayer()
        private var recognitionMs = 0.0
        private var computeMs = 0.0
        private var releaseTime = 0.0
        private var returnMs = 0.0
        private var returnDurationMs = 0.0
        private var interruptions = 0
        private var inertiaInterruptions = 0
        private var returnInterruptions = 0
        private var blankAtTouch = false
        private var contactSerial = 0
        private var pinchRecognitionMs = 0.0
        private var pinchInputFactor: CGFloat = 1
        private var requestedPoint = CGPoint.zero
        #endif

        init(_ parent: MapViewport) {
            self.parent = parent
            scaleObservation = ScaleObservation(parent.scale)
            super.init()
            #if DEBUG
            MapPanProbe.record("hostingCreation", seconds: 0)
            #endif
            controller.view = canvas
            NotificationCenter.default.addObserver(self, selector: #selector(appInactive), name: UIApplication.willResignActiveNotification, object: nil)
            canvas.backgroundColor = .clear
            canvas.isOpaque = false
            canvas.clipsToBounds = true
            canvas.isMultipleTouchEnabled = true
            host.safeAreaRegions = []
            host.view.backgroundColor = .clear
            host.view.isOpaque = false
            controller.addChild(host)
            canvas.addSubview(host.view)
            host.didMove(toParent: controller)
            canvas.pan.addTarget(self, action: #selector(pan(_:)))
            canvas.pinch.addTarget(self, action: #selector(pinch(_:)))
            canvas.pan.delegate = self
            canvas.pinch.delegate = self
            quick.numberOfTapsRequired = 1
            quick.minimumPressDuration = 0
            quick.allowableMovement = 3
            quick.delaysTouchesEnded = true
            canvas.addGestureRecognizer(quick)
            canvas.quickZoomRecognizer = quick
            canvas.onLayout = { [weak self] in self?.layout() }
            canvas.onAccessibilityScroll = { [weak self] direction in
                guard let self else { return false }
                var delta = CGPoint.zero
                switch direction {
                case .left, .previous: delta.x = -self.canvas.bounds.width * 0.7
                case .right, .next: delta.x = self.canvas.bounds.width * 0.7
                case .up: delta.y = -self.canvas.bounds.height * 0.7
                case .down: delta.y = self.canvas.bounds.height * 0.7
                @unknown default: return false
                }
                self.parent.locator.detach()
                self.navigate(to: CGPoint(x: self.center.x + delta.x / self.motion.factor, y: self.center.y + delta.y / self.motion.factor), scale: self.motion.factor / 4)
                UIAccessibility.post(notification: .pageScrolled, argument: nil)
                return true
            }
            canvas.onContact = { [weak self] count, point, began, time in self?.contact(count: count, point: point, began: began, time: time) }
            #if DEBUG
            if LaunchOptions.value("--gesture-region=") != nil {
                canvas.isAccessibilityElement = true
                canvas.accessibilityIdentifier = "map.viewport"
                pointer.bounds = CGRect(x: 0, y: 0, width: 12, height: 12)
                pointer.path = CGPath(ellipseIn: pointer.bounds, transform: nil)
                pointer.fillColor = UIColor.magenta.cgColor
                pointer.isHidden = true
                pointer.zPosition = 100
                canvas.layer.addSublayer(pointer)
            }
            #endif
            update(parent)
        }

        func update(_ parent: MapViewport, prepared: (key: String, coverage: MapCoverage)? = nil) {
            guard alive else { return }
            self.parent = parent
            let nextKey = tileSelection.key
            let regionChanged = key.split(separator: "/").first.map(String.init) != parent.map.region
            let changedCoverage = nextKey != key
            var nextCoverage: MapCoverage?
            if changedCoverage {
                nextCoverage = prepared?.key == nextKey ? prepared?.coverage : MapCoverage.cachedCoverage(for: nextKey)
                if nextCoverage == nil {
                    stageDestination()
                    prepareCoverage(key: nextKey)
                    return
                }
            }
            if preparingKey != nil {
                coverageTask?.cancel()
                coverageTask = nil
                preparingKey = nil
                canvas.isUserInteractionEnabled = true
            }
            let reset = resetToken != nil && resetToken != parent.recenterToken
            let target = revision != parent.cameraRevision && parent.map.cameraTarget?.region == parent.map.region
                ? parent.map.cameraTarget : nil
            let scale = parent.scale
            let recognizers: [UIGestureRecognizer] = [canvas.pan, canvas.pinch, quick]
            let acceptsExternal = !changedCoverage && !reset && target == nil && pending == nil
                && canvas.contactCount == 0 && motion.phase == .idle && !publicationScheduled
                && !recognizers.contains { $0.state == .began || $0.state == .changed }
            let externalScale = scaleObservation.receive(scale, at: CACurrentMediaTime(), acceptsExternal: acceptsExternal)
            resetToken = parent.recenterToken
            revision = parent.cameraRevision

            if let nextCoverage {
                if regionChanged { saveDepartingViewport() }
                generation += 1
                let tracking = !regionChanged && !reset && target == nil
                    && (motion.phase == .dragging || motion.phase == .pinching)
                    && motion.factor <= nextCoverage.maximumScale * 4
                if !tracking { stop() }
                key = nextKey
                coverage = nextCoverage
                savedDepartureKey = nil
                if tracking {
                    let previous = center
                    motion.configure(coverage: nextCoverage, size: canvas.bounds.size)
                    motionCoverageKey = key
                    if center != previous, let pinchInput { capturePinch(at: pinchInput.screen) }
                    render()
                    return
                }
                if regionChanged {
                    if let target = parent.map.cameraTarget, target.region == parent.map.region {
                        pending = .target(target)
                    } else if let saved = parent.map.viewports[parent.map.region] {
                        pending = .saved(saved)
                    } else { pending = .initial }
                } else { pending = .camera(center, motion.factor / 4) }
                animateNavigation = false
            }
            if reset { stop(); pending = .initial; animateNavigation = false }
            else if let target {
                stop()
                pending = .target(target)
                animateNavigation = !changedCoverage && lastSize != .zero && !UIAccessibility.isReduceMotionEnabled
            } else if externalScale {
                stop()
                let factor = clampedScale(scale) * 4
                let y = center.y + canvas.bounds.height * 0.07 * (1 / factor - 1 / max(1, motion.factor))
                pending = .camera(CGPoint(x: center.x, y: y), factor / 4)
                animateNavigation = false
            }
            layout()
            #if DEBUG
            if regionChanged, parent.map.region == benchmarkReturnRegion { benchmarkReturnRegion = nil }
            #endif
        }

        private var tileSelection: MapTileSelection {
            MapTileSelection(region: parent.map.region, source: parent.map.tileSource, layer: parent.map.layer)
        }

        private func stageDestination() {
            let size = canvas.bounds.size
            guard let presentation, size.width > 0, size.height > 0 else { return }
            let selection = tileSelection
            let maximum = MapCoverage.maximumScale(region: selection.region, source: selection.source, layer: selection.layer)
            let regionChanged = presentation.region != selection.region
            let reset = resetToken != nil && resetToken != parent.recenterToken
            let navigation: Navigation
            if !reset, let target = parent.map.cameraTarget, target.region == selection.region,
               regionChanged || revision != parent.cameraRevision {
                navigation = .target(target)
            } else if reset { navigation = .initial }
            else if !regionChanged { navigation = .camera(center, motion.factor / 4) }
            else if let saved = parent.map.viewports[selection.region] { navigation = .saved(saved) }
            else { navigation = .initial }

            let (point, scale) = destination(for: navigation, size: size, maximum: maximum)
            let factor = scale * 4
            let camera = MapCamera(size: size, origin: CGPoint(x: size.width / 2 - point.x * factor,
                                                                y: size.height / 2 - point.y * factor), factor: factor)
            presentation.stageTiles(selection, camera: camera)
        }

        private func saveDepartingViewport() {
            guard savedDepartureKey != key, !isBenchmarking,
                  let owner = key.split(separator: "/").first.map(String.init),
                  let coverage, let metadata = parent.map.catalog.regions[owner], lastSize != .zero else { return }
            savedDepartureKey = key
            let factor = max(1, min(motion.factor, coverage.maximumScale * 4))
            let resting = factor == motion.factor ? motion.boundary.rest
                : coverage.domain(viewport: canvas.bounds.size, factor: factor).rest(center)
            let offset = CGSize(width: (metadata.initialCenter.lng - resting.x) * factor,
                                height: (-metadata.initialCenter.lat - resting.y) * factor + canvas.bounds.height * 0.07)
            let map = parent.map
            // Preserve the departing owner even if another selection arrives
            // before this frame's persisted camera can be written.
            DispatchQueue.main.async { map.saveViewport(scale: factor / 4, offset: offset, in: owner) }
        }

        private func prepareCoverage(key nextKey: String) {
            guard preparingKey != nextKey else { return }
            coverageTask?.cancel()
            let regionChanged = !key.hasPrefix(parent.map.region + "/")
            if regionChanged {
                saveDepartingViewport()
                stop()
            }
            preparingKey = nextKey
            canvas.isUserInteractionEnabled = !regionChanged
            let region = parent.map.region, source = parent.map.tileSource, layer = parent.map.layer
            coverageTask = MapCoverage.prepare(region: region, source: source, layer: layer) { [weak self] ready in
                guard let self, self.alive, self.preparingKey == nextKey else { return }
                self.coverageTask = nil
                self.preparingKey = nil
                self.canvas.isUserInteractionEnabled = true
                self.update(self.parent, prepared: (nextKey, ready))
            }
        }

        func dispose() {
            alive = false
            coverageTask?.cancel()
            coverageTask = nil
            NotificationCenter.default.removeObserver(self)
            stop()
            #if DEBUG
            panBenchmark?.cancel()
            finishBenchmarkRegion()
            #endif
            canvas.onLayout = nil
            canvas.onAccessibilityScroll = nil
            canvas.onContact = nil
            host.willMove(toParent: nil)
            host.view.removeFromSuperview()
            host.removeFromParent()
        }
        private var initialPoint: CGPoint {
            guard let region = parent.map.catalog.regions[parent.map.region] else { return .zero }
            return CGPoint(x: region.initialCenter.lng, y: -region.initialCenter.lat)
        }

        private func clampedScale(_ scale: CGFloat) -> CGFloat {
            min(max(0.25, scale), max(0.25, coverage?.maximumScale ?? 4))
        }

        private func layout() {
            guard alive, !applying else { return }
            if preparingKey != nil {
                stageDestination()
                return
            }
            guard canvas.bounds.width > 0, canvas.bounds.height > 0, coverage != nil else { return }
            let resized = lastSize != canvas.bounds.size
            lastSize = canvas.bounds.size
            if let pending {
                self.pending = nil
                let (destination, scale) = destination(for: pending, size: lastSize, maximum: coverage!.maximumScale)
                #if DEBUG
                if case .initial = pending, let requested = LaunchOptions.value("--gesture-factor=") {
                    let factor = requested == "max" ? clampedScale(.greatestFiniteMagnitude) * 4 : requested == "initial" ? scale * 4 : CGFloat(Double(requested) ?? 4)
                    let kind = LaunchOptions.value("--gesture-position=") ?? "corner"
                    move(to: GesturePose.point(kind, coverage: coverage!), scale: factor / 4)
                    settle()
                    return
                }
                #endif
                if animateNavigation { navigate(to: destination, scale: scale) }
                else { move(to: destination, scale: scale); saveViewport() }
                animateNavigation = false
            } else if resized {
                stop()
                move(to: center, scale: clampedScale(motion.factor / 4))
                saveViewport()
            } else { render() }
            #if DEBUG
            startBenchmarkIfRequested()
            #endif
        }

        private func destination(for navigation: Navigation, size: CGSize, maximum: CGFloat) -> (CGPoint, CGFloat) {
            func clamp(_ scale: CGFloat) -> CGFloat { min(max(0.25, scale), max(0.25, maximum)) }
            switch navigation {
            case .initial:
                let scale = clamp(pow(2, parent.map.catalog.regions[parent.map.region]?.initialZoom ?? 2) / 4)
                return (CGPoint(x: initialPoint.x, y: initialPoint.y + size.height * 0.07 / (scale * 4)), scale)
            case .saved(let saved):
                let original = saved.scale.isFinite && saved.scale > 0 ? saved.scale : 1
                let scale = clamp(original)
                return (CGPoint(x: initialPoint.x - saved.x / (original * 4),
                                y: initialPoint.y + size.height * 0.07 / (scale * 4) - saved.y / (original * 4)), scale)
            case .target(let target):
                let scale = clamp(target.zoom.map { pow(2, $0) / 4 } ?? motion.factor / 4)
                #if DEBUG
                if LaunchOptions.value("--gesture-region=") != nil { return (CGPoint(x: target.x, y: target.y), scale) }
                #endif
                return (CGPoint(x: target.x, y: target.y + size.height * 0.07 / (scale * 4)), scale)
            case .camera(let point, let requested):
                return (point, clamp(requested))
            }
        }

        private func move(to point: CGPoint, scale: CGFloat) {
            #if DEBUG
            requestedPoint = point
            #endif
            let factor = clampedScale(scale) * 4
            if let coverage, motionCoverageKey != key || motion.size != canvas.bounds.size {
                motion.configure(coverage: coverage, size: canvas.bounds.size, position: (point, factor))
                motionCoverageKey = key
            } else {
                motion.set(center: point, factor: factor)
            }
            render()
        }
        private func navigate(to point: CGPoint, scale: CGFloat) {
            #if DEBUG
            requestedPoint = point
            #endif
            if let coverage, motionCoverageKey != key || motion.size != canvas.bounds.size {
                motion.configure(coverage: coverage, size: canvas.bounds.size)
                motionCoverageKey = key
            }
            motion.navigate(to: point, factor: clampedScale(scale) * 4, at: CACurrentMediaTime(), animated: !UIAccessibility.isReduceMotionEnabled)
            schedule()
            render()
        }
        private func stop(cancelQuick: Bool = true) {
            generation += 1
            animation?.invalidate()
            animation = nil
            motion.interrupt()
            clearPinch()
            continuingPan = false
            pendingScale = nil
            if cancelQuick, quick.state == .began || quick.state == .changed { quick.isEnabled = false; quick.isEnabled = true }
        }
        private func clearPinch() {
            pinchInput = nil
            previewPinch = false
        }
        private func capturePinch(at point: CGPoint) {
            let span = canvas.contactCount >= 2 ? canvas.contactSpan : 0
            pinchInput = PinchInput(factor: motion.factor, span: span, anchor: mapPoint(at: point), screen: point)
        }
        private func contact(count: Int, point: CGPoint, began: Bool, time: Double) {
            if count < 2 { clearPinch() }
            if began && count == 1 {
                #if DEBUG
                if motion.animating { interruptions += 1 }
                if motion.phase == .inertia { inertiaInterruptions += 1 }
                if motion.phase == .returning { returnInterruptions += 1 }
                contactSerial += 1
                touchTime = time
                let world = mapPoint(at: point)
                blankAtTouch = !(coverage?.containsImage(world) ?? false)
                moveTime = 0
                responseMs = 0
                returnMs = -1
                returnDurationMs = 0
                recognitionMs = 0
                computeMs = 0
                #endif
                if quick.state != .began && quick.state != .changed {
                    quickOwnsSequence = false
                    stop(cancelQuick: false)
                }
                multipleTouches = false
            }
            if count > 1 {
                multipleTouches = true
                #if DEBUG
                if began { moveTime = 0; responseMs = 0; touchTime = time }
                #endif
                if began {
                    stop()
                    quickOwnsSequence = false
                    motion.begin(.pinching)
                    capturePinch(at: point)
                }
            }
            #if DEBUG
            if !began && count > 0 && moveTime == 0 { moveTime = time; dispatchMs = (CACurrentMediaTime() - time) * 1000 }
            if LaunchOptions.value("--gesture-region=") != nil {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                pointer.position = point
                pointer.isHidden = count == 0
                CATransaction.commit()
            }
            #endif
            // UIKit's pinch recognition slop can take hundreds of milliseconds
            // under a slow stretch. Preview actual two-finger deltas immediately;
            // the scroll view recognizer later takes over at the displayed camera.
            if count == 2, !began, canvas.pinch.state == .possible, let pinchInput, pinchInput.span > 0,
               (abs(canvas.contactSpan - pinchInput.span) >= 2 || hypot(point.x - pinchInput.screen.x, point.y - pinchInput.screen.y) >= 3),
               let requested = pinchInput.requestedFactor(contactCount: count, contactSpan: canvas.contactSpan) {
                if !previewPinch { parent.locator.detach() }
                previewPinch = true
                #if DEBUG
                pinchInputFactor = requested
                #endif
                motion.zoom(requested, anchor: pinchInput.anchor, screen: point, elastic: true)
                render()
            }
            if count == 1, !began, multipleTouches, motion.phase == .pinching,
               canvas.pinch.state != .began && canvas.pinch.state != .changed {
                continuingPan = true
                motion.begin(.dragging)
                lastContact = point
            }
            if continuingPan, count == 1, !began {
                motion.drag(CGPoint(x: point.x - lastContact.x, y: point.y - lastContact.y))
                render()
            }
            lastContact = point
            if count == 0 {
                #if DEBUG
                // Pan's target can run before the passive recognizer receives
                // touchesEnded. Measure from the actual end event rather than
                // accidentally including the last held movement sample.
                releaseTime = time
                #endif
                continuingPan = false
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.alive, self.canvas.contactCount == 0, !self.motion.animating else { return }
                    if self.canvas.pan.state != .changed && self.canvas.pinch.state != .changed && self.quick.state != .changed {
                        self.finish(velocity: .zero, inertia: false)
                    }
                }
            }
            publishProbe()
        }
        @objc private func pan(_ gesture: UIPanGestureRecognizer) {
            guard alive, !applying else { return }
            if quickOwnsSequence { gesture.setTranslation(.zero, in: canvas); return }
            if canvas.paging { stop(cancelQuick: false); return }
            switch gesture.state {
            case .began:
                stop(cancelQuick: false)
                motion.begin(.dragging)
                if canvas.contactCount == 0 { multipleTouches = false }
                #if DEBUG
                recognitionMs = (CACurrentMediaTime() - (moveTime > 0 ? moveTime : touchTime)) * 1000
                #endif
                parent.locator.detach()
                gesture.setTranslation(.zero, in: canvas)
            case .changed:
                guard canvas.pinch.state != .began && canvas.pinch.state != .changed else { gesture.setTranslation(.zero, in: canvas); return }
                let delta = gesture.translation(in: canvas)
                gesture.setTranslation(.zero, in: canvas)
                #if DEBUG
                let started = CACurrentMediaTime()
                #endif
                motion.drag(delta)
                #if DEBUG
                computeMs = max(computeMs, (CACurrentMediaTime() - started) * 1000)
                #endif
                render()
            case .ended, .cancelled:
                guard canvas.pinch.state != .began && canvas.pinch.state != .changed && canvas.contactCount <= 1 else { return }
                finish(velocity: gesture.velocity(in: canvas), inertia: gesture.state == .ended && !multipleTouches)
            default: break
            }
            publishProbe()
        }
        @objc private func pinch(_ gesture: UIPinchGestureRecognizer) {
            guard alive else { return }
            let point = gesture.location(in: canvas)
            switch gesture.state {
            case .began:
                if motion.phase != .pinching {
                    stop()
                    motion.begin(.pinching)
                }
                quickOwnsSequence = false
                multipleTouches = true
                parent.locator.detach()
                #if DEBUG
                pinchRecognitionMs = (CACurrentMediaTime() - (moveTime > 0 ? moveTime : touchTime)) * 1000
                #endif
                if pinchInput == nil || pinchInput?.span == 0 {
                    capturePinch(at: point)
                }
                previewPinch = false
            case .changed:
                guard motion.phase == .pinching, gesture.numberOfTouches >= 2, let pinchInput,
                      let requested = pinchInput.requestedFactor(contactCount: canvas.contactCount,
                                                                  contactSpan: canvas.contactSpan,
                                                                  gestureScale: gesture.scale) else { return }
                #if DEBUG
                let started = CACurrentMediaTime()
                pinchInputFactor = requested
                #endif
                let screen = pinchInput.span > 0 ? canvas.contactPoint : point
                motion.zoom(requested, anchor: pinchInput.anchor, screen: screen, elastic: true)
                #if DEBUG
                computeMs = max(computeMs, (CACurrentMediaTime() - started) * 1000)
                #endif
                render()
            case .ended, .cancelled:
                clearPinch()
                if canvas.contactCount == 1 {
                    continuingPan = true
                    lastContact = canvas.contactPoint
                    motion.begin(.dragging)
                } else { finish(velocity: .zero, inertia: false) }
            default: break
            }
            publishProbe()
        }
        @objc private func quickZoom(_ gesture: UILongPressGestureRecognizer) {
            let point = gesture.location(in: canvas)
            switch gesture.state {
            case .began:
                stop(cancelQuick: false)
                quickOwnsSequence = true
                motion.begin(.quickZoom)
                parent.locator.detach()
                quickPoint = point
                quickStartY = point.y
                quickFactor = motion.factor
                quickMoved = false
                anchor = mapPoint(at: point)
            case .changed:
                quickMoved = quickMoved || hypot(point.x - quickPoint.x, point.y - quickPoint.y) > 4
                guard quickMoved else { return }
                let factor = quickFactor * exp(-(point.y - quickStartY) / 180)
                motion.zoom(factor, anchor: anchor, screen: quickPoint, elastic: false)
                quickFactor = motion.factor
                quickStartY = point.y
                anchor = mapPoint(at: quickPoint)
                render()
            case .ended:
                if quickMoved { finish(velocity: .zero, inertia: false) }
                else {
                    let target = min(motion.maximumFactor, motion.factor * 2)
                    let destination = CGPoint(x: anchor.x - (quickPoint.x - canvas.bounds.midX) / target,
                                              y: anchor.y - (quickPoint.y - canvas.bounds.midY) / target)
                    navigate(to: destination, scale: target / 4)
                }
            case .cancelled, .failed:
                if motion.phase == .quickZoom { finish(velocity: .zero, inertia: false) }
            default: break
            }
        }
        @objc private func appInactive() {
            parent.map.adjustingZoomSlider = false
            guard alive, preparingKey == nil, pending == nil, lastSize.width > 0, lastSize.height > 0 else { return }
            stop()
            motion.set(center: motion.boundary.rest, factor: motion.legalFactor)
            render()
            saveViewport()
        }
        private func mapPoint(at screen: CGPoint) -> CGPoint {
            CGPoint(x: center.x + (screen.x - canvas.bounds.midX) / motion.factor,
                    y: center.y + (screen.y - canvas.bounds.midY) / motion.factor)
        }
        private func finish(velocity: CGPoint, inertia: Bool) {
            #if DEBUG
            let now = CACurrentMediaTime()
            releaseTime = canvas.contactTime > 0 && now - canvas.contactTime < 0.2 ? canvas.contactTime : now
            #endif
            motion.end(velocity: velocity, inertia: inertia && !UIAccessibility.isReduceMotionEnabled, at: CACurrentMediaTime())
            #if DEBUG
            if motion.phase == .returning { returnMs = -1; returnDurationMs = 0 }
            #endif
            if UIAccessibility.isReduceMotionEnabled { motion.set(center: motion.boundary.rest, factor: motion.legalFactor) }
            schedule()
            render()
            if !motion.animating { saveViewport() }
        }
        private func settle() { finish(velocity: .zero, inertia: false) }
        private func schedule() {
            guard motion.animating else { animation?.invalidate(); animation = nil; return }
            guard animation == nil else { return }
            let link = CADisplayLink(target: self, selector: #selector(advance(_:)))
            OEMDisplayRefresh.configure(link, for: canvas)
            animation = link
            link.add(to: .main, forMode: .common)
        }
        @objc private func advance(_ link: CADisplayLink) {
            let before = motion.phase
            motion.advance(at: link.targetTimestamp)
            #if DEBUG
            if before == .inertia && motion.phase == .returning { releaseTime = CACurrentMediaTime(); returnMs = -1; returnDurationMs = 0 }
            else if before == .returning && returnMs < 0 { returnMs = (CACurrentMediaTime() - releaseTime) * 1000 }
            if before == .returning && !motion.animating { returnDurationMs = (CACurrentMediaTime() - releaseTime) * 1000 }
            #endif
            render()
            if !motion.animating { schedule(); saveViewport() }
        }
        private func saveViewport() {
            guard alive, preparingKey == nil, !isBenchmarking else { return }
            let factor = motion.factor
            let offset = CGSize(width: (initialPoint.x - center.x) * factor,
                                height: (initialPoint.y - center.y) * factor + canvas.bounds.height * 0.07)
            let generation = generation, region = parent.map.region
            DispatchQueue.main.async { [weak self] in
                guard let self, self.alive, self.generation == generation, !self.motion.animating,
                      self.canvas.contactCount == 0, self.parent.map.region == region else { return }
                self.parent.map.saveViewport(scale: factor / 4, offset: offset)
            }
        }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            (gestureRecognizer === canvas.pan && other === canvas.pinch) || (gestureRecognizer === canvas.pinch && other === canvas.pan)
                || (gestureRecognizer === canvas.pan && other.view is PagerScrollView)
                || (gestureRecognizer === canvas.pan && other === quick)
        }
        private func publishProbe() {
            #if DEBUG
            guard !LaunchOptions.panBenchmark, LaunchOptions.value("--gesture-region=") != nil else { return }
            let probes: [[CGFloat]] = [[0.3, 0.5], [0.7, 0.5], [0.5, 0.3], [0.5, 0.7], [0.3, 0.3], [0.7, 0.3], [0.3, 0.7], [0.7, 0.7]]
            let blankPoints = probes.filter { position in
                let point = mapPoint(at: CGPoint(x: position[0] * canvas.bounds.width, y: position[1] * canvas.bounds.height))
                return !(coverage?.containsImage(point) ?? false)
            }
            let value: [String: Any] = ["phase": motion.phase.rawValue, "x": center.x, "y": center.y,
                "factor": motion.factor, "distance": motion.boundary.distance * motion.factor, "outerDistance": motion.boundary.outerDistance * motion.factor,
                "visible": motion.boundary.visibleFraction, "coverage": motion.boundary.coverageFraction, "targetVisible": motion.targetVisibleFraction, "fallback": motion.boundary.fallback,
                "responseMs": responseMs, "dispatchMs": dispatchMs, "recognitionMs": recognitionMs, "computeMs": computeMs, "returnMs": returnMs, "returnDurationMs": returnDurationMs,
                "interruptions": interruptions, "inertiaInterruptions": inertiaInterruptions, "returnInterruptions": returnInterruptions, "touches": canvas.contactCount, "contactSerial": contactSerial, "blankAtTouch": blankAtTouch, "blankPoints": blankPoints,
                "pinchInputFactor": pinchInputFactor, "pinchRecognitionMs": pinchRecognitionMs, "requestedX": requestedPoint.x, "requestedY": requestedPoint.y,
                "layer": parent.map.layer, "detail": parent.map.detail?.id ?? "",
                "highlighted": parent.map.detail.map { parent.map.highlighted.contains($0.id) } ?? false,
                "collected": parent.map.detail.map { parent.map.isCollected($0) } ?? false,
                "activeMarkers": MapPanProbe.activeMarkers ?? 0,
                "pagerFound": canvas.hasPager, "pagerState": canvas.pagerState, "pageOffset": canvas.pageOffset]
            if let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) {
                canvas.accessibilityValue = String(decoding: data, as: UTF8.self)
            }
            #endif
        }
        private var isBenchmarking: Bool {
            #if DEBUG
            benchmarkActive || benchmarkReturnRegion == parent.map.region
            #else
            false
            #endif
        }
        #if DEBUG
        private func startBenchmarkIfRequested() {
            guard !benchmarkStarted, !benchmarkPreparing, LaunchOptions.panBenchmark,
                  canvas.window != nil, pending == nil else { return }
            benchmarkPreparing = true
            DispatchQueue.main.async { [weak self] in
                guard let self, self.alive else { return }
                self.benchmarkPreparing = false
                let map = self.parent.map
                if let region = LaunchOptions.benchmarkRegion, map.region != region {
                    guard self.restoreBenchmarkRegion == nil, map.catalog.regions[region] != nil else {
                        self.benchmarkStarted = true
                        PanBenchmark.emit("MapPanBenchmark", ["status": "invalid-region", "region": region])
                        return
                    }
                    let original = map.region, layer = map.layer, satellite = map.satellite
                    let subregion = map.currentSubregion, highlight = map.subregionHighlight
                    let detail = map.detail, target = map.cameraTarget
                    self.restoreBenchmarkRegion = {
                        guard map.region == region else { return }
                        map.selectRegion(original)
                        map.layer = layer
                        map.satellite = satellite
                        map.currentSubregion = subregion
                        map.subregionHighlight = highlight
                        map.detail = detail
                        map.cameraTarget = target
                    }
                    self.benchmarkActive = true
                    self.benchmarkReturnRegion = original
                    map.selectRegion(region)
                    // The next layout uses the selected region's coverage.
                    return
                }
                self.benchmarkStarted = true
                let original = self.center, originalFactor = self.motion.factor
                let defaultFactor = LaunchOptions.zoomBenchmark ? min(4, originalFactor) : originalFactor
                let factor = self.clampedScale(CGFloat(LaunchOptions.benchmarkFactor ?? Double(defaultFactor)) / 4) * 4
                let zoomRange = LaunchOptions.zoomBenchmark
                    ? max(1, factor / 2)...min(self.motion.maximumFactor, factor * 2) : nil
                self.benchmarkActive = true
                self.move(to: original, scale: factor / 4)
                let selectionCount = LaunchOptions.benchmarkSelectAll ? Set(map.points.map(\.type)).count : map.selected.count
                var flingVelocity = CGPoint(x: 800, y: 600)
                self.panBenchmark = PanBenchmark(info: ["key": self.key, "region": map.region,
                    "mode": LaunchOptions.inertiaBenchmark ? "inertia" : (zoomRange == nil ? "unified" : "zoom"), "factor": factor,
                    "center": [original.x, original.y], "viewport": [self.canvas.bounds.width, self.canvas.bounds.height],
                    "selectionCount": selectionCount, "selectAll": LaunchOptions.benchmarkSelectAll,
                    "unclustered": LaunchOptions.benchmarkUnclustered || !map.clusterEnabled], size: self.canvas.bounds.size,
                    factor: factor, zoomRange: zoomRange,
                    step: { [weak self] delta, zoom in
                        guard let self else { return nil }
                        if LaunchOptions.inertiaBenchmark {
                            let now = CACurrentMediaTime()
                            if !self.motion.animating {
                                self.motion.begin(.dragging)
                                self.motion.end(velocity: flingVelocity, inertia: true, at: now)
                                flingVelocity = CGPoint(x: -flingVelocity.x, y: -flingVelocity.y)
                            }
                            self.motion.advance(at: now)
                        } else {
                            self.motion.set(center: CGPoint(x: original.x + delta.x / zoom, y: original.y + delta.y / zoom),
                                            factor: zoom, resting: false)
                        }
                        self.render()
                        return CGPoint(x: self.center.x * factor, y: self.center.y * factor)
                    }, reset: { [weak self] in self?.move(to: original, scale: (zoomRange?.lowerBound ?? factor) / 4) },
                    completion: { [weak self] in
                        guard let self else { return }
                        if self.alive { self.move(to: original, scale: originalFactor / 4) }
                        self.finishBenchmarkRegion()
                    })
                self.panBenchmark?.start(maximumFPS: OEMDisplayRefresh.maximum(for: self.canvas))
            }
        }
        private func finishBenchmarkRegion() {
            let restore = restoreBenchmarkRegion
            restoreBenchmarkRegion = nil
            if let restore { DispatchQueue.main.async(execute: restore) }
            benchmarkActive = false
        }
        #endif
        private func render() {
            #if DEBUG
            let started = MapPanProbe.isActive ? CACurrentMediaTime() : nil
            defer { if let started { MapPanProbe.record("render", seconds: CACurrentMediaTime() - started) } }
            #endif
            let staging = preparingKey != nil
            guard alive, (!staging || key.hasPrefix(parent.map.region + "/")),
                  canvas.bounds.width > 0, canvas.bounds.height > 0 else { return }
            let factor = motion.factor
            let resting = motion.boundary.rest
            let overdragged = max(abs(center.x - resting.x), abs(center.y - resting.y)) * factor > 1
            let camera = MapCamera(size: canvas.bounds.size,
                                   origin: CGPoint(x: canvas.bounds.width / 2 - center.x * factor,
                                                   y: canvas.bounds.height / 2 - center.y * factor), factor: factor)
            #if DEBUG
            if moveTime > 0 && responseMs == 0 && presentation?.camera != camera {
                responseMs = max(0.001, (CACurrentMediaTime() - moveTime) * 1000)
            }
            #endif
            // Create semantic state before the first SwiftUI root can observe it.
            let presentation = self.presentation ?? MapPresentation(camera: camera, region: parent.map.region)
            self.presentation = presentation
            let owner = ObjectIdentifier(parent.map)
            let locator = ObjectIdentifier(parent.locator)
            if renderedOwner != owner || renderedLocator != locator
                || renderedLocale != parent.locale || renderedDirection != parent.direction
                || renderedScheme != parent.scheme {
                renderedOwner = owner
                renderedLocator = locator
                renderedLocale = parent.locale
                renderedDirection = parent.direction
                renderedScheme = parent.scheme
                #if DEBUG
                let started = MapPanProbe.isActive ? CACurrentMediaTime() : nil
                #endif
                host.rootView = AnyView(parent.content(presentation)
                    .environment(parent.map).environment(parent.locator)
                    .environment(\.locale, parent.locale).environment(\.layoutDirection, parent.direction)
                    .environment(\.colorScheme, parent.scheme))
                #if DEBUG
                if let started { MapPanProbe.record("rootAssignment", seconds: CACurrentMediaTime() - started) }
                #endif
            }
            // The hosting surface stays screen-sized; rendering planes project the single camera.
            UIView.performWithoutAnimation {
                host.view.frame = canvas.bounds
                parent.map.planarCenter = (parent.map.region, center)
                presentation.present(camera, region: parent.map.region, tiles: staging ? nil : tileSelection)
            }
            if staging { stageDestination() }
            publishProbe()
            let scale = clampedScale(factor / 4)
            pendingScale = scale
            pendingOverdragged = overdragged
            pendingScaleGeneration = generation
            guard !publicationScheduled else { return }
            guard abs(parent.scale - scale) > ScaleObservation.changeTolerance || parent.overdragged != overdragged else { return }
            publicationScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self, self.alive else { return }
                self.publicationScheduled = false
                guard self.generation == self.pendingScaleGeneration, let scale = self.pendingScale else { return }
                if abs(self.parent.scale - scale) > ScaleObservation.changeTolerance {
                    #if DEBUG
                    MapPanProbe.record("scale.publication", seconds: 0)
                    #endif
                    self.scaleObservation.publish(scale, at: CACurrentMediaTime())
                    self.parent.scale = scale
                }
                if self.parent.overdragged != self.pendingOverdragged {
                    self.parent.overdragged = self.pendingOverdragged
                }
            }
        }

    }

    fileprivate final class Canvas: UIView, MapMarkerTapHost {
        let pan = Pan()
        let pinch = UIPinchGestureRecognizer()
        var onLayout: (() -> Void)?
        var onAccessibilityScroll: ((UIAccessibilityScrollDirection) -> Bool)?
        var onContact: ((Int, CGPoint, Bool, Double) -> Void)?
        weak var quickZoomRecognizer: UIGestureRecognizer?
        var markerQuickZoom: UIGestureRecognizer? { quickZoomRecognizer }
        private weak var registeredPager: PagerScrollView?
        private let contact = Contact()
        var contactCount: Int { contact.active.count }
        var contactSpan: CGFloat { contact.span }
        var contactTime: Double { max(contact.lastTime, contact.touches.map(\.timestamp).max() ?? 0) }
        var hasPager: Bool { registeredPager != nil }
        var pagerState: Int { registeredPager?.panGestureRecognizer.state.rawValue ?? -1 }
        var pageOffset: CGFloat { registeredPager?.contentOffset.x ?? -1 }
        var paging: Bool { registeredPager?.panGestureRecognizer.state == .began || registeredPager?.panGestureRecognizer.state == .changed }
        var contactPoint: CGPoint { contact.point }
        override init(frame: CGRect) {
            super.init(frame: frame)
            pan.maximumNumberOfTouches = 1
            pan.allowedScrollTypesMask = .all
            addGestureRecognizer(pan)
            addGestureRecognizer(pinch)
            contact.cancelsTouchesInView = false
            contact.delaysTouchesBegan = false
            contact.delaysTouchesEnded = false
            contact.update = { [weak self] count, point, began, time in self?.onContact?(count, point, began, time) }
            addGestureRecognizer(contact)
        }
        required init?(coder: NSCoder) { fatalError("Canvas is created programmatically") }
        override func layoutSubviews() { super.layoutSubviews(); onLayout?() }
        override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
            onAccessibilityScroll?(direction) ?? false
        }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            var ancestor = superview
            while let view = ancestor {
                if let pager = view as? PagerScrollView {
                    guard registeredPager !== pager else { return }
                    pager.mapQuickZoom = quickZoomRecognizer
                    pager.mapCanvas = self
                    registeredPager = pager
                    return
                }
                ancestor = view.superview
            }
        }
        // Retain UIKit translation/velocity tracking while avoiding its default
        // drag slop being compounded with the quick-zoom and parent pager chain.
        final class Pan: UIPanGestureRecognizer {
            private var origin: CGPoint?
            override func canPrevent(_ other: UIGestureRecognizer) -> Bool {
                if other.view is PagerScrollView { return false }
                return super.canPrevent(other)
            }
            override func canBePrevented(by other: UIGestureRecognizer) -> Bool {
                if other.view is PagerScrollView { return false }
                return super.canBePrevented(by: other)
            }
            override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
                super.touchesBegan(touches, with: event)
                if origin == nil { origin = touches.first?.location(in: view) }
            }
            override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
                super.touchesMoved(touches, with: event)
                if state == .possible, let origin, let point = touches.first?.location(in: view),
                   hypot(point.x - origin.x, point.y - origin.y) >= 3 { state = .began }
            }
            override func reset() { super.reset(); origin = nil }
        }
        private final class Contact: UIGestureRecognizer {
            var touches = Set<UITouch>()
            var active: [UITouch] { touches.filter { $0.phase != .ended && $0.phase != .cancelled } }
            var lastPoint = CGPoint.zero
            var lastTime = 0.0
            var point: CGPoint {
                let points = active.map { $0.location(in: view) }
                guard !points.isEmpty else { return lastPoint }
                return CGPoint(x: points.reduce(0) { $0 + $1.x } / CGFloat(points.count),
                               y: points.reduce(0) { $0 + $1.y } / CGFloat(points.count))
            }
            var span: CGFloat {
                let points = active.map { $0.location(in: view) }
                guard points.count >= 2 else { return 0 }
                return hypot(points[0].x - points[1].x, points[0].y - points[1].y)
            }
            var update: ((Int, CGPoint, Bool, Double) -> Void)?
            override func canPrevent(_ other: UIGestureRecognizer) -> Bool { false }
            override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }
            override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
                self.touches.formUnion(touches)
                lastTime = event.timestamp
                lastPoint = point
                update?(active.count, point, true, event.timestamp)
            }
            override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
                lastTime = event.timestamp
                lastPoint = point
                update?(active.count, point, false, event.timestamp)
            }
            override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { finish(touches, event: event) }
            override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { finish(touches, event: event) }
            private func finish(_ touches: Set<UITouch>, event: UIEvent) {
                self.touches.subtract(touches)
                lastTime = event.timestamp
                lastPoint = point
                update?(active.count, point, false, event.timestamp)
                if self.touches.isEmpty { state = .failed }
            }
            override func reset() { super.reset(); touches.removeAll() }
        }
    }
}

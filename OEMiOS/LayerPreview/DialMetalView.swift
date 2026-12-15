import Metal
import QuartzCore
import SwiftUI

struct DialMetalView: UIViewRepresentable {
    let pack: DialScenePack?
    let generation: Int
    let saved: DialCamera.Snapshot?
    let resetToken, zoomStep: Int
    let language: String
    let onPose: (DialCamera.Snapshot) -> Void
    let onPresented: (Int) -> Void
    let onError: (Int) -> Void
    let onPortal: (String, String, String) -> Void
    let onBenchmarkSwitch: (String) -> Void

    func makeUIView(context: Context) -> DialMetalCanvas { DialMetalCanvas() }
    func updateUIView(_ view: DialMetalCanvas, context: Context) { view.update(self) }
    static func dismantleUIView(_ view: DialMetalCanvas, coordinator: ()) { view.dispose() }
}

@MainActor
final class DialMetalCanvas: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
    private let renderer = DialRenderer()
    private var input: DialMetalView?
    private var prepared: PreparedDialScene?
    private var preparedCache: [PreparedDialScene] = []
    private var adoptedGeneration: Int?
    private var requestedGeneration: Int?
    private var switchStart = 0.0
    private var switchCacheHit = false
    private var preparing: Task<Void, Never>?
    private var camera: DialCamera?
    private var pickingFrame: DialCamera.Frame?
    private var highlights: DialHighlights?
    private var contacts = DialContacts()
    private var pointer: CGPoint?
    private var entry: Task<Void, Never>?
    private var lastFrameTime: CFTimeInterval?
    private var wheelTranslation: CGFloat = 0
    private let captions = DialOverlay()
    #if DEBUG
    private var enteredFixture = false
    private var benchmark: DialBenchmark?
    #endif
    private var frameRevision = 0
    private var submittedRevision = -1
    private var submissionSerial = 0
    private var presentedSerial = 0
    private var inFlightCount = 0
    private var inFlightSlots = 0
    private struct Submission: Sendable {
        let serial, revision, generation: Int
        let captionsReady: Bool
        let frame: DialCamera.Frame
    }
    private var finalFramePresented = false
    private var ambient: Timer?
    private let timeOrigin = CACurrentMediaTime()
    #if targetEnvironment(simulator)
    private var displayLink: CADisplayLink?
    private struct CommittedFrame {
        let submission: Submission
        let time: CFTimeInterval
    }
    private var committedFrames = [CommittedFrame?](repeating: nil, count: DialRenderer.maxInFlight * 2)
    private var committedIndex = 0
    private let drawables = LayerDrawableSource()
    #else
    private var displayLink: CAMetalDisplayLink?
    #endif

    init() {
        super.init(frame: .zero)
        metalLayer.device = renderer?.device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.maximumDrawableCount = DialRenderer.maxInFlight
        #if targetEnvironment(simulator)
        metalLayer.presentsWithTransaction = true
        #endif
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        metalLayer.backgroundColor = UIColor(red: 6 / 255, green: 8 / 255, blue: 10 / 255, alpha: 1).cgColor
        isOpaque = true
        clipsToBounds = true
        isMultipleTouchEnabled = true
        addSubview(captions)
        captions.didRender = { [weak self] in self?.invalidateFrame() }
        addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hover(_:))))
        let wheel = UIPanGestureRecognizer(target: self, action: #selector(scroll(_:)))
        wheel.allowedScrollTypesMask = .all
        wheel.allowedTouchTypes = []
        wheel.cancelsTouchesInView = false
        addGestureRecognizer(wheel)
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(willPause), name: UIScene.willDeactivateNotification, object: nil)
        center.addObserver(self, selector: #selector(didResume), name: UIScene.didActivateNotification, object: nil)
        center.addObserver(self, selector: #selector(didResume), name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil)
        center.addObserver(self, selector: #selector(clearPreparedCache), name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    func update(_ value: DialMetalView) {
        let previous = input
        input = value
        guard previous?.generation == value.generation,
              previous?.pack?.mapping === value.pack?.mapping else {
            prepare(value)
            return
        }
        guard adoptedGeneration == value.generation else { return }
        if previous?.language != value.language, let prepared {
            captions.configure(areas: prepared.pack.manifest.areas, language: value.language)
        }
        let reset = previous?.resetToken != value.resetToken
        let zoom = value.zoomStep - (previous?.zoomStep ?? value.zoomStep)
        if reset { cancelEntry(); camera?.reset() }
        if zoom != 0 { camera?.zoom(steps: zoom) }
        if reset || zoom != 0 || previous?.language != value.language { invalidateFrame() }
    }

    @objc private func clearPreparedCache() {
        preparedCache.removeAll()
    }

    private func prepare(_ value: DialMetalView) {
        preparing?.cancel()
        preparing = nil
        if requestedGeneration != value.generation {
            requestedGeneration = value.generation
            switchStart = CACurrentMediaTime()
            cancelInput()
            clearReadyMarker()
            stopClock(discardDrawables: prepared == nil)
            #if DEBUG
            if benchmark == nil, let region = DialDebug.region, let seconds = DialDebug.benchmarkSeconds {
                benchmark = DialBenchmark(region: region, seconds: seconds)
            }
            #endif
        }
        guard let pack = value.pack else { return }
        guard let renderer else {
            Task { [weak self] in self?.fail(DialPackError.invalid("Metal device"), generation: value.generation) }
            return
        }
        if let index = preparedCache.firstIndex(where: { $0.pack.manifest.digest == pack.manifest.digest }) {
            let scene = preparedCache.remove(at: index)
            preparedCache.append(scene)
            adopt(scene, value: value, cached: true)
            return
        }

        let work = Task.detached(priority: .userInitiated) { try await renderer.prepare(pack) }
        preparing = Task { [weak self] in
            do {
                let scene = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                try Task.checkCancellation()
                guard let self, self.input?.generation == value.generation else { return }
                self.preparedCache.append(scene)
                if self.preparedCache.count > 2 { self.preparedCache.removeFirst() }
                self.preparing = nil
                self.adopt(scene, value: value, cached: false)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self?.fail(error, generation: value.generation)
            }
        }
    }

    private func adopt(_ scene: PreparedDialScene, value: DialMetalView, cached: Bool) {
        let manifest = scene.pack.manifest
        #if DEBUG
        let saved = DialDebug.resetsCamera || benchmark != nil ? nil : value.saved
        enteredFixture = false
        #else
        let saved = value.saved
        #endif
        prepared = scene
        renderer?.adopt(scene)
        adoptedGeneration = value.generation
        switchCacheHit = cached
        finalFramePresented = false
        pickingFrame = nil
        camera = DialCamera(manifest, saved: saved, horizontalWidthScale: LayerFraming.horizontalScale)
        camera?.resize(bounds.size)
        highlights = DialHighlights(manifest)
        captions.configure(areas: manifest.areas, language: input?.language ?? value.language)
        #if DEBUG
        if DialDebug.fixture == "hover" { highlights?.select(0, at: CACurrentMediaTime(), immediate: true) }
        #endif
        publishPose()
        invalidateFrame()
        #if targetEnvironment(simulator)
        // A warm switch can reuse the drawable requested while the old scene
        // was visible and submit the new scene before the next display tick.
        if cached { render(time: CACurrentMediaTime(), drawable: drawables.take()) }
        #endif
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        captions.frame = bounds
        guard bounds.width > 0, bounds.height > 0 else { return }
        let scale = min(2, max(1, traitCollection.displayScale))
        let size = CGSize(width: floor(bounds.width * scale), height: floor(bounds.height * scale))
        if metalLayer.drawableSize != size || camera?.viewport != bounds.size {
            metalLayer.contentsScale = scale
            metalLayer.drawableSize = size
            camera?.resize(bounds.size)
            publishPose()
            finalFramePresented = false
            clearReadyMarker()
            #if targetEnvironment(simulator)
            drawables.discard()
            #endif
            invalidateFrame()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { cancelInput(); stopClock() }
        else { invalidateFrame() }
    }

    @objc private func willPause(_ notification: Notification) {
        guard let scene = notification.object as? UIScene, scene === window?.windowScene else { return }
        cancelInput()
        stopClock()
    }

    @objc private func didResume(_ notification: Notification) {
        if let scene = notification.object as? UIScene, scene !== window?.windowScene { return }
        invalidateFrame()
    }

    private func cancelEntry() {
        guard let entry else { return }
        entry.cancel()
        self.entry = nil
        camera?.cancelNavigation()
        setHighlight(nil)
    }

    private func cancelInput() {
        cancelEntry()
        contacts.cancel()
        pointer = nil
        camera?.cancelNavigation()
        camera?.neutralizeParallax()
        setHighlight(nil)
    }

    private func setHighlight(_ area: Int?) {
        guard highlights?.hovered != area else { return }
        highlights?.select(area, at: CACurrentMediaTime(), immediate: UIAccessibility.isReduceMotionEnabled)
        invalidateFrame()
    }

    private func pick(at point: CGPoint) -> Int? {
        guard bounds.contains(point), let frame = pickingFrame, frame.viewport == bounds.size else { return nil }
        return captions.pickLabel(at: point) ?? prepared?.picking.pick(at: point, frame: frame)
    }

    private func enter(at point: CGPoint) {
        cancelEntry()
        guard let area = pick(at: point) else { return }
        enter(area)
    }

    private func enter(_ index: Int) {
        guard let frame = pickingFrame, let manifest = prepared?.pack.manifest, let input else { return }
        let area = manifest.areas[index]
        let generation = input.generation
        setHighlight(index)
        camera?.focus(on: area.anchor, frame: frame)
        let reduced = UIAccessibility.isReduceMotionEnabled
        entry = Task { [weak self] in
            do { if !reduced { try await Task.sleep(for: .milliseconds(180)) } }
            catch { return }
            guard let self, self.input?.generation == generation, self.window != nil else { return }
            self.entry = nil
            self.publishPose()
            self.input?.onPortal(manifest.region, area.subregion, area.level)
        }
        invalidateFrame()
    }

    func beginContact(_ id: Int, at point: CGPoint, gesture: DialContacts.Gesture = .orbit) {
        guard camera != nil, adoptedGeneration == input?.generation else { return }
        cancelEntry()
        contacts.begin(id, at: point, gesture: gesture, camera: &camera!)
        invalidateFrame()
    }

    func moveContact(_ id: Int, to point: CGPoint) {
        guard camera != nil else { return }
        contacts.move(id, to: point, camera: &camera!)
        invalidateFrame()
    }

    func endContact(_ id: Int, at point: CGPoint) {
        if contacts.end(id, at: point) { enter(at: point) }
        invalidateFrame()
    }

    func updatePointer(_ point: CGPoint?) {
        pointer = point
        invalidateFrame()
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            let indirect = touch.type == .indirectPointer
            if !indirect { pointer = nil }
            let pan = indirect && (event?.buttonMask.contains(.secondary) == true ||
                event?.buttonMask.contains(UIEvent.ButtonMask(rawValue: 4)) == true ||
                event?.modifierFlags.intersection([.shift, .control, .command]).isEmpty == false)
            beginContact(Int(bitPattern: ObjectIdentifier(touch)), at: touch.location(in: self), gesture: pan ? .pan : .orbit)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            moveContact(Int(bitPattern: ObjectIdentifier(touch)), to: touch.location(in: self))
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            let point = touch.location(in: self)
            endContact(Int(bitPattern: ObjectIdentifier(touch)), at: point)
            if touch.type == .indirectPointer { updatePointer(point) }
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        cancelInput()
        invalidateFrame()
    }

    @objc private func hover(_ recognizer: UIHoverGestureRecognizer) {
        switch recognizer.state {
        case .began, .changed: updatePointer(recognizer.location(in: self))
        default: updatePointer(nil)
        }
    }

    @objc private func scroll(_ recognizer: UIPanGestureRecognizer) {
        switch recognizer.state {
        case .began, .changed:
            let translation = recognizer.translation(in: self).y
            if !contacts.active {
                camera?.wheel(delta: translation - wheelTranslation, at: pointer ?? recognizer.location(in: self))
                invalidateFrame()
            }
            wheelTranslation = translation
        default: wheelTranslation = 0
        }
    }

    private func publishPose() {
        if adoptedGeneration == input?.generation, let snapshot = camera?.snapshot { input?.onPose(snapshot) }
    }

    private func invalidateFrame() {
        frameRevision &+= 1
        startClock()
    }

    private func startClock() {
        guard prepared != nil, adoptedGeneration == input?.generation, bounds.width > 0, bounds.height > 0,
              window?.windowScene?.activationState == .foregroundActive else { return }
        ambient?.invalidate()
        ambient = nil
        if displayLink == nil {
            #if targetEnvironment(simulator)
            let link = CADisplayLink(target: self, selector: #selector(advance(_:)))
            OEMDisplayRefresh.configure(link, for: self)
            #else
            let link = CAMetalDisplayLink(metalLayer: metalLayer)
            link.delegate = self
            let rate = Float(OEMDisplayRefresh.maximum(for: self))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: rate, maximum: rate, preferred: rate)
            #endif
            displayLink = link
            link.add(to: .main, forMode: .common)
        }
        #if targetEnvironment(simulator)
        drawables.request(from: metalLayer)
        #endif
        displayLink?.isPaused = false
    }

    private func stopClock(discardDrawables: Bool = true) {
        ambient?.invalidate()
        ambient = nil
        lastFrameTime = nil
        displayLink?.invalidate()
        displayLink = nil
        #if targetEnvironment(simulator)
        if discardDrawables { drawables.discard() }
        for index in committedFrames.indices { committedFrames[index] = nil }
        #endif
    }

    #if targetEnvironment(simulator)
    @objc private func advance(_ link: CADisplayLink) {
        // The simulator's last display timestamp must advance past the
        // transaction that submitted this drawable before it can be ready.
        var newest: Submission?
        for index in committedFrames.indices {
            guard let frame = committedFrames[index], link.timestamp > frame.time else { continue }
            committedFrames[index] = nil
            if frame.submission.serial > (newest?.serial ?? presentedSerial) {
                newest = frame.submission
            }
        }
        if let newest { didPresent(newest, at: link.timestamp) }
        if !link.isPaused { render(time: link.targetTimestamp, drawable: drawables.take()) }
        if !link.isPaused { drawables.request(from: metalLayer) }
    }
    #endif

    private var isAnimating: Bool {
        if contacts.active || camera?.isMoving == true || highlights?.isMoving == true || entry != nil { return true }
        #if DEBUG
        if benchmark?.isReplaying == true { return true }
        #endif
        return false
    }

    private func render(time: CFTimeInterval, drawable: @autoclosure () -> CAMetalDrawable?) {
        guard let input, let renderer, let prepared, let camera, camera.viewport != .zero,
              adoptedGeneration == input.generation,
              window?.windowScene?.activationState == .foregroundActive else { return }
        guard isAnimating || submittedRevision != frameRevision else { return }
        let now = CACurrentMediaTime()
        #if DEBUG
        benchmark?.advance(at: now, canvas: self, viewport: bounds.size)
        #endif
        guard inFlightCount < DialRenderer.maxInFlight else {
            #if DEBUG
            benchmark?.skippedInFlight()
            #endif
            return
        }
        guard let drawable = drawable(), drawable.texture.width == Int(metalLayer.drawableSize.width),
              drawable.texture.height == Int(metalLayer.drawableSize.height) else {
            #if DEBUG
            benchmark?.unavailableDrawable()
            #endif
            return
        }
        let reduced = UIAccessibility.isReduceMotionEnabled
        if !contacts.active, entry == nil {
            let label = pointer.flatMap { captions.pickLabel(at: $0) }
            #if DEBUG
            if DialDebug.fixture != "hover" { setHighlight(label ?? pointer.flatMap { pick(at: $0) }) }
            #else
            setHighlight(label ?? pointer.flatMap { pick(at: $0) })
            #endif
            self.camera?.setParallax(at: pointer, locked: label != nil, reducedMotion: reduced)
        }
        let elapsed = lastFrameTime.map { max(0, min(0.1, time - $0)) } ?? 1 / 60
        lastFrameTime = time
        self.camera?.advance(dt: Float(elapsed), reducedMotion: reduced)
        highlights?.advance(at: now)
        if camera.snapshot != self.camera?.snapshot { publishPose() }
        guard let frame = self.camera?.frame, let highlights else { return }
        let captionsReady = captions.place(frame, areas: prepared.pack.manifest.areas, hovered: highlights.hovered,
                                           scale: max(1, traitCollection.displayScale))
        let frameTime = Float(max(0, time - timeOrigin))
        #if DEBUG
        let shaderTime = DialDebug.fixedTime ?? frameTime
        #else
        let shaderTime = frameTime
        #endif
        submissionSerial &+= 1
        let submission = Submission(serial: submissionSerial, revision: frameRevision, generation: input.generation,
                                    captionsReady: captionsReady, frame: frame)
        let slot = (~inFlightSlots).trailingZeroBitCount
        inFlightSlots |= 1 << slot
        inFlightCount += 1
        submittedRevision = frameRevision
        do {
            #if DEBUG
            let started = CACurrentMediaTime()
            #endif
            try renderer.encode(prepared, frame: frame, time: shaderTime, drawable: drawable,
                                highlights: highlights.values, frameSlot: slot) { [weak self] timestamp in
                #if targetEnvironment(simulator)
                MainActor.assumeIsolated { self?.receivePresentation(submission, at: timestamp) }
                #else
                DispatchQueue.main.async { [weak self] in self?.receivePresentation(submission, at: timestamp) }
                #endif
            } completed: { [weak self] completion in
                DispatchQueue.main.async { [weak self] in self?.completed(submission, slot: slot, result: completion) }
            }
            #if DEBUG
            benchmark?.encoded(seconds: CACurrentMediaTime() - started, bufferBytes: residentBufferBytes,
                               textureBytes: residentTextureBytes + renderer.targetBytes, drawCalls: prepared.drawCalls)
            #endif
        } catch {
            releaseSlot(slot)
            fail(error, generation: submission.generation)
        }
    }

    private func releaseSlot(_ slot: Int) {
        inFlightSlots &= ~(1 << slot)
        inFlightCount -= 1
    }

    private func completed(_ submission: Submission, slot: Int, result: DialRenderer.Completion) {
        releaseSlot(slot)
        #if DEBUG
        if submission.generation == adoptedGeneration { benchmark?.completed(gpuSeconds: result.gpuSeconds) }
        #endif
        if !result.success { fail(DialPackError.invalid("Metal execution"), generation: submission.generation) }
    }

    private func receivePresentation(_ submission: Submission, at timestamp: Double) {
        guard submission.generation == input?.generation, submission.serial > presentedSerial else { return }
        if timestamp == 0 {
            if submission.serial == submissionSerial { invalidateFrame() }
            return
        }
        #if targetEnvironment(simulator)
        committedFrames[committedIndex] = CommittedFrame(submission: submission, time: timestamp)
        committedIndex = (committedIndex + 1) % committedFrames.count
        #else
        didPresent(submission, at: timestamp)
        #endif
    }

    private func didPresent(_ submission: Submission, at timestamp: Double) {
        guard input?.generation == submission.generation, submission.serial > presentedSerial,
              submission.frame.viewport == bounds.size else { return }
        presentedSerial = submission.serial
        pickingFrame = submission.frame
        let captionsReady = submission.captionsReady
        #if DEBUG
        benchmark?.presented(at: timestamp)
        #endif
        #if DEBUG
        if DialDebug.fixture == "interaction", let camera, captionsReady {
            let point = prepared?.pack.manifest.areas.indices.lazy.compactMap { self.captions.labelCenter($0) }.first
            let pose = camera.snapshot
            accessibilityValue = [Double(pose.yaw), Double(pose.pitch), Double(pose.size),
                                  Double(pose.center.x), Double(pose.center.y), Double(bounds.width), Double(bounds.height),
                                  Double(point?.x ?? -1), Double(point?.y ?? -1)].map { String($0) }.joined(separator: ",")
        }
        #endif
        if captionsReady && !finalFramePresented {
            finalFramePresented = true
            #if DEBUG
            if let region = DialDebug.region, region == prepared?.pack.manifest.region {
                let marker = "dial.ready." + region
                isAccessibilityElement = true
                accessibilityIdentifier = marker
                accessibilityLabel = marker
                DialDebug.presented(region: region, width: Int(bounds.width), height: Int(bounds.height))
            }
            #endif
            input?.onPresented(submission.generation)
            #if DEBUG
            if let region = prepared?.pack.manifest.region {
                benchmark?.ready(region: region, latency: max(0, timestamp - switchStart), cached: switchCacheHit,
                                 rate: Double(OEMDisplayRefresh.maximum(for: self)), at: CACurrentMediaTime(),
                                 switchTo: input?.onBenchmarkSwitch)
            }
            #endif
            #if DEBUG
            if DialDebug.fixture == "entered", !enteredFixture {
                enteredFixture = true
                enter(0)
            }
            #endif
        }
        guard !isAnimating, submission.serial == submissionSerial, submission.revision == frameRevision else { return }
        displayLink?.isPaused = true
        lastFrameTime = nil
        #if DEBUG
        if DialDebug.fixedTime != nil { return }
        #endif
        guard captionsReady, ambient == nil, window != nil else { return }
        let timer = Timer(timeInterval: 0.083, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.invalidateFrame() }
        }
        ambient = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    #if DEBUG
    private var residentBufferBytes: Int {
        max(prepared?.bufferBytes ?? 0, preparedCache.reduce(0) { $0 + $1.bufferBytes })
    }

    private var residentTextureBytes: Int {
        max(prepared?.textureBytes ?? 0, preparedCache.reduce(0) { $0 + $1.textureBytes })
    }
    #endif

    private func clearReadyMarker() {
        #if DEBUG
        isAccessibilityElement = false
        accessibilityIdentifier = nil
        accessibilityLabel = nil
        accessibilityValue = nil
        #endif
    }

    private func fail(_ error: Error, generation: Int) {
        guard input?.generation == generation else { return }
        #if DEBUG
        DialDebug.failed(error)
        #endif
        stopClock()
        clearReadyMarker()
        input?.onError(generation)
    }

    func dispose() {
        preparing?.cancel()
        preparing = nil
        input = nil
        cancelInput()
        stopClock()
        captions.configure(areas: [], language: "")
        prepared = nil
        preparedCache.removeAll()
    }
}

#if !targetEnvironment(simulator)
extension DialMetalCanvas: @preconcurrency CAMetalDisplayLinkDelegate {
    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        render(time: update.targetPresentationTimestamp, drawable: update.drawable)
    }
}
#endif

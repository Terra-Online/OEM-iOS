import MetalKit
import os
import SwiftUI

struct LayerMetalView: UIViewRepresentable {
    let scenes: [LayerSceneData]
    let mode: LayerRenderMode
    let floor: Int?
    let resetToken: Int
    let showsLandmarks: Bool
    let playsMotion: Bool
    let normalizeElevation: Bool
    var hiddenFacilities: Set<String> = []
    var elevationSlice: Float?
    var focusPointID: String?
    var zoomStep = 0
    var hudObstacles: [CGRect] = []
    let travel: LayerPreviewState.PortalTravel?
    let onTravel: (LayerPortal) -> Void
    let onArrival: (Int, Bool) -> Void
    let onPortal: (String, String, String) -> Void
    let onFloor: (Int?) -> Void
    let onPoint: (String) -> Void
    @Environment(MapState.self) private var map
    @Environment(\.colorScheme) private var scheme

    init(scenes: [LayerSceneData], mode: LayerRenderMode, floor: Int?, resetToken: Int, showsLandmarks: Bool,
         playsMotion: Bool, normalizeElevation: Bool, hiddenFacilities: Set<String> = [], elevationSlice: Float? = nil,
         focusPointID: String? = nil, zoomStep: Int = 0, hudObstacles: [CGRect] = [],
         travel: LayerPreviewState.PortalTravel? = nil, onTravel: ((LayerPortal) -> Void)? = nil,
         onArrival: @escaping (Int, Bool) -> Void = { _, _ in }, onPortal: @escaping (String,String,String) -> Void,
         onFloor: @escaping (Int?) -> Void, onPoint: @escaping (String) -> Void) {
        self.scenes = scenes
        self.mode = mode
        self.floor = floor
        self.resetToken = resetToken
        self.showsLandmarks = showsLandmarks
        self.playsMotion = playsMotion
        self.normalizeElevation = normalizeElevation
        self.hiddenFacilities = hiddenFacilities
        self.elevationSlice = elevationSlice
        self.focusPointID = focusPointID
        self.zoomStep = zoomStep
        self.hudObstacles = hudObstacles
        self.travel = travel
        self.onTravel = onTravel ?? { onPortal($0.regionKey, $0.subregion, $0.target) }
        self.onArrival = onArrival
        self.onPortal = onPortal
        self.onFloor = onFloor
        self.onPoint = onPoint
    }

    func makeUIView(context: Context) -> LayerMetalCanvas {
        LayerMetalCanvas(frame: .zero, device: MTLCreateSystemDefaultDevice())
    }

    func updateUIView(_ view: LayerMetalCanvas, context: Context) {
        view.update(self, map: map, dark: scheme == .dark)
    }

    static func dismantleUIView(_ view: LayerMetalCanvas, coordinator: ()) { view.dispose() }
}

// A drawable may wait for the compositor. Keep at most one ahead of the display clock.
private final class LayerDrawableSource: Sendable {
    private struct State {
        var generation = 0
        var requesting = false
        var ready: CAMetalDrawable?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let queue = DispatchQueue(label: "map.layers.drawable", qos: .userInteractive)

    func request(from layer: CAMetalLayer) {
        let generation = state.withLock { value -> Int? in
            guard !value.requesting, value.ready == nil else { return nil }
            value.requesting = true
            return value.generation
        }
        guard let generation else { return }
        queue.async { [state] in
            autoreleasepool {
                let drawable = layer.nextDrawable()
                state.withLock { value in
                    if value.generation == generation { value.ready = drawable }
                    value.requesting = false
                }
            }
        }
    }

    func take() -> CAMetalDrawable? {
        state.withLock { value in
            let ready = value.ready
            value.ready = nil
            return ready
        }
    }

    func discard() {
        state.withLock { value in
            value.generation &+= 1
            value.ready = nil
        }
    }
}

@MainActor final class LayerMetalCanvas: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
    private let device: MTLDevice?
    private let depthFormat = MTLPixelFormat.depth32Float
    private var depthTarget: MTLTexture?
    private var multisampleTarget: MTLTexture?
    private var camera = LayerCamera()
    private struct Flight {
        let request: LayerPreviewState.PortalTravel
        let data: LayerGraphics.Prepared
        let destination: LayerCamera
        let camera: LayerCamera
        let translation: SIMD3<Float>
        let duration: Double
        let arc: Float
        let start: CFTimeInterval
        var arrived = false
    }
    private var flight: Flight?
    private var preparingFlight: Task<Void, Never>?
    private var overlays = LayerOverlays()
    private var arrivalOverlays: LayerOverlays?
    private var returnOverlays: LayerOverlays?
    private var departingOverlays: LayerOverlays?
    private var arrivalDrawable: CAMetalDrawable?
    private var graphics: LayerGraphics?
    private var startingGraphics: Task<LayerGraphics?, Never>?
    private var startingFacilities: Task<LayerFacilityRenderer?, Never>?
    private var facilities: LayerFacilityRenderer?
    private var memoryKey: String?
    private var overviewPose: LayerCamera.Snapshot?
    private var selectedCaption: (tier: Int?, floorID: Int, place: SIMD3<Float>?)?
    private var prepared: LayerGraphics.Prepared?
    private var loading: Task<Void,Never>?
    private var generation = 0
    private var levels: [String] = []
    private var current: LayerMetalView?
    private weak var map: MapState?
    private var dark = false
    private var elapsed: Float = 0
    private var previous: CFTimeInterval?
    private var animated = false
    private let drawables = LayerDrawableSource()
    private var frameLink: CADisplayLink?
    private var needsFrame = true
    private weak var observedScene: UIWindowScene?
    private var lastMatrix: simd_float4x4?
    private var active = true
    private var annotationState: LayerOverlayState?
    private var atlas: MarkerAtlas?
    private var tapSequence = 0

    private func markerAtlas() -> MarkerAtlas {
        if let atlas { return atlas }
        let created = MarkerAtlas(device: device, queue: graphics?.queue, layerSprites: true) { [weak self] in
            self?.invalidate()
        }
        atlas = created
        return created
    }

    init(frame: CGRect, device: MTLDevice?) {
        self.device = device
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        metalLayer.isOpaque = false
        metalLayer.pixelFormat = .bgra8Unorm_srgb
        metalLayer.device = device
        overlays.isUserInteractionEnabled = false
        overlays.isOpaque = false
        overlays.backgroundColor = .clear
        addSubview(overlays)
        attachCamera()
        addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hovered(_:))))
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped(_:))))
    }

    private func attachCamera() {
        camera.attach(to: self) { [weak self] in self?.invalidate() }
        camera.pickPivot = { [weak self] location, completion in
            guard let self else { completion(nil); return }
            hitSurface(location) { completion($0?.position) }
        }
    }

    required init(coder: NSCoder) { fatalError() }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        frameLink?.invalidate()
        frameLink = nil
        drawables.discard()
        previous = nil
        if let observedScene {
            NotificationCenter.default.removeObserver(self, name: UIScene.didActivateNotification, object: observedScene)
        }
        observedScene = window?.windowScene
        guard let observedScene else {
            depthTarget = nil
            multisampleTarget = nil
            camera.stopMotion()
            return
        }
        NotificationCenter.default.addObserver(self, selector: #selector(sceneActivated),
                                               name: UIScene.didActivateNotification, object: observedScene)
        setNeedsLayout()
        invalidate()
    }

    @objc private func sceneActivated() {
        previous = nil
        invalidate()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let scale = traitCollection.displayScale
        let pixels = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
        if scale > 0, pixels.width > 0, pixels.height > 0, metalLayer.drawableSize != pixels {
            metalLayer.contentsScale = scale
            metalLayer.drawableSize = pixels
            drawables.discard()
            invalidate()
        }
        if overlays.frame != bounds {
            overlays.frame = bounds
            camera.resize(bounds.size)
            lastMatrix = nil
            invalidate()
        }
    }

    func update(_ input: LayerMetalView, map: MapState, dark: Bool) {
        let old = current
        self.map = map
        let themeChanged = self.dark != dark
        self.dark = dark
        current = input
        startPipelines(for: input.mode)
        let hudChanged = old?.hudObstacles != input.hudObstacles
        if hudChanged { lastMatrix = nil }
        let nextLevels = input.scenes.map(\.level)
        let newScene = old == nil || input.mode != old?.mode || nextLevels != levels
        if newScene {
            graphics?.discardSpriteBuffers()
            selectedCaption = nil
            levels = nextLevels
            if let flight, flight.arrived, input.mode == .region, nextLevels == [flight.request.destination.level] {
                generation &+= 1
                saveView()
                camera.transferInput(to: flight.destination)
                prepared = flight.data
                camera = flight.destination
                if let arrivalOverlays {
                    arrivalOverlays.frame = bounds
                    if UIAccessibility.isReduceMotionEnabled {
                        // Keep the complete source visible until its replacement is scheduled on the GPU.
                        departingOverlays = overlays
                    } else {
                        arrivalOverlays.isHidden = false
                        parkForReturn(overlays)
                    }
                    overlays = arrivalOverlays
                    self.arrivalOverlays = nil
                }
                memoryKey = input.mode.rawValue + "/" + flight.request.destination.level
                overviewPose = nil
                elapsed = 0
                previous = nil
                cancelFlight()
            } else {
                cancelFlight()
                if input.mode != .region {
                    atlas?.dispose()
                    atlas = nil
                }
                load(input)
            }
        } else if input.travel?.id != old?.travel?.id {
            cancelFlight()
            if let request = input.travel { prepareFlight(request) }
        }
        let state = LayerOverlayState(map: map, input: input, dark: dark)
        let annotationsChanged = annotationState != state || newScene
        if annotationsChanged {
            annotationState = state
            rebuildOverlays()
        }
        if !newScene && old?.resetToken != input.resetToken { camera.resetOverview() }
        if !newScene && old?.floor != input.floor {
            if let selection = selectedCaption, selection.tier == input.floor {
                focusCaption(tier: selection.tier, floorID: selection.floorID, place: selection.place)
            } else {
                focusFloor(input.floor)
            }
            selectedCaption = nil
        }
        if !newScene && old?.focusPointID != input.focusPointID { focusPoint() }
        if let old, old.zoomStep != input.zoomStep {
            camera.zoom(by: pow(2, Float(input.zoomStep - old.zoomStep) * 0.5))
        }
        setAnimation()
        if annotationsChanged || themeChanged || hudChanged || old?.showsLandmarks != input.showsLandmarks ||
            old?.normalizeElevation != input.normalizeElevation || old?.hiddenFacilities != input.hiddenFacilities ||
            old?.travel?.id != input.travel?.id {
            invalidate()
        }
    }

    // Start pipeline compilation while the store is reading the selected scene.
    private func startPipelines(for mode: LayerRenderMode) {
        guard let device else { return }
        if graphics == nil && startingGraphics == nil {
            startingGraphics = Task.detached(priority: .userInitiated) { LayerGraphics(device: device) }
        }
        if mode != .dial && facilities == nil && startingFacilities == nil {
            let color = metalLayer.pixelFormat, depth = depthFormat
            let samples = graphics?.samples ?? LayerGraphics.sampleCount(for: device)
            startingFacilities = Task.detached(priority: .userInitiated) {
                try? LayerFacilityRenderer(device: device, colorFormat: color, depthFormat: depth, sampleCount: samples)
            }
        }
    }

    private func parkForReturn(_ surface: LayerOverlays) {
        returnOverlays?.retireFromCanvas()
        if surface.parkForReturn() {
            returnOverlays = surface
        } else {
            surface.retireFromCanvas()
            returnOverlays = nil
        }
    }

    private func discardPendingPresentation() {
        departingOverlays?.retireFromCanvas()
        departingOverlays = nil
        arrivalDrawable = nil
        overlays.isHidden = false
    }

    private func load(_ input: LayerMetalView) {
        discardPendingPresentation()
        loading?.cancel()
        loading = nil
        saveView()
        memoryKey = nil
        overviewPose = nil
        generation += 1
        let revision = generation
        prepared = nil
        isHidden = true
        returnOverlays?.retireFromCanvas()
        returnOverlays = nil
        overlays.clear()
        elapsed = 0
        previous = nil
        guard !input.scenes.isEmpty else { return }
        let existing = graphics, startup = startingGraphics, scenes = input.scenes, mode = input.mode
        let facilityStartup = mode == .dial ? nil : startingFacilities
        let work = Task.detached(priority: .userInitiated) { () -> (LayerGraphics, LayerGraphics.Prepared)? in
            let engine: LayerGraphics?
            if let existing { engine = existing } else { engine = await startup?.value }
            try Task.checkCancellation()
            guard let engine, let geometry = try engine.prepare(scenes, mode: mode) else { return nil }
            return (engine, geometry)
        }
        loading = Task { [weak self] in
            do {
                let result = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                let facilityRenderer = await facilityStartup?.value
                guard let self, self.generation == revision, !Task.isCancelled else { return }
                self.startingGraphics = nil
                if facilityStartup != nil { self.startingFacilities = nil }
                self.loading = nil
                guard let (engine,data) = result else { return }
                self.isHidden = false
                self.graphics = engine
                self.prepared = data
                if let facilityRenderer { self.facilities = facilityRenderer }
                self.camera.configure(level: scenes[0].level, minimum: data.min, maximum: data.max, terrainExtent: data.terrainExtent,
                                      landmarks: data.landmarks, portals: data.portals, overview: mode != .region)
                self.memoryKey = mode.rawValue + "/" + (mode == .region ? scenes[0].level : scenes[0].regionKey)
                if let key = self.memoryKey { self.camera.restore(for: key) }
                if let floor = self.current?.floor { self.focusFloor(floor) }
                self.focusPoint()
                self.rebuildOverlays()
                if let request = self.current?.travel { self.prepareFlight(request) }
                self.setAnimation()
                self.invalidate()
            } catch {
                if !Task.isCancelled { NSLog("3D Lite scene: %@", error.localizedDescription) }
            }
        }
    }

    private func cancelFlight() {
        preparingFlight?.cancel()
        preparingFlight = nil
        if flight != nil { camera.setOrbitEnabled(true) }
        flight = nil
        arrivalOverlays?.retireFromCanvas()
        arrivalOverlays = nil
        overlays.alpha = 1
        lastMatrix = nil
    }

    private func prepareFlight(_ request: LayerPreviewState.PortalTravel) {
        guard let graphics, let source = prepared, current?.scenes.first?.level == request.sourceLevel else { return }
        let work = Task.detached(priority: .userInitiated) {
            try graphics.prepare([request.destination], mode: .region)
        }
        preparingFlight = Task { [weak self] in
            let data = try? await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, let self, let current, current.travel?.id == request.id else { return }
            guard let data else { current.onArrival(request.id, false); return }

            let destination = LayerCamera()
            destination.matchViewport(of: camera)
            destination.configure(level: request.portal.target, minimum: data.min, maximum: data.max, terrainExtent: data.terrainExtent,
                                  landmarks: data.landmarks, portals: data.portals, arrival: data.frame.world(request.portal.arrival))
            destination.restore(for: LayerRenderMode.region.rawValue + "/" + request.portal.target)
            let translation = source.frame.translation(from: data.frame, sourceLevel: request.sourceLevel, portal: request.portal)
            if let map {
                let overlay: LayerOverlays
                if let cached = returnOverlays, cached.resumeReturn(to: request.destination.level, map: map) {
                    overlay = cached
                    returnOverlays = nil
                } else {
                    overlay = overlays.arrivalSurface(frame: bounds)
                    addSubview(overlay)
                }
                arrivalOverlays = overlay
                // Normal travel overlaps staging. A motionless cut stays in the source until ready.
                while let latest = self.current, latest.travel?.id == request.id, !Task.isCancelled {
                    destination.matchViewport(of: camera)
                    if refreshArrival(overlay, request: request, data: data, destination: destination, input: latest, map: map) { break }
                    if !UIAccessibility.isReduceMotionEnabled { break }
                    await overlay.waitForVisibleCaptions()
                }
                guard !Task.isCancelled, self.current?.travel?.id == request.id else { return }
            }
            preparingFlight = nil
            let crossing = camera.crossing(to: destination, translation: translation)
            camera.setOrbitEnabled(false)
            flight = Flight(request: request, data: data, destination: destination, camera: LayerCamera(), translation: translation,
                            duration: 0.4 + 0.42 * Double(min(1, crossing / 2)), arc: min(1.1, crossing * 0.55),
                            start: CACurrentMediaTime())
            if UIAccessibility.isReduceMotionEnabled {
                flight?.arrived = true
                current.onArrival(request.id, true)
            }
            setAnimation()
            invalidate()
        }
    }

    private func refreshArrival(_ overlay: LayerOverlays, request: LayerPreviewState.PortalTravel,
                                data: LayerGraphics.Prepared, destination: LayerCamera, input: LayerMetalView, map: MapState) -> Bool {
        overlay.frame = bounds
        let hud = input.hudObstacles.map { overlay.convert($0, from: nil) }
        return overlay.prepareArrival(scene: request.destination, data: data, camera: destination, map: map,
                                      state: LayerOverlayState(map: map, input: input, dark: dark, arrival: true), hud: hud)
    }

    private func rebuildOverlays() {
        guard let data = prepared, let input = current, let map, let state = annotationState else { return }
        overlays.prepare(input: input, data: data, map: map, state: state, atlas: markerAtlas)
        atlas?.flush()
        lastMatrix = nil
    }

    private func focusFloor(_ tier: Int?) {
        guard let data = prepared, let input = current, input.mode == .region else { return }
        guard let tier else {
            if let pose = overviewPose { camera.restore(pose) } else { camera.reset() }
            overviewPose = nil
            return
        }
        if overviewPose == nil { overviewPose = camera.snapshot }
        // Both static and animated batches expose the original floor geometry here.
        let meshes = data.batches.compactMap { batch in
            !batch.geometry.landmark && batch.tier == tier ? batch.geometry.positions : nil
        }
        camera.fit(floorMeshes: meshes, frame: data.frame)
    }

    private func focusCaption(tier: Int?, floorID: Int, place: SIMD3<Float>?) {
        guard let data = prepared else { return }
        if tier != nil && overviewPose == nil { overviewPose = camera.snapshot }
        if tier == nil && place == nil {
            focusFloor(nil)
            return
        }
        let floor = tier.flatMap { _ in data.batches.first { $0.track == nil && $0.geometry.floor == floorID } }
        if let floor {
            camera.focusCaption(at: place, floor: floor.worldPositions, inset: captionInsets())
        } else {
            camera.focusCaption(at: place, floor: EmptyCollection<SIMD3<Float>>(), inset: captionInsets())
        }
    }

    private func captionInsets() -> CGSize {
        let boxes = current?.hudObstacles.map { overlays.convert($0, from: nil) } ?? []
        if traitCollection.horizontalSizeClass == .compact || bounds.width < 680 {
            let bottomBar = boxes.filter { $0.width > bounds.width * 0.45 && $0.midY > bounds.height * 0.75 }
            return CGSize(width: 0, height: bottomBar.map { max(0, bounds.maxY - $0.minY) }.max() ?? 0)
        }
        let sidePanel = boxes.filter { $0.minX <= 1 && $0.height > bounds.height * 0.65 }
        return CGSize(width: min(bounds.width * 0.55, sidePanel.map(\.maxX).max() ?? 0), height: 0)
    }

    private func focusPoint() {
        guard let input = current, let id = input.focusPointID, let data = prepared,
              let anchor = input.scenes.first?.points[id] else { return }
        camera.fit(points: [data.frame.world(anchor.position)])
    }

    private func invalidate() {
        needsFrame = true
        guard active, window != nil, !isHidden, prepared != nil else { return }
        if frameLink?.isPaused != false { drawables.request(from: metalLayer) }
        if let frameLink {
            if frameLink.isPaused { frameLink.isPaused = false }
        } else {
            let link = CADisplayLink(target: self, selector: #selector(advanceFrame(_:)))
            OEMDisplayRefresh.configure(link, for: self)
            frameLink = link
            link.add(to: .main, forMode: .common)
        }
    }

    @objc private func advanceFrame(_ link: CADisplayLink) {
        guard active, observedScene?.activationState == .foregroundActive, !isHidden, prepared != nil,
              bounds.width > 0, bounds.height > 0 else {
            link.isPaused = true
            drawables.discard()
            return
        }
        guard arrivalDrawable == nil else { return }
        let timestamp = link.targetTimestamp
        camera.advance(to: timestamp)
        if needsFrame || animated || flight != nil {
            guard let drawable = drawables.take() else {
                drawables.request(from: metalLayer)
                return
            }
            needsFrame = false
            draw(drawable: drawable, timestamp: timestamp)
            drawables.request(from: metalLayer)
        } else if !camera.isAnimating {
            // Keep one tick of look-ahead during a gesture, and release it when input stops.
            link.isPaused = true
            drawables.discard()
        }
    }

    private func setAnimation() {
        let moving = current?.playsMotion == true && prepared?.animates == true && !UIAccessibility.isReduceMotionEnabled
        if moving != animated {
            animated = moving
            if !moving { previous = nil }
            invalidate()
        }
    }

    private func smoothProgress(_ value: Double) -> Float {
        let t = Float(min(1, max(0, value)))
        return t * t * (3 - 2 * t)
    }

    private func renderPass(for texture: MTLTexture, samples: Int) -> MTLRenderPassDescriptor? {
        guard let device else { return nil }
        if depthTarget?.width != texture.width || depthTarget?.height != texture.height || depthTarget?.sampleCount != samples {
            let target = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: depthFormat, width: texture.width,
                                                                   height: texture.height, mipmapped: false)
            target.textureType = samples > 1 ? .type2DMultisample : .type2D
            target.sampleCount = samples
            target.usage = .renderTarget
            target.storageMode = .private
            #if !targetEnvironment(simulator)
            if device.supportsFamily(.apple1) { target.storageMode = .memoryless }
            #endif
            guard let depth = device.makeTexture(descriptor: target) else { return nil }
            target.pixelFormat = texture.pixelFormat
            let color = samples > 1 ? device.makeTexture(descriptor: target) : nil
            guard samples == 1 || color != nil else { return nil }
            depthTarget = depth
            multisampleTarget = color
        }
        let pass = MTLRenderPassDescriptor()
        let color = pass.colorAttachments[0]!
        color.texture = multisampleTarget ?? texture
        color.loadAction = .clear
        color.storeAction = samples > 1 ? .multisampleResolve : .store
        if samples > 1 { color.resolveTexture = texture }
        pass.depthAttachment.texture = depthTarget
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 1
        return pass
    }

    private func draw(drawable: CAMetalDrawable, timestamp: CFTimeInterval) {
        guard active, !isHidden, prepared != nil, let current, let graphics else { return }
        guard let pass = renderPass(for: drawable.texture, samples: graphics.samples),
              let command = graphics.queue.makeCommandBuffer() else {
            needsFrame = true
            return
        }
        let dial = current.mode == .dial
        pass.colorAttachments[0].clearColor = dial
            ? MTLClearColor(red: 0.0252, green: 0.0331, blue: 0.0382, alpha: 1)
            : MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return }
        let now = timestamp
        if animated {
            if let previous { elapsed += Float(min(0.1, now - previous)) }
            previous = now
        }
        var renderCamera = camera
        var sourceOpacity: Float = 1
        var arrived: Int?
        if let flight {
            let time = UIAccessibility.isReduceMotionEnabled ? flight.duration : max(0, now - flight.start)
            let progress = smoothProgress(time / flight.duration)
            renderCamera = flight.camera
            flight.destination.matchViewport(of: camera)
            renderCamera.interpolate(from: camera, to: flight.destination, translation: flight.translation,
                                     progress: progress, arc: flight.arc)
            var transform = matrix_identity_float4x4
            transform.columns.3 = SIMD4(flight.translation, 1)
            sourceOpacity = 1 - smoothProgress((time - 0.040) / max(0.240, flight.duration * 0.58))
            let previewOpacity = smoothProgress(time / (flight.duration * 0.78))
            graphics.encode(encoder, data: flight.data, scenes: [flight.request.destination],
                            projection: renderCamera.matrix * transform, mode: .region, floor: nil, showsLandmarks: false,
                            normalize: current.normalizeElevation, dark: dark, elapsed: 0, opacity: previewOpacity, terrainOnly: true)
            if time >= flight.duration && !flight.arrived {
                let ready: Bool
                if let overlay = arrivalOverlays, let map {
                    ready = refreshArrival(overlay, request: flight.request, data: flight.data,
                                           destination: flight.destination, input: current, map: map)
                } else {
                    ready = true
                }
                if ready {
                    self.flight?.arrived = true
                    arrived = flight.request.id
                }
            }
        }
        overlays.alpha = CGFloat(sourceOpacity)
        if let data = prepared, sourceOpacity > 0 {
            graphics.encode(encoder, data: data, scenes: current.scenes, projection: renderCamera.matrix,
                mode: current.mode, floor: current.floor, showsLandmarks: current.showsLandmarks,
                normalize: current.normalizeElevation, dark: dark, elapsed: elapsed, elevationSlice: current.elevationSlice, opacity: sourceOpacity)
            if current.mode != .dial {
                facilities?.draw(encoder: encoder, batches: data.facilities, camera: renderCamera, size: bounds.size, floor: current.floor, dark: dark,
                                 hidden: current.hiddenFacilities, opacity: sourceOpacity)
            }
            let projectionChanged = lastMatrix == nil || !simd_equal(lastMatrix!, renderCamera.matrix)
            if projectionChanged {
                overlays.project(camera: renderCamera, hud: current.hudObstacles.map { overlays.convert($0, from: nil) })
                lastMatrix = renderCamera.matrix
            }
            if let atlas, !overlays.sprites.isEmpty {
                graphics.drawSprites(encoder, overlays: overlays, atlas: atlas, size: bounds.size, projection: renderCamera.matrix, opacity: sourceOpacity,
                                     command: command, projectionChanged: projectionChanged)
            } else {
                graphics.discardSpriteBuffers()
            }
        }
        encoder.endEncoding()
        if departingOverlays != nil {
            presentArrival(drawable, after: command)
        } else {
            command.present(drawable)
            command.commit()
        }
        if let arrived { current.onArrival(arrived, true) }
    }

    private func presentArrival(_ drawable: CAMetalDrawable, after command: MTLCommandBuffer) {
        let revision = generation
        arrivalDrawable = drawable
        command.addScheduledHandler { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.active, self.generation == revision,
                      let outgoing = self.departingOverlays, let drawable = self.arrivalDrawable else { return }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                self.metalLayer.presentsWithTransaction = true
                self.parkForReturn(outgoing)
                self.overlays.isHidden = false
                drawable.present()
                CATransaction.commit()
                self.metalLayer.presentsWithTransaction = false
                self.departingOverlays = nil
                self.arrivalDrawable = nil
            }
        }
        command.commit()
    }

    private func hitSurface(_ location: CGPoint, completion: @escaping @MainActor (LayerGraphics.Hit?) -> Void) {
        guard let graphics, let data = prepared, let current, flight == nil else { completion(nil); return }
        let revision = generation, floor = current.floor, slice = current.elevationSlice
        graphics.hit(at: location, size: bounds.size, matrix: camera.matrix, data: data,
                     scenes: current.scenes, mode: current.mode, floor: current.floor, elevationSlice: current.elevationSlice) { [weak self] hit in
            guard let self, active, generation == revision, flight == nil,
                  self.current?.floor == floor, self.current?.elevationSlice == slice else {
                completion(nil)
                return
            }
            completion(hit)
        }
    }

    @objc private func hovered(_ gesture: UIHoverGestureRecognizer) {
        overlays.highlight(at: gesture.state == .ended || gesture.state == .cancelled ? nil : gesture.location(in: self))
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        tapSequence &+= 1
        super.touchesBegan(touches, with: event)
        overlays.highlight(at: touches.first?.location(in: self))
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesMoved(touches, with: event)
        overlays.highlight(at: nil)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        overlays.highlight(at: nil)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesCancelled(touches, with: event)
        overlays.highlight(at: nil)
    }

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        let location = gesture.location(in: self)
        guard let current, departingOverlays == nil else { return }
        if let flight {
            if !flight.arrived, overlays.alpha > 0.01,
               case .portal(let portal) = overlays.target(at: location, terrain: nil, camera: flight.camera) {
                current.onTravel(portal)
            }
            return
        }
        tapSequence &+= 1
        if let target = overlays.directTarget(at: location) {
            select(target, hit: nil, current: current)
            return
        }
        let sequence = tapSequence, revision = generation, projection = camera.matrix, size = bounds.size
        let annotations = annotationState
        hitSurface(location) { [weak self] hit in
            guard let self, active, sequence == tapSequence, generation == revision, flight == nil,
                  size == bounds.size, simd_equal(projection, camera.matrix),
                  annotations == annotationState, let latest = self.current else { return }
            let target = overlays.target(at: location, terrain: hit?.position, camera: camera)
            select(target, hit: hit, current: latest)
        }
    }

    private func select(_ target: LayerOverlays.Target?, hit: LayerGraphics.Hit?, current: LayerMetalView) {
        if let target {
            switch target {
            case .point(let id): current.onPoint(id)
            case .portal(let portal): current.onTravel(portal)
            case .region(let region, let subregion, let level): current.onPortal(region, subregion, level)
            case .label(let number, let floorID, let place):
                let tier = number == 0 ? nil : number
                if current.floor == tier {
                    focusCaption(tier: tier, floorID: floorID, place: place)
                } else {
                    selectedCaption = (tier, floorID, place)
                }
                current.onFloor(tier)
            }
        } else if let hit {
            if current.mode == .region { current.onFloor(hit.batch.tier.flatMap { $0 == 0 ? nil : $0 }) }
            else {
                let area = current.scenes[hit.batch.area]
                current.onPortal(area.regionKey, area.subregion, area.level)
            }
        }
    }

    private func saveView() {
        if let key = memoryKey { camera.save(for: key) }
    }

    func dispose() {
        cancelFlight()
        saveView()
        active = false
        discardPendingPresentation()
        frameLink?.invalidate()
        frameLink = nil
        drawables.discard()
        generation += 1
        loading?.cancel()
        camera.detach()
        returnOverlays?.retireFromCanvas()
        returnOverlays = nil
        overlays.dispose()
        atlas?.dispose()
        atlas = nil
        loading = nil
        current = nil
        prepared = nil
        startingGraphics?.cancel()
        startingFacilities?.cancel()
        startingGraphics = nil
        startingFacilities = nil
        facilities = nil
        graphics = nil
        multisampleTarget = nil
        depthTarget = nil
    }
}

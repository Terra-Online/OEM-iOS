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
    let hiddenFacilities: Set<String>
    let elevationSlice: Float?
    let focusPointID: String?
    let zoomStep: Int
    let hudObstacles: [CGRect]
    let trackerSample: TrackerSample?
    let trackerView: LayerTrackerViewState
    let trackerHUD: CGSize
    let onTrackerPreference: (LayerTrackerPreference) -> Void
    let canTravel: (Int) -> Bool
    let onInteraction: (Bool) -> Void
    let travel: LayerPreviewState.PortalTravel?
    let onTravel: (LayerPortal) -> Void
    let onArrival: (Int, Bool) -> Void
    let onPortal: (String, String, String) -> Void
    let onFloor: (Int?) -> Void
    let onPoint: (String) -> Void
    @Environment(MapState.self) private var map
    @Environment(\.colorScheme) private var scheme

    func makeUIView(context: Context) -> LayerMetalCanvas {
        LayerMetalCanvas(frame: .zero, device: MTLCreateSystemDefaultDevice())
    }

    func updateUIView(_ view: LayerMetalCanvas, context: Context) {
        view.update(self, map: map, dark: scheme == .dark)
    }

    static func dismantleUIView(_ view: LayerMetalCanvas, coordinator: ()) { view.dispose() }
}

#if targetEnvironment(simulator)
// A drawable may wait for the compositor. Keep at most one ahead of the display clock.
final class LayerDrawableSource: Sendable {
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

#endif

@MainActor final class LayerMetalCanvas: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
    private let device: MTLDevice?
    private let depthFormat = MTLPixelFormat.depth32Float
    private let colorPass = MTLRenderPassDescriptor()
    private var shadowCache: LayerShadowCache?
    private var flightShadowCache: LayerShadowCache?
    private var depthTarget: MTLTexture?
    private var multisampleTarget: MTLTexture?
    private var camera = LayerCamera()
    private var tracker: LayerTrackerCamera?
    private var trackerSight: LayerTerrainSight?
    private var trackerCursor: LayerTrackerCursorPose?
    private var trackerRenderer: LayerTrackerCursorRenderer?
    private var trackerDecor = LayerTrackerDecoration()
    private let terrainBudget = LayerTerrainBudget()
    private let supportQuery = LayerTerrainQuery()
    private let groundQuery = LayerTerrainQuery()
    private var supportKey: UInt64?
    private var supportPending = false
    private var groundPending = false
    private var groundPosition: SIMD3<Float>?
    private var groundStarted = -Double.infinity
    private var trackerVisibility = [LayerTerrainVisibility]()
    private var trackerVisibilityRevision = 0
    private var trackerLandscapeReady = false
    private var trackerAnimating = false
    private var trackerWake: Task<Void, Never>?
    private var trackerDeadline = Double.infinity
    private var trackerPreference: LayerTrackerPreference?
    private var trackWasSettling = false
    private static let trackerLog = OSLog(subsystem: "org.opendfieldmap.ios", category: "LayerTracker")
    #if DEBUG
    private let trackerBenchmark = LaunchOptions.value("--layer-locator-benchmark-seconds=").flatMap(Double.init)
    private let surfaceFixture = LaunchOptions.value("--layer-surface-fixture=")
    private let orbitBenchmark = LaunchOptions.value("--layer-surface-orbit-seconds=").flatMap(Double.init)
    private var benchmarkPose: LayerTrackerPose?
    private var benchmarkShadowPasses = 0
    private var benchmarkCPUSamples = [Double]()
    private var benchmarkStart: Double?
    private var benchmarkFrames = 0
    private var benchmarkCPU = 0.0, benchmarkSim = 0.0, benchmarkBVH = 0.0, benchmarkOverlay = 0.0, benchmarkEncode = 0.0
    private let benchmarkGPU = OSAllocatedUnfairLock(initialState: [Double]())
    private var benchmarkDeferrals = 0, benchmarkQueries = 0
    private var benchmarkClock = 0.0
    private var benchmarkClockIntervals = 0
    private var benchmarkPreviousTimestamp: Double?
    private var fixturePresented: String?
    #endif

    private func configureTracker(_ data: LayerGraphics.Prepared?, mode: LayerRenderMode) {
        trackerWake?.cancel(); trackerWake = nil; trackerDeadline = .infinity
        tracker = nil; trackerSight = nil; trackerCursor = nil
        trackerVisibility.removeAll(keepingCapacity: true)
        trackerLandscapeReady = false
        trackerAnimating = false
        resetTrackerQueries()
        guard mode == .region, let data else { return }
        tracker = LayerTrackerCamera(world: data.frame, direction: camera.trackerDirection, span: camera.trackerSpan)
        trackerSight = LayerTerrainSight(world: data.frame)
        trackerPreference = current?.trackerView.preference
        if trackerRenderer == nil, let graphics {
            do { trackerRenderer = try LayerTrackerCursorRenderer(device: graphics.device, samples: graphics.samples) }
            catch { NSLog("Layers tracker pipeline: %@", error.localizedDescription) }
        }
        updateTrackerInput()
    }

    private func resetTrackerQueries() {
        supportKey = nil; supportPending = false
        groundStarted = -.infinity; groundPosition = nil; groundPending = false
        trackerDecor = LayerTrackerDecoration()
        tracker?.invalidateSupport()
        trackerSight?.cancel(reset: true)
        trackerVisibilityRevision &+= 1
    }

    private func updateTrackerInput() {
        guard let input = current, let tracker else { return }
        tracker.setView(input.trackerView)
        let sample = input.trackerView.mode == .off ? nil : input.trackerSample.flatMap { $0.level == levels.first ? $0 : nil }
        if tracker.setSample(sample) {
            if sample == nil {
                trackerCursor = nil
                resetTrackerQueries()
            }
            invalidate()
        }
        if input.trackerView.mode == .off { camera.endTracker() }
    }

    private func updateTerrainVisibility(_ input: LayerMetalView, data: LayerGraphics.Prepared, motion: Float) {
        guard let span = input.scenes.first?.elevation else { return }
        if !trackerLandscapeReady {
            trackerVisibility = data.terrain.map {
                LayerGraphics.terrainVisibility($0, data: data, span: span, floor: input.floor,
                    slice: input.elevationSlice, landmarks: input.showsLandmarks, elapsed: motion)
            }
            trackerLandscapeReady = true
        } else if animated {
            for i in data.terrain.indices where data.terrain[i].landmark {
                let mesh = data.terrain[i]
                guard data.batches[mesh.batch].geometry.rotor != nil else { continue }
                trackerVisibility[i].inverse = LayerGraphics.model(data.batches[mesh.batch], frame: data.frame, elapsed: motion).inverse
            }
        }
    }

    private func updateTracker(_ time: Double) {
        guard let tracker, let input = current, let data = prepared, input.mode == .region else { return }
        let reduced = UIAccessibility.isReduceMotionEnabled
        let layout = camera.trackerFrame(hud: input.trackerHUD, reducedMotion: reduced, active: input.trackerView.mode != .off)
        let canWrite = flight == nil && !camera.hasExplicitMotion && !camera.interacting
        if trackWasSettling && !camera.isAnimating { tracker.finishInput(pose: camera.trackerPose) }
        trackWasSettling = camera.isAnimating
        let now = time * 1000
        let simStart = CACurrentMediaTime()
        os_signpost(.begin, log: Self.trackerLog, name: "Tracker simulation")
        let output = tracker.update(now: now, frame: layout, current: camera.trackerPose, canWrite: canWrite)
        if let pose = output.pose { camera.applyTracker(pose) }
        os_signpost(.end, log: Self.trackerLog, name: "Tracker simulation")
        #if DEBUG
        if benchmarkStart != nil { benchmarkSim += CACurrentMediaTime() - simStart }
        #endif
        if tracker.savedPreference != trackerPreference, tracker.sample != nil {
            let value = tracker.savedPreference
            trackerPreference = value
            if value != input.trackerView.preference {
                let binding = input.trackerView.binding
                Task { @MainActor [weak self] in
                    guard self?.current?.trackerView.binding == binding else { return }
                    self?.current?.onTrackerPreference(value)
                }
            }
        }
        if trackerCursor != output.cursor { trackerCursor = output.cursor; needsFrame = true }
        trackerAnimating = output.animating
        guard let sample = tracker.sample, let cursor = output.cursor else {
            armTrackerWake(.infinity)
            return
        }
        let bvhStart = CACurrentMediaTime()
        os_signpost(.begin, log: Self.trackerLog, name: "Tracker BVH")
        terrainBudget.begin(now)
        updateTerrainVisibility(input, data: data, motion: elapsed)
        var deadline = output.deadline
        if sample.sequence != supportKey {
            let point = data.frame.world(sample.position)
            supportQuery.start(LayerTerrainRay(origin: point + [0, 0.08, 0], direction: [0, -1, 0]),
                               kind: .support, visibility: trackerVisibility)
            supportPending = true
            supportKey = sample.sequence
        }
        if supportPending {
            switch supportQuery.advance(data.terrain, budget: terrainBudget) {
            case .pending: deadline = min(deadline, terrainBudget.deadline)
            case .miss:
                tracker.setSupport(sequence: sample.sequence, clearance: nil, now: now)
                supportPending = false
                deadline = min(deadline, now)
            case .hit(let distance):
                let y = data.frame.worldY(sample.position.y) + 0.08 - distance
                tracker.setSupport(sequence: sample.sequence, clearance: sample.position.y - data.frame.gameY(y), now: now)
                supportPending = false
                deadline = min(deadline, now)
            }
        }
        let oldGround = trackerDecor
        let decorating = trackerDecor.update(cursor: cursor, now: now, reduced: reduced)
        if !groundPending && groundPosition.map({ simd_distance_squared($0, cursor.position) > 1e-12 }) != false {
            if now >= groundStarted + 100 {
                groundStarted = now
                groundPosition = cursor.position
                groundQuery.start(LayerTerrainRay(origin: cursor.position + [0, 0.08, 0], direction: [0, -1, 0], near: 0.08 - 1e-7),
                                  kind: .decoration, visibility: trackerVisibility)
                groundPending = true
            } else { deadline = min(deadline, groundStarted + 100) }
        }
        if groundPending, let position = groundPosition {
            switch groundQuery.advance(data.terrain, budget: terrainBudget) {
            case .pending: deadline = min(deadline, terrainBudget.deadline)
            case .miss: trackerDecor.hit(nil); groundPending = false; deadline = min(deadline, now)
            case .hit(let distance):
                trackerDecor.hit(position.y + 0.08 - distance)
                groundPending = false
                deadline = min(deadline, now)
            }
        }
        if decorating || oldGround.alpha != trackerDecor.alpha || oldGround.groundY != trackerDecor.groundY ||
            oldGround.pulse != trackerDecor.pulse {
            needsFrame = true
            trackerAnimating = trackerAnimating || decorating
        }
        if canWrite, tracker.terrainAllowed {
            let sight = LayerTerrainSightFrame(cursor: cursor, pose: camera.trackerPose, frame: layout,
                                               ppu: camera.pointsPerUnit, speed: cursor.moving ? tracker.horizontalSpeed : 0)
            if let trackerSight {
                deadline = min(deadline, trackerSight.update(now: now, live: sight, meshes: data.terrain,
                    visibility: trackerVisibility, revision: trackerVisibilityRevision, budget: terrainBudget, tracker: tracker))
            }
        } else { trackerSight?.cancel() }
        os_signpost(.end, log: Self.trackerLog, name: "Tracker BVH")
        #if DEBUG
        if benchmarkStart != nil { benchmarkBVH += CACurrentMediaTime() - bvhStart }
        #endif
        armTrackerWake(deadline)
    }

    private func armTrackerWake(_ deadline: Double) {
        let now = CACurrentMediaTime() * 1000
        if deadline <= now + 2 { trackerAnimating = true }
        let deadline = trackerAnimating ? .infinity : deadline
        guard abs(deadline - trackerDeadline) > 0.5 || deadline.isFinite != trackerDeadline.isFinite else { return }
        trackerWake?.cancel()
        trackerWake = nil
        trackerDeadline = deadline
        guard deadline.isFinite else { return }
        trackerWake = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(max(0, deadline - now))) } catch { return }
            self?.trackerDeadline = .infinity
            self?.trackerWake = nil
            self?.invalidate()
        }
    }

    private var canvasHUD = [CGRect]()

    private func updateHUD() {
        let viewport = bounds
        canvasHUD = (current?.hudObstacles ?? []).compactMap {
            let rect = convert($0, from: nil).insetBy(dx: -7, dy: -7).intersection(viewport)
            return rect.isEmpty || rect.isNull ? nil : rect
        }
        camera.setFramingHUD(canvasHUD)
        flight?.destination.setFramingHUD(canvasHUD)
    }

    private func plates(for scene: LayerSceneData, frame: LayerWorldFrame) -> [LayerPortalPlate] {
        guard let map else { return [] }
        return scene.portals.map { portal in
            LayerPortalPlate(world: frame.world(portal.position), bearing: [portal.bearing.y, 0, portal.bearing.x],
                size: LayerCaptionView.portalSize(title: LayerOverlays.portalTitle(portal, map: map), language: map.language))
        }
    }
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
    #if targetEnvironment(simulator)
    private let drawables = LayerDrawableSource()
    private var frameLink: CADisplayLink?
    #else
    private var frameLink: CAMetalDisplayLink?
    #endif
    private var needsFrame = true
    #if !targetEnvironment(simulator)
    private var contentRevision = 0
    private var confirmationDeadline: CFTimeInterval = 0
    private let presentedRevision = OSAllocatedUnfairLock(initialState: -1)
    #endif
    private weak var observedScene: UIWindowScene?
    private var lastMatrix: simd_float4x4?
    private var areaFocus = LayerGraphics.AreaFocus()
    private var hoverPoint: CGPoint?
    private var hoverRevision = 0
    private var hoverNeedsPick = false
    private var hoverPickPending = false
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
        #if targetEnvironment(simulator)
        drawables.discard()
        #endif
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
            #if targetEnvironment(simulator)
            drawables.discard()
            #endif
            invalidate()
        }
        if overlays.frame != bounds {
            overlays.frame = bounds
            camera.resize(bounds.size)
            updateHUD()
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
        camera.interactionChanged = { [weak self] active in
            guard let self else { return }
            if active { tracker?.hold() } else { tracker?.release(settle: camera.isAnimating, pose: camera.trackerPose) }
            current?.onInteraction(active)
            invalidate()
        }
        camera.manualInput = { [weak self] channels in
            guard let self else { return }
            tracker?.beginManual(channels, pose: camera.trackerPose)
            if !camera.interacting { trackWasSettling = true }
            invalidate()
        }
        startPipelines(for: input.mode)
        let hudChanged = old?.hudObstacles != input.hudObstacles
        if hudChanged { updateHUD(); lastMatrix = nil }
        let nextLevels = input.scenes.map(\.level)
        let newScene = old == nil || input.mode != old?.mode || nextLevels != levels
        if newScene {
            areaFocus = LayerGraphics.AreaFocus()
            hoverRevision &+= 1
            hoverNeedsPick = hoverPoint != nil
            graphics?.discardSpriteBuffers()
            selectedCaption = nil
            levels = nextLevels
            if let flight, flight.arrived, input.mode == .region, nextLevels == [flight.request.destination.level] {
                generation &+= 1
                saveView()
                camera.transferInput(to: flight.destination)
                prepared = flight.data
                shadowCache = flightShadowCache
                flightShadowCache = nil
                camera = flight.destination
                configureTracker(flight.data, mode: input.mode)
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
                configureTracker(nil, mode: input.mode)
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
        updateTrackerInput()
        if old?.trackerView.binding != input.trackerView.binding {
            trackerCursor = nil
            resetTrackerQueries()
        }
        if old?.floor != input.floor || old?.elevationSlice != input.elevationSlice {
            trackerLandscapeReady = false
            resetTrackerQueries()
        } else if old?.showsLandmarks != input.showsLandmarks || old?.playsMotion != input.playsMotion {
            trackerLandscapeReady = false
            trackerVisibilityRevision &+= 1
        }
        setAnimation()
        if old?.trackerView != input.trackerView || old?.trackerHUD != input.trackerHUD { invalidate() }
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
        shadowCache = nil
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
                                      landmarks: data.landmarks, portals: data.portals, outline: data.terrainOutline,
                                      plates: self.plates(for: scenes[0], frame: data.frame), overview: mode != .region)
                self.memoryKey = mode.rawValue + "/" + (mode == .region ? scenes[0].level : scenes[0].regionKey)
                if let key = self.memoryKey {
                    #if DEBUG
                    if !LaunchOptions.layerFixture { self.camera.restore(for: key) }
                    #else
                    self.camera.restore(for: key)
                    #endif
                }
                self.configureTracker(data, mode: mode)
                if let floor = self.current?.floor { self.focusFloor(floor) }
                self.focusPoint()
                self.rebuildOverlays()
                #if DEBUG
                if self.surfaceFixture == "contact", scenes[0].level == "map01_lv001" {
                    let pose = self.camera.trackerPose
                    let target = data.frame.world([-270.6333, 119.64, -348.6])
                    self.camera.applyTracker(LayerTrackerPose(eye: target + pose.eye - pose.target, target: target,
                                                              zoom: pose.zoom * 2.2))
                } else if self.surfaceFixture == "mesh-hover", mode == .mesh {
                    self.setHoveredArea(0)
                }
                #endif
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
        flightShadowCache = nil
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
            guard let data, current.canTravel(request.id) else { current.onArrival(request.id, false); return }
            let shadows = LayerShadowCache()
            if let command = graphics.queue.makeCommandBuffer() {
                _ = shadows.map(command: command, graphics: graphics, data: data, scenes: [request.destination],
                                mode: .region, terrainOnly: true)
                command.commit()
            }
            guard await awaitFlightInput(request) else { return }

            let destination = LayerCamera()
            destination.matchViewport(of: camera)
            destination.setFramingHUD(canvasHUD)
            destination.configure(level: request.destination.level, minimum: data.min, maximum: data.max, terrainExtent: data.terrainExtent,
                                  landmarks: data.landmarks, portals: data.portals, outline: data.terrainOutline,
                                  plates: plates(for: request.destination, frame: data.frame), arrival: request.portal.map { data.frame.world($0.arrival) })
            if request.locatorBinding == nil {
                destination.restore(for: LayerRenderMode.region.rawValue + "/" + request.destination.level)
            }
            let translation = source.frame.translation(from: data.frame, sourceLevel: request.sourceLevel,
                destinationLevel: request.destination.level, portal: request.portal, fallback: camera.locatorDeparture)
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
                guard await awaitFlightInput(request) else { return }
            }
            preparingFlight = nil
            let crossing = camera.crossing(to: destination, translation: translation)
            camera.setOrbitEnabled(false)
            flightShadowCache = shadows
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

    private func awaitFlightInput(_ request: LayerPreviewState.PortalTravel) async -> Bool {
        while !Task.isCancelled, let input = current, input.travel?.id == request.id {
            guard input.canTravel(request.id) else {
                input.onArrival(request.id, false)
                return false
            }
            if request.locatorBinding == nil || !camera.interacting { return true }
            do { try await Task.sleep(for: .milliseconds(20)) } catch { return false }
        }
        return false
    }

    private func refreshArrival(_ overlay: LayerOverlays, request: LayerPreviewState.PortalTravel,
                                data: LayerGraphics.Prepared, destination: LayerCamera, input: LayerMetalView, map: MapState) -> Bool {
        overlay.frame = bounds
        let hud = canvasHUD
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
        let boxes = canvasHUD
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
        #if !targetEnvironment(simulator)
        contentRevision &+= 1
        #endif
        guard active, window != nil, !isHidden, prepared != nil else { return }
        #if targetEnvironment(simulator)
        if frameLink?.isPaused != false { drawables.request(from: metalLayer) }
        #endif
        if let frameLink {
            if frameLink.isPaused { frameLink.isPaused = false }
        } else {
            #if targetEnvironment(simulator)
            let link = CADisplayLink(target: self, selector: #selector(advanceFrame(_:)))
            OEMDisplayRefresh.configure(link, for: self)
            #else
            let link = CAMetalDisplayLink(metalLayer: metalLayer)
            link.delegate = self
            let rate = Float(OEMDisplayRefresh.maximum(for: self))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, rate), maximum: rate, preferred: rate)
            #endif
            frameLink = link
            link.add(to: .main, forMode: .common)
        }
    }

    #if targetEnvironment(simulator)
    @objc private func advanceFrame(_ link: CADisplayLink) {
        advanceFrame(to: link.targetTimestamp, drawable: drawables.take())
        if link.isPaused { drawables.discard() } else { drawables.request(from: metalLayer) }
    }
    #endif

    private func advanceFrame(to timestamp: CFTimeInterval, drawable: @autoclosure () -> CAMetalDrawable?) {
        guard active, observedScene?.activationState == .foregroundActive, !isHidden, prepared != nil,
              bounds.width > 0, bounds.height > 0 else {
            frameLink?.isPaused = true
            return
        }
        guard arrivalDrawable == nil else { return }
        let tracing = tracker?.sample != nil
        if tracing { os_signpost(.begin, log: Self.trackerLog, name: "Tracker frame") }
        defer { if tracing { os_signpost(.end, log: Self.trackerLog, name: "Tracker frame") } }
        if let flight, !flight.arrived, current?.canTravel(flight.request.id) == false {
            cancelFlight()
            current?.onArrival(flight.request.id, false)
        }
        #if DEBUG
        let frameStart = CACurrentMediaTime()
        if benchmarkStart == nil, let shadowCache,
           orbitBenchmark != nil || (trackerBenchmark != nil && tracker?.sample != nil) {
            benchmarkStart = frameStart
            benchmarkDeferrals = terrainBudget.deferrals
            benchmarkQueries = terrainBudget.totalCalls
            benchmarkShadowPasses = shadowCache.passes
            if orbitBenchmark != nil { benchmarkPose = camera.trackerPose }
        }
        if let pose = benchmarkPose, let start = benchmarkStart, benchmarkFrames >= 0 {
            let phase = Float(frameStart - start)
            let rotation = simd_quatf(angle: sin(phase * 0.8) * 0.48, axis: SIMD3<Float>(0, 1, 0))
            camera.applyTracker(LayerTrackerPose(eye: pose.target + rotation.act(pose.eye - pose.target),
                                                target: pose.target, zoom: pose.zoom))
            if current?.mode == .mesh {
                let area = (Int(phase * 2) % (levels.count + 1))
                areaFocus.select(area == levels.count ? nil : area, count: levels.count, time: timestamp, animated: true)
            }
            needsFrame = true
        }
        #endif
        camera.advance(to: timestamp)
        updateTracker(timestamp)
        #if !targetEnvironment(simulator)
        // The first drawable after an idle period can be skipped as the screen increases its refresh rate.
        let revision = contentRevision
        let unconfirmed = !camera.isAnimating && CACurrentMediaTime() < confirmationDeadline &&
            presentedRevision.withLock { $0 < revision }
        #else
        let unconfirmed = false
        #endif
        if needsFrame || animated || flight != nil || unconfirmed {
            guard let drawable = drawable() else { return }
            #if !targetEnvironment(simulator)
            if needsFrame { confirmationDeadline = CACurrentMediaTime() + 0.20 }
            #endif
            needsFrame = areaFocus.isAnimating(at: timestamp)
            draw(drawable: drawable, timestamp: timestamp)
            #if DEBUG
            if let start = benchmarkStart, let seconds = orbitBenchmark ?? trackerBenchmark, benchmarkFrames >= 0 {
                if let previous = benchmarkPreviousTimestamp {
                    benchmarkClock += timestamp - previous
                    benchmarkClockIntervals += 1
                }
                benchmarkPreviousTimestamp = timestamp
                benchmarkFrames += 1
                let cpu = CACurrentMediaTime() - frameStart
                benchmarkCPU += cpu
                benchmarkCPUSamples.append(cpu)
                if frameStart - start >= seconds, benchmarkFrames >= 600 {
                    func percentile(_ p: Double, of sorted: [Double]) -> Double {
                        guard !sorted.isEmpty else { return -1 }
                        return 1000 * sorted[Int(ceil(p * Double(sorted.count))) - 1]
                    }
                    let count = Double(benchmarkFrames)
                    let gpu = benchmarkGPU.withLock { $0 }.sorted()
                    let cpu = benchmarkCPUSamples.sorted()
                    let gpuText = gpu.isEmpty ? "unavailable" : String(1000 * gpu.reduce(0, +) / Double(gpu.count))
                    NSLog("[LayerLocatorBenchmark] frames=%d wall=%.3f presented-frame-starts.avg.ms=%.3f CPU.avg.ms=%.3f simulation.avg.ms=%.3f BVH.avg.ms=%.3f overlays.avg.ms=%.3f encode.avg.ms=%.3f GPU.avg.ms=%@ gpu.samples=%d query.calls=%d query.deferrals=%d CPU.p95.ms=%.3f CPU.p99.ms=%.3f GPU.p95.ms=%.3f GPU.p99.ms=%.3f shadow.passes=%d",
                          benchmarkFrames, frameStart - start, 1000 * benchmarkClock / Double(max(1, benchmarkClockIntervals)),
                          1000 * benchmarkCPU / count, 1000 * benchmarkSim / count,
                          1000 * benchmarkBVH / count, 1000 * benchmarkOverlay / count, 1000 * benchmarkEncode / count,
                          gpuText, gpu.count, terrainBudget.totalCalls - benchmarkQueries, terrainBudget.deferrals - benchmarkDeferrals,
                          percentile(0.95, of: cpu), percentile(0.99, of: cpu), percentile(0.95, of: gpu), percentile(0.99, of: gpu),
                          (shadowCache?.passes ?? 0) - benchmarkShadowPasses)
                    benchmarkFrames = -1
                }
            }
            #endif
        } else if !camera.isAnimating && !trackerAnimating {
            frameLink?.isPaused = true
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
        let pass = colorPass
        let color = pass.colorAttachments[0]!
        color.texture = multisampleTarget ?? texture
        color.loadAction = .clear
        color.storeAction = samples > 1 ? .multisampleResolve : .store
        color.resolveTexture = samples > 1 ? texture : nil
        pass.depthAttachment.texture = depthTarget
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 1
        return pass
    }

    private func draw(drawable: CAMetalDrawable, timestamp: CFTimeInterval) {
        guard active, !isHidden, let data = prepared, let current, let graphics else { return }
        guard let pass = renderPass(for: drawable.texture, samples: graphics.samples),
              let command = graphics.queue.makeCommandBuffer() else {
            needsFrame = true
            return
        }
        let dial = current.mode == .dial
        pass.colorAttachments[0].clearColor = dial
            ? MTLClearColor(red: 0.0252, green: 0.0331, blue: 0.0382, alpha: 1)
            : MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        let encodingStart = CACurrentMediaTime()
        let moving = animated
        if current.mode != .dial && shadowCache == nil { shadowCache = LayerShadowCache() }
        #if DEBUG
        let firstShadow = LaunchOptions.layerFixture && shadowCache?.passes == 0
        #endif
        let sourceShadow = shadowCache?.map(command: command, graphics: graphics, data: data, scenes: current.scenes,
            mode: current.mode, floor: current.floor, slice: current.elevationSlice, moving: moving, elapsed: elapsed)
        #if DEBUG
        if firstShadow && sourceShadow != nil {
            NSLog("[LayerFirstShadow] encode.ms=%.3f texture.bytes=%d drawable=%dx%d", (CACurrentMediaTime() - encodingStart) * 1000,
                  LayerShadowCache.resolution * LayerShadowCache.resolution * 4, drawable.texture.width, drawable.texture.height)
        }
        #endif
        if shadowCache?.pending == true { needsFrame = true }
        let destinationShadow = flight.flatMap { flight in
            flightShadowCache?.map(command: command, graphics: graphics, data: flight.data,
                                   scenes: [flight.request.destination], mode: .region, terrainOnly: true)
        }
        let colorEncoder = command.makeRenderCommandEncoder(descriptor: pass)
        pass.colorAttachments[0].resolveTexture = nil
        pass.colorAttachments[0].texture = nil
        guard let encoder = colorEncoder else { command.commit(); return }
        let now = timestamp
        var overlayTime = 0.0
        os_signpost(.begin, log: Self.trackerLog, name: "Layer Metal encoding")
        if animated {
            if let previous { elapsed += Float(min(0.1, now - previous)) }
            previous = now
        }
        var renderCamera = camera
        var sourceOpacity: Float = 1
        var arrived: Int?
        if let flight {
            var time = UIAccessibility.isReduceMotionEnabled ? flight.duration : max(0, now - flight.start)
            #if DEBUG
            if surfaceFixture == "portal" {
                time = min(time, flight.duration * 0.5)
            }
            #endif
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
                            normalize: current.normalizeElevation, dark: dark, elapsed: 0, opacity: previewOpacity, terrainOnly: true, shadow: destinationShadow)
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
        if sourceOpacity > 0 {
            graphics.encode(encoder, data: data, scenes: current.scenes, projection: renderCamera.matrix,
                mode: current.mode, floor: current.floor, showsLandmarks: current.showsLandmarks,
                normalize: current.normalizeElevation, dark: dark, elapsed: elapsed, elevationSlice: current.elevationSlice, opacity: sourceOpacity,
                focus: areaFocus, timestamp: timestamp, shadow: sourceShadow)
            if current.mode != .dial {
                facilities?.draw(encoder: encoder, batches: data.facilities, camera: renderCamera, size: bounds.size, floor: current.floor, dark: dark,
                                 hidden: current.hiddenFacilities, opacity: sourceOpacity)
            }
            if let cursor = trackerCursor, flight == nil {
                trackerRenderer?.draw(encoder, cursor: cursor, decoration: trackerDecor, projection: renderCamera.matrix,
                    ppu: renderCamera.pointsPerUnit, frame: data.frame, dark: dark)
            }
            let projectionChanged = lastMatrix == nil || !simd_equal(lastMatrix!, renderCamera.matrix)
            if projectionChanged {
                let overlayStart = CACurrentMediaTime()
                os_signpost(.begin, log: Self.trackerLog, name: "Layer overlay projection")
                overlays.project(camera: renderCamera, hud: canvasHUD)
                os_signpost(.end, log: Self.trackerLog, name: "Layer overlay projection")
                overlayTime = CACurrentMediaTime() - overlayStart
                lastMatrix = renderCamera.matrix
                if current.mode == .mesh, hoverPoint != nil {
                    hoverRevision &+= 1
                    hoverNeedsPick = true
                }
            }
            if current.mode == .mesh, hoverNeedsPick { updateAreaHover() }
            if let atlas, !overlays.sprites.isEmpty {
                graphics.drawSprites(encoder, overlays: overlays, atlas: atlas, size: bounds.size, projection: renderCamera.matrix, opacity: sourceOpacity,
                                     command: command, projectionChanged: projectionChanged)
            } else {
                graphics.discardSpriteBuffers()
            }
        }
        encoder.endEncoding()
        os_signpost(.end, log: Self.trackerLog, name: "Layer Metal encoding")
        #if DEBUG
        if benchmarkStart != nil, benchmarkFrames >= 0 {
            benchmarkOverlay += overlayTime
            benchmarkEncode += CACurrentMediaTime() - encodingStart - overlayTime
            command.addCompletedHandler { [benchmarkGPU] buffer in
                let time = buffer.gpuEndTime - buffer.gpuStartTime
                if buffer.gpuStartTime > 0 && time > 0 {
                    benchmarkGPU.withLock { $0.append(time) }
                }
            }
        }
        #endif
        #if !targetEnvironment(simulator)
        if !camera.isAnimating && !animated && flight == nil {
            let revision = contentRevision
            drawable.addPresentedHandler { [presentedRevision] frame in
                if frame.presentedTime > 0 { presentedRevision.withLock { $0 = max($0, revision) } }
            }
        }
        #endif
        if departingOverlays != nil {
            presentArrival(drawable, after: command)
        } else {
            command.present(drawable)
            command.commit()
        }
        if let arrived { current.onArrival(arrived, true) }
        #if DEBUG
        if LaunchOptions.layerFixture, let level = levels.first, level != fixturePresented {
            fixturePresented = level
            NSLog("[LayerFixturePresented] %@, %@, %.2f×%.2f", current.mode.rawValue, level, bounds.width, bounds.height)
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: LaunchOptions.layerPresented, object: level)
            }
        }
        #endif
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

    private func setHoveredArea(_ area: Int?) {
        guard area != areaFocus.selected else { return }
        areaFocus.select(area, count: levels.count, time: CACurrentMediaTime(),
                         animated: !UIAccessibility.isReduceMotionEnabled)
        invalidate()
    }

    private func updateAreaHover() {
        guard current?.mode == .mesh, flight == nil, let point = hoverPoint else { return }
        overlays.highlight(at: point)
        if case .region(_, _, let level) = overlays.directTarget(at: point) {
            hoverNeedsPick = false
            setHoveredArea(levels.firstIndex(of: level))
            return
        }
        guard !hoverPickPending, prepared != nil else { return }
        hoverNeedsPick = false
        hoverPickPending = true
        let revision = hoverRevision, scene = generation, projection = camera.matrix
        hitSurface(point) { [weak self] hit in
            guard let self else { return }
            hoverPickPending = false
            if revision == hoverRevision, scene == generation, simd_equal(projection, camera.matrix),
               current?.mode == .mesh, !hoverNeedsPick {
                setHoveredArea(hit?.batch.area)
            }
            if hoverNeedsPick { updateAreaHover() }
        }
    }

    @objc private func hovered(_ gesture: UIHoverGestureRecognizer) {
        let point = gesture.state == .ended || gesture.state == .cancelled ? nil : gesture.location(in: self)
        overlays.highlight(at: point)
        guard current?.mode == .mesh else { return }
        hoverPoint = point
        hoverRevision &+= 1
        hoverNeedsPick = point != nil
        if point == nil { setHoveredArea(nil) } else { updateAreaHover() }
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
        #if DEBUG
        if LaunchOptions.layerFixture { return }
        #endif
        if let key = memoryKey { camera.save(for: key) }
    }

    func dispose() {
        cancelFlight()
        saveView()
        trackerWake?.cancel(); trackerWake = nil
        active = false
        discardPendingPresentation()
        frameLink?.invalidate()
        frameLink = nil
        #if targetEnvironment(simulator)
        drawables.discard()
        #endif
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
        shadowCache = nil
        flightShadowCache = nil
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

#if !targetEnvironment(simulator)
extension LayerMetalCanvas: @preconcurrency CAMetalDisplayLinkDelegate {
    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        advanceFrame(to: update.targetPresentationTimestamp, drawable: update.drawable)
    }
}
#endif

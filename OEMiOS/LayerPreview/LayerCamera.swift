import UIKit
import simd

/// Intersect the same sixteen support planes used by Web framing.
struct LayerTerrainOutline: Sendable {
    private static let normals = (0..<16).map { i in
        let angle = Float(i) * .pi / 8
        return SIMD2(cos(angle), sin(angle))
    }
    private var support = [Float](repeating: -.infinity, count: 16)

    mutating func include(_ point: SIMD3<Float>) {
        let p = SIMD2(point.x, -point.y)
        for i in support.indices { support[i] = max(support[i], simd_dot(p, Self.normals[i])) }
    }

    var polygon: [SIMD2<Float>] {
        guard support[0].isFinite else { return [] }
        var points = [SIMD2(-support[8], -support[12]), SIMD2(support[0], -support[12]),
                      SIMD2(support[0], support[4]), SIMD2(-support[8], support[4])]
        for i in support.indices {
            let normal = Self.normals[i]
            let boundary = support[i]
            var next = [SIMD2<Float>]()
            guard var a = points.last else { return [] }
            var da = simd_dot(a, normal) - boundary
            for b in points {
                let db = simd_dot(b, normal) - boundary
                if (da <= 1e-4) != (db <= 1e-4) {
                    next.append(a + (b - a) * (da / (da - db)))
                }
                if db <= 1e-4 { next.append(b) }
                a = b; da = db
            }
            points = next
        }
        return points
    }
}

struct LayerPortalPlate {
    let world: SIMD3<Float>
    let bearing: SIMD3<Float>
    let size: CGSize
}


private struct LayerComposition {
    var direction = SIMD3<Float>(0.73, 0.59, 1)
    var desktop = SIMD2<Float>(repeating: 0.82)
    var compact: SIMD2<Float>?
    var allowTerrainUnderHud = false
    var offset: SIMD2<Float> = .zero
    var terrainOnly = false

    init(level: String) {
        // Authored framing profiles from Atlos regionComposition.ts.
        switch level {
        case "map01_lv001": offset = [-0.0246, 0.012]
        case "map01_lv002": offset = [0, 0.045]
        case "map01_lv003":
            offset = [-0.0214, 0.0654]; desktop = [0.739, 0.843]; direction = [0.0241, 0.5, 1]
        case "map01_lv007": offset = [-0.003, 0.0735]; allowTerrainUnderHud = true
        case "map02_lv002":
            offset = [0.0229, 0.0917]; desktop = [0.892, 0.669]; compact = [1.07, 0.90]
            direction = [0.8814, 0.6245, 1]; terrainOnly = true
        case "map02_lv004":
            offset = [-0.0291, 0.0700]; desktop = [0.841, 0.616]; compact = [1.06, 0.92]; terrainOnly = true
        case "map02_lv006": offset = [-0.04, -0.045]
        case "map02_lv007": offset = [-0.035, 0.035]
        case "map02_lv008": offset = [-0.015, -0.045]
        case "map02_lv009": offset = [-0.0238, -0.0349]
        case "map02_lv010":
            offset = [0.0109, 0.0410]; desktop = [0.792, 0.735]; compact = [0.96, 0.92]
            direction = [-0.3829, 0.7359, 1]; terrainOnly = true
        default: break
        }
    }
}

struct LayerExtent: Sendable {
    var low = SIMD3<Float>(repeating: .infinity)
    var high = SIMD3<Float>(repeating: -.infinity)
    var valid: Bool { low.x <= high.x }
    var size: SIMD3<Float> { high - low }
    var center: SIMD3<Float> { (low + high) * 0.5 }
    mutating func include(_ point: SIMD3<Float>) {
        low = simd_min(low, point)
        high = simd_max(high, point)
    }
}

@MainActor final class LayerCamera: NSObject {
    typealias Point = SIMD3<Float>
    var pickPivot: ((CGPoint, @escaping @MainActor (Point?) -> Void) -> Void)?
    var interactionChanged: ((Bool) -> Void)?
    var manualInput: ((LayerTrackerCamera.Channels) -> Void)?
    private var trackerSnapshot: Snapshot?
    private var configuredSpan: Float = 1
    private var trackerManualCeiling: Float?
    private var manualMaximumZoom: Float { max(maximumZoom, trackerManualCeiling ?? 0) }

    var trackerPose: LayerTrackerPose {
        LayerTrackerPose(eye: target + depth * orbitDistance, target: target, zoom: zoomScale)
    }

    var trackerDirection: Point { simd_normalize(composition.direction) }
    var trackerSpan: Float { configuredSpan }
    var hasExplicitMotion: Bool { captionMotion != nil }
    var pointsPerUnit: Float { 1 / unitsPerPoint }

    func trackerFrame(hud: CGSize, reducedMotion: Bool, active: Bool) -> LayerTrackerFrame {
        let left = max(0, min(viewSize.x - 1, Float(hud.width)))
        let bottom = max(0, min(viewSize.y - 1, Float(hud.height)))
        let baseline = frameHeight * min(viewSize.x - left, viewSize.y - bottom) / (100 * viewSize.y)
        let maximum = max(maximumZoom, baseline)
        trackerManualCeiling = active ? maximum : nil
        return LayerTrackerFrame(width: viewSize.x, height: viewSize.y, left: left, bottom: bottom, frameHeight: frameHeight,
                                 minZoom: minimumZoom, maxZoom: maximum, reducedMotion: reducedMotion, near: 0.1, far: far)
    }

    func applyTracker(_ pose: LayerTrackerPose) {
        if trackerSnapshot == nil { trackerSnapshot = snapshot }
        let d = pose.eye - pose.target
        guard simd_length_squared(d) > 0 else { return }
        (azimuth, polar) = Self.angles(for: d)
        target = pose.target
        orbitDistance = simd_length(d)
        zoomScale = pose.zoom
        automatic = false
        updateAxes()
        updateProjection()
    }

    func endTracker() {
        trackerManualCeiling = nil
        guard let trackerSnapshot else { return }
        self.trackerSnapshot = nil
        restore(trackerSnapshot)
    }

    private func startManual(_ channels: LayerTrackerCamera.Channels) {
        manualInput?(channels)
    }
    private var hasContact = false
    private var wheelQuiet: Task<Void, Never>?
    private(set) var interacting = false

    fileprivate func contact(_ active: Bool) {
        hasContact = active
        updateInteraction()
    }

    private func updateInteraction() {
        let active = hasContact || wheelQuiet != nil
        guard active != interacting else { return }
        interacting = active
        interactionChanged?(active)
    }

    private var orbitSession = 0
    var horizontalScale = LayerFraming.horizontalScale
    private var changed: (() -> Void)?
    private(set) var matrix = matrix_identity_float4x4
    private(set) var target = Point.zero
    private(set) var zoomScale: Float = 1
    struct Snapshot: Codable {
        fileprivate let target: Point
        fileprivate let azimuth: Float
        fileprivate let polar: Float
        fileprivate let viewHeight: Float
        fileprivate let automatic: Bool
    }

    var snapshot: Snapshot {
        Snapshot(target: target, azimuth: azimuth, polar: polar, viewHeight: frameHeight / zoomScale, automatic: automatic)
    }

    func save(for key: String) {
        let storageKey = "layerCamera.v1." + key
        let saved = trackerSnapshot ?? snapshot
        if saved.automatic {
            if UserDefaults.standard.object(forKey: storageKey) != nil {
                UserDefaults.standard.removeObject(forKey: storageKey)
            }
        } else if let data = try? JSONEncoder().encode(saved) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }

    func restore(for key: String) {
        guard let data = UserDefaults.standard.data(forKey: "layerCamera.v1." + key),
              let pose = try? JSONDecoder().decode(Snapshot.self, from: data),
              pose.viewHeight.isFinite, pose.viewHeight > 0, pose.azimuth.isFinite, pose.polar.isFinite,
              pose.target.x.isFinite, pose.target.y.isFinite, pose.target.z.isFinite else { return }
        restore(pose)
    }

    func restore(_ pose: Snapshot) {
        guard !pose.automatic else { reset(); return }
        stopMotion()
        automatic = false
        target = pose.target
        azimuth = pose.azimuth
        polar = pose.polar
        zoomScale = min(maximumZoom, max(minimumZoom, frameHeight / pose.viewHeight))
        updateAxes()
        constrainOverview()
        updateProjection()
    }

    private var viewSize = SIMD2<Float>(repeating: 1)
    private var frameHeight: Float = 1
    private var orbitDistance: Float = 1
    private var far: Float = 6000
    private var azimuth: Float = 0
    private var polar: Float = 0.8
    private var right = Point(1, 0, 0)
    private var up = Point(0, 1, 0)
    private var depth = Point(0, 0, 1)
    private var unitsPerPoint: Float { frameHeight / (zoomScale * viewSize.y) }
    private var minimumZoom: Float = 0.3
    private var maximumZoom: Float = 16
    private var automatic = true
    private var overview = false
    private var defaultArrival: Point?
    private var composition = LayerComposition(level: "")
    private var worldBounds = LayerExtent()
    private var surface = LayerExtent()
    private var reference = LayerExtent()
    private var portalBounds = LayerExtent()
    private var terrainOutline = [SIMD2<Float>]()
    private var portalPlates = [LayerPortalPlate]()
    private var hudObstacles = [CGRect]()

    func setFramingHUD(_ obstacles: [CGRect]) {
        guard obstacles != hudObstacles else { return }
        hudObstacles = obstacles
        if automatic && !overview { reset() }
    }
    private var isCompact: Bool { host?.traitCollection.horizontalSizeClass == .compact || viewSize.x < 680 }
    private weak var host: UIView?
    private var touch: LayerOrbitGesture?
    private var wheel: UIPanGestureRecognizer?
    private var pivot: Point?
    private var pivotOffset = Point.zero
    private var orbitDelta = SIMD2<Float>.zero
    private var panRemainder = Point.zero
    private(set) var isAnimating = false
    private var captionMotion: (from: Point, to: Point, fromZoom: Float, toZoom: Float, start: CFTimeInterval)?
    private var lastTick: CFTimeInterval = 0

    func attach(to view: UIView, changed: @escaping () -> Void) {
        detach()
        self.changed = changed
        host = view
        view.isMultipleTouchEnabled = true
        let touch = LayerOrbitGesture(target: nil, action: nil)
        touch.camera = self
        self.touch = touch
        view.addGestureRecognizer(touch)
        let wheel = UIPanGestureRecognizer(target: self, action: #selector(scroll(_:)))
        wheel.allowedScrollTypesMask = .all
        wheel.allowedTouchTypes = []
        self.wheel = wheel
        view.addGestureRecognizer(wheel)
        resize(view.bounds.size)
    }

    // Portal flight already disabled both recognizers. Retarget them on the same canvas.
    func transferInput(to destination: LayerCamera) {
        stopMotion()
        wheel?.removeTarget(self, action: #selector(scroll(_:)))
        wheel?.addTarget(destination, action: #selector(scroll(_:)))
        touch?.camera = destination
        destination.touch = touch
        destination.wheel = wheel
        destination.host = host
        destination.pickPivot = pickPivot
        destination.changed = changed
        destination.interactionChanged = interactionChanged
        destination.manualInput = manualInput
        touch = nil
        wheel = nil
        host = nil
        pickPivot = nil
        changed = nil
    }

    func detach() {
        wheelQuiet?.cancel(); wheelQuiet = nil; contact(false)
        stopMotion()
        if let touch { host?.removeGestureRecognizer(touch) }
        if let wheel { host?.removeGestureRecognizer(wheel) }
        changed = nil
        touch = nil
        wheel = nil
        host = nil
    }

    private func corners(_ body: (Point) -> Void) {
        for x in [worldBounds.low.x, worldBounds.high.x] {
            for y in [worldBounds.low.y, worldBounds.high.y] {
                for z in [worldBounds.low.z, worldBounds.high.z] { body(Point(x, y, z)) }
            }
        }
    }

    func configure(level: String, minimum: Point, maximum: Point, terrainExtent: LayerExtent,
                   landmarks: [Point], portals: [Point], outline: LayerTerrainOutline = LayerTerrainOutline(),
                   plates: [LayerPortalPlate] = [], overview: Bool = false, arrival: Point? = nil) {
        defaultArrival = arrival
        self.overview = overview
        composition = LayerComposition(level: level)
        worldBounds = LayerExtent()
        worldBounds.include(minimum)
        worldBounds.include(maximum)
        defaultOrientation()
        surface = LayerExtent()
        reference = LayerExtent()
        portalBounds = LayerExtent()
        if terrainExtent.valid {
            surface = terrainExtent
        } else {
            corners { surface.include(coordinates($0)) }
        }
        reference = surface
        var outline = outline
        portalPlates = plates
        for point in portals {
            let local = coordinates(point)
            reference.include(local)
            portalBounds.include(local)
        }
        for point in landmarks {
            let local = coordinates(point)
            if composition.terrainOnly {
                surface.high.z = max(surface.high.z, local.z)
                surface.low.z = min(surface.low.z, local.z)
            } else { surface.include(local); outline.include(local) }
        }
        terrainOutline = outline.polygon
        let size = worldBounds.size
        let span = max(1, size.x, size.y, size.z)
        configuredSpan = span
        trackerSnapshot = nil
        if overview {
            frameHeight = max(1, simd_length(size))
            orbitDistance = frameHeight * 1.35
            far = frameHeight * 5
        } else {
            frameHeight = span * 1.35
            orbitDistance = span * 2
            far = max(6000, span * 4)
        }
        reset()
    }

    private func coordinates(_ p: Point) -> Point {
        Point(simd_dot(p, right), simd_dot(p, up), simd_dot(p, depth))
    }

    private func world(_ p: Point) -> Point { right * p.x + up * p.y + depth * p.z }

    private nonisolated static func angles(for vector: Point) -> (Float, Float) {
        let direction = simd_normalize(vector)
        return (atan2(direction.x, direction.z), acos(direction.y))
    }

    private nonisolated static func axes(azimuth: Float, polar: Float) -> (right: Point, up: Point, depth: Point) {
        let right = Point(cos(azimuth), 0, -sin(azimuth))
        let depth = Point(sin(azimuth) * sin(polar), cos(polar), cos(azimuth) * sin(polar))
        return (right, simd_cross(depth, right), depth)
    }

    nonisolated static func terrainProjection(level: String) -> (Point) -> Point {
        let (azimuth, polar) = angles(for: LayerComposition(level: level).direction)
        let basis = axes(azimuth: azimuth, polar: polar)
        return { Point(simd_dot($0, basis.right), simd_dot($0, basis.up), simd_dot($0, basis.depth)) }
    }

    private func defaultOrientation() {
        (azimuth, polar) = Self.angles(for: overview ? Point(0.1, 1.13, 0.83) : composition.direction)
        updateAxes()
    }

    private func updateAxes() {
        (right, up, depth) = Self.axes(azimuth: azimuth, polar: polar)
    }

    func resize(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        let next = SIMD2(Float(size.width), Float(size.height))
        guard viewSize != next else { return }
        endOrbitInput()
        viewSize = next
        if automatic { reset() } else { constrainOverview(); updateProjection() }
    }

    func reset() {
        stopMotion()
        guard surface.valid else { return }
        automatic = true
        defaultOrientation()
        var full = surface
        full.include(reference.low)
        full.include(reference.high)
        let compact = isCompact
        let portrait = viewSize.x < 680 && viewSize.y > viewSize.x
        let fill: SIMD2<Float>
        if overview {
            let margin = viewSize.x < 680 ? min(90, viewSize.x * 0.28) / viewSize.x : 0.16
            fill = SIMD2(1 - margin, portrait ? 0.69 : 0.82)
        } else { fill = compact ? composition.compact ?? SIMD2(repeating: 0.88) : composition.desktop }
        let fitted = SIMD2(max(1, full.size.x), max(1, full.size.y))
        var scale = LayerFraming.scale(size: viewSize, fill: fill, extent: fitted, horizontal: horizontalScale)
        let limitPortals = compact && composition.compact != nil && portalBounds.valid
        if limitPortals {
            scale = LayerFraming.limitPortals(scale, size: viewSize, span: SIMD2(portalBounds.size.x, portalBounds.size.y))
        }
        maximumZoom = overview ? 14 : 16
        scale = min(scale, maximumZoom * viewSize.y / frameHeight)
        zoomScale = scale * frameHeight / viewSize.y
        let offset: SIMD2<Float> = overview ? (portrait ? [0.032, -0.075] : .zero) : (compact ? .zero : composition.offset)
        let pivot = !overview && !compact && offset != .zero ? reference.center : full.center
        var center = Point(pivot.x - offset.x * unitsPerPoint * viewSize.x,
                           pivot.y + offset.y * unitsPerPoint * viewSize.y, surface.center.z)
        if limitPortals {
            let half = (viewSize * 0.5 - min(18, viewSize.x * 0.1, viewSize.y * 0.1)) * unitsPerPoint
            center.x = max(portalBounds.high.x - half.x, min(portalBounds.low.x + half.x, center.x))
            center.y = max(portalBounds.high.y - half.y, min(portalBounds.low.y + half.y, center.y))
        }
        if !overview, !compact, offset == .zero, let defaultArrival {
            let at = coordinates(defaultArrival)
            let slack = simd_max(.zero, (viewSize * unitsPerPoint - fitted) * 0.20)
            center.x += min(slack.x, max(-slack.x, at.x - center.x))
            center.y += min(slack.y, max(-slack.y, at.y - center.y))
        }
        if !overview, !compact, let placement = desktopPlacement(scale: scale, preferred: center) {
            zoomScale = placement.scale * frameHeight / viewSize.y
            center.x = (viewSize.x * 0.5 - placement.shift.x) / placement.scale
            center.y = (placement.shift.y - viewSize.y * 0.5) / placement.scale
        }
        minimumZoom = overview ? zoomScale : min(0.3, zoomScale)
        target = world(center)
        updateProjection()
    }

    private func desktopPlacement(scale ideal: Float, preferred: Point) -> (shift: SIMD2<Float>, scale: Float)? {
        let width = viewSize.x, height = viewSize.y
        let border = min(12, width * 0.03, height * 0.03)
        let spill = (horizontalScale - 1) * width * 0.5
        let pivot = SIMD2(preferred.x, -preferred.y)
        let bias = composition.offset * viewSize
        let base = viewSize * 0.5 + bias
        let anchor = pivot + bias / ideal
        let outline = terrainOutline.isEmpty ?
            [SIMD2(surface.low.x, -surface.high.y), SIMD2(surface.high.x, -surface.high.y),
             SIMD2(surface.high.x, -surface.low.y), SIMD2(surface.low.x, -surface.low.y)] : terrainOutline
        typealias Placement = (shift: SIMD2<Float>, scale: Float)
        func place(_ scale: Float, obstacles: [CGRect]) -> Placement? {
            let ground = CGRect(x: CGFloat(surface.low.x * scale), y: CGFloat(-surface.high.y * scale),
                                width: CGFloat(surface.size.x * scale), height: CGFloat(surface.size.y * scale))
            let labels = portalPlates.map { plate -> CGRect in
                let point = coordinates(plate.world)
                let axes = portalAxes(plate.bearing)
                let halfWidth = (abs(axes.a) * 48 + abs(axes.c) * 24) / 2
                let arrowHeight = max(24, abs(axes.b) * 48 + abs(axes.d) * 24)
                let left = min(-plate.size.width / 2, -halfWidth + min(0, axes.a) * 8) - 4
                let right = max(plate.size.width / 2, halfWidth + max(0, axes.a) * 8) + 4
                let top = -arrowHeight / 2 + min(0, axes.b) * 8 - 4
                let bottom = 16 + plate.size.height + (arrowHeight - 24) / 2 + max(0, axes.b) * 8 + 4
                return CGRect(x: CGFloat(point.x * scale) + left, y: CGFloat(-point.y * scale) + top,
                              width: right - left, height: bottom - top)
            }
            let labelExtent = labels.reduce(CGRect.null) { $0.union($1) }
            let vertical = ground.union(labelExtent)
            var minX = border - spill - Float(ground.minX)
            var maxX = width + spill - border - Float(ground.maxX)
            if !labelExtent.isNull {
                minX = max(minX, border - Float(labelExtent.minX))
                maxX = min(maxX, width - border - Float(labelExtent.maxX))
            }
            let minY = border - Float(vertical.minY), maxY = height - border - Float(vertical.maxY)
            guard minX <= maxX, minY <= maxY else { return nil }
            let wanted = base - anchor * scale
            var best: (point: SIMD2<Float>, distance: Float)?
            func tryY(_ rawY: Float) {
                let y = max(minY, min(maxY, rawY))
                let dy = (y - wanted.y) / height
                let verticalCost = dy * dy
                if let best, verticalCost > best.distance { return }
                var excluded = [(Float, Float)]()
                for obstacle in obstacles {
                    let top = Float(obstacle.minY) - y, bottom = Float(obstacle.maxY) - y
                    let left = Float(obstacle.minX), right = Float(obstacle.maxX)
                    for label in labels where top < Float(label.maxY) && bottom > Float(label.minY) {
                        excluded.append((left - Float(label.maxX), right - Float(label.minX)))
                    }
                    guard !composition.allowTerrainUnderHud, top < Float(ground.maxY), bottom > Float(ground.minY),
                          var a = outline.last.map({ $0 * scale }) else { continue }
                    var low = Float.infinity, high = -Float.infinity
                    for vertex in outline {
                        let b = vertex * scale
                        if b.y >= top && b.y <= bottom { low = min(low, b.x); high = max(high, b.x) }
                        for boundary in [top, bottom] where (a.y < boundary) != (b.y < boundary) {
                            let x = a.x + (b.x - a.x) * (boundary - a.y) / (b.y - a.y)
                            low = min(low, x); high = max(high, x)
                        }
                        a = b
                    }
                    if low <= high { excluded.append((left - high, right - low)) }
                }
                func available(_ x: Float) -> Bool {
                    x >= minX && x <= maxX && !excluded.contains { x > $0.0 && x < $0.1 }
                }
                var x = max(minX, min(maxX, wanted.x))
                if !available(x) {
                    guard let nearest = excluded.flatMap({ [$0.0, $0.1] }).filter(available)
                        .min(by: { abs($0 - wanted.x) < abs($1 - wanted.x) }) else { return }
                    x = nearest
                }
                let dx = (x - wanted.x) / width
                let distance = verticalCost + dx * dx
                if best == nil || distance < best!.distance { best = ([x, y], distance) }
            }
            tryY(wanted.y)
            if best?.distance == 0 { return best.map { ($0.point, scale) } }
            tryY(minY); tryY(maxY)
            for obstacle in obstacles {
                for rect in [ground] + labels {
                    tryY(Float(obstacle.minY - rect.maxY))
                    tryY(Float(obstacle.maxY - rect.minY))
                }
            }
            let step = max(2, height / 200)
            if minY + step < maxY {
                for y in stride(from: minY + step, to: maxY, by: step) { tryY(y) }
            }
            return best.map { ($0.point, scale) }
        }
        func fit(_ obstacles: [CGRect], fraction: Float) -> Placement? {
            if let best = place(ideal, obstacles: obstacles) { return best }
            var lo = ideal * fraction, hi = ideal
            guard var best = place(lo, obstacles: obstacles) else { return nil }
            for _ in 0..<9 {
                let scale = (lo + hi) / 2
                if let candidate = place(scale, obstacles: obstacles) { lo = scale; best = candidate }
                else { hi = scale }
            }
            return best
        }
        return fit(hudObstacles, fraction: 0.12) ?? fit([], fraction: 0.05)
    }

    func resetOverview() {
        defaultArrival = nil
        reset()
    }

    func setOrbitEnabled(_ enabled: Bool) {
        stopMotion()
        touch?.isEnabled = enabled
        wheel?.isEnabled = enabled
    }

    func matchViewport(of source: LayerCamera) {
        host = source.host
        resize(CGSize(width: CGFloat(source.viewSize.x), height: CGFloat(source.viewSize.y)))
    }

    var locatorDeparture: Point { target + right * (viewSize.x * unitsPerPoint * 0.65) }

    func crossing(to destination: LayerCamera, translation: Point) -> Float {
        simd_distance(target, destination.target + translation) / (frameHeight / zoomScale)
    }

    func interpolate(from source: LayerCamera, to destination: LayerCamera, translation: Point, progress: Float, arc: Float) {
        viewSize = source.viewSize
        let end = destination.target + translation
        target = source.target + (end - source.target) * progress
        let turn = destination.azimuth - source.azimuth
        azimuth = source.azimuth + atan2(sin(turn), cos(turn)) * progress
        polar = source.polar + (destination.polar - source.polar) * progress
        orbitDistance = source.orbitDistance * pow(destination.orbitDistance / source.orbitDistance, progress)
        far = max(source.far, destination.far) + simd_distance(source.target, end) + simd_length(translation)
        let fromHeight = source.frameHeight / source.zoomScale
        let toHeight = destination.frameHeight / destination.zoomScale
        frameHeight = fromHeight * pow(toHeight / fromHeight, progress) * (1 + arc * 4 * progress * (1 - progress))
        zoomScale = 1
        updateAxes()
        updateProjection()
    }

    func focusCaption(at place: Point?, floor: some Sequence<Point>, inset: CGSize) {
        stopMotion()
        let reserved = SIMD2(Float(inset.width), Float(inset.height))
        let available = simd_max(SIMD2(repeating: 1), viewSize - reserved)
        var extent = LayerExtent()
        for p in floor { extent.include(coordinates(p)) }
        let span = extent.valid ? SIMD2(extent.size.x, extent.size.y) : SIMD2(repeating: Float(120))
        let scale = LayerFraming.scale(size: available, fill: SIMD2(repeating: 0.82), extent: span, horizontal: horizontalScale)
        let zoom = min(maximumZoom, max(minimumZoom, scale * frameHeight / viewSize.y))
        guard let center = place ?? (extent.valid ? world(extent.center) : nil) else { return }
        let destination: Point
        let goalZoom: Float
        if place != nil && extent.valid {
            destination = center
            goalZoom = min(maximumZoom, max(2, zoomScale, zoom))
        } else {
            let units = frameHeight / (zoom * viewSize.y)
            destination = center - (right * reserved.x + up * reserved.y) * (units * 0.5)
            goalZoom = zoom
        }
        automatic = false
        if UIAccessibility.isReduceMotionEnabled {
            target = destination
            zoomScale = goalZoom
            updateProjection()
        } else {
            captionMotion = (target, destination, zoomScale, goalZoom, CACurrentMediaTime())
            startMotion()
        }
    }

    func fit(points: some Sequence<Point>) {
        var bounds = LayerExtent()
        for p in points { bounds.include(coordinates(p)) }
        fit(bounds)
    }

    func fit(floorMeshes: [LayerVectors], frame: LayerWorldFrame) {
        var bounds = LayerExtent()
        for mesh in floorMeshes {
            mesh.withFloatStorage { base, stride, offset in
                var p = base
                let offset = offset ?? .zero
                for _ in 0..<mesh.count {
                    let point = Point(p[0], p[1], p[2]) + offset
                    bounds.include(coordinates(frame.world(point)))
                    p += stride
                }
            }
        }
        fit(bounds)
    }

    private func fit(_ bounds: LayerExtent) {
        guard bounds.valid else { return }
        stopMotion()
        target = world(bounds.center)
        let scale = LayerFraming.scale(size: viewSize, fill: SIMD2(repeating: 0.82), extent: SIMD2(bounds.size.x, bounds.size.y), horizontal: horizontalScale)
        zoomScale = max(minimumZoom, min(maximumZoom, scale * frameHeight / viewSize.y))
        automatic = false
        updateProjection()
    }

    private func updateProjection() {
        // Metal NDC uses 0 at the near plane and 1 at the far plane.
        let near: Float = overview ? 1 : 0.1
        let x = right * (2 / (unitsPerPoint * viewSize.x))
        let y = up * (2 / (unitsPerPoint * viewSize.y))
        let z = -depth / (far - near)
        let next = simd_float4x4(
            SIMD4(x.x, y.x, z.x, 0), SIMD4(x.y, y.y, z.y, 0), SIMD4(x.z, y.z, z.z, 0),
            SIMD4(-simd_dot(x, target), -simd_dot(y, target),
                  (orbitDistance - near) / (far - near) - simd_dot(z, target), 1))
        guard !simd_equal(matrix, next) else { return }
        matrix = next
        changed?()
    }

    func portalAxes(_ bearing: Point) -> CGAffineTransform {
        let across = Point(-bearing.z, 0, bearing.x)
        return CGAffineTransform(a: CGFloat(simd_dot(right, bearing)), b: CGFloat(-simd_dot(up, bearing)),
                                 c: CGFloat(simd_dot(right, across)), d: CGFloat(-simd_dot(up, across)), tx: 0, ty: 0)
    }

    func project(_ point: Point) -> CGPoint? {
        let clip = matrix * SIMD4(point, 1)
        guard clip.z >= 0 && clip.z <= 1 else { return nil }
        return CGPoint(x: CGFloat((clip.x + 1) * viewSize.x * 0.5), y: CGFloat((1 - clip.y) * viewSize.y * 0.5))
    }

    private func offset(at location: CGPoint) -> Point {
        right * ((Float(location.x) - viewSize.x * 0.5) * unitsPerPoint)
        + up * ((viewSize.y * 0.5 - Float(location.y)) * unitsPerPoint)
    }

    func ray(at location: CGPoint) -> (origin: Point, direction: Point) {
        let near: Float = overview ? 1 : 0.1
        return (target + offset(at: location) + depth * (orbitDistance - near), -depth)
    }

    func zoom(by factor: Float) {
        dolly(factor, at: CGPoint(x: CGFloat(viewSize.x * 0.5), y: CGFloat(viewSize.y * 0.5)))
    }

    fileprivate func dolly(_ factor: Float, at point: CGPoint) {
        guard factor.isFinite, factor > 0 else { return }
        startManual(.zoom)
        if captionMotion != nil { stopMotion() }
        endOrbitInput()
        automatic = false
        let nextZoom = max(minimumZoom, min(manualMaximumZoom, zoomScale * factor))
        guard nextZoom != zoomScale else { return }
        let previous = offset(at: point)
        zoomScale = nextZoom
        target += previous - offset(at: point)
        constrainOverview()
        updateProjection()
    }

    @objc private func scroll(_ gesture: UIPanGestureRecognizer) {
        guard gesture.state == .changed else { return }
        wheelQuiet?.cancel()
        wheelQuiet = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            self?.wheelQuiet = nil
            self?.updateInteraction()
        }
        updateInteraction()
        let dy = gesture.translation(in: host).y
        gesture.setTranslation(.zero, in: host)
        dolly(pow(1.002, Float(dy)), at: gesture.location(in: host))
    }

    private func constrainOverview() {
        guard overview && worldBounds.valid else { return }
        var visible = LayerExtent()
        corners { visible.include(coordinates($0 - target)) }
        let span = SIMD2(unitsPerPoint * viewSize.x, unitsPerPoint * viewSize.y)
        let limits = simd_max(span * SIMD2(0.05, 0.09),
                              (SIMD2(visible.size.x, visible.size.y) - span) * 0.5 + span * 0.19)
        let mid = SIMD2(visible.center.x, visible.center.y)
        let correction = mid - simd_clamp(mid, -limits, limits)
        target += right * correction.x + up * correction.y
    }

    fileprivate func startOrbit(at point: CGPoint) {
        stopMotion()
        guard !overview, worldBounds.valid else { return }
        let ray = ray(at: point)
        let distance = (target.y - ray.origin.y) / ray.direction.y
        let fallback = simd_clamp(ray.origin + max(0, distance) * ray.direction, worldBounds.low, worldBounds.high)
        pivot = fallback
        pivotOffset = coordinates(fallback - target)

        // The readback uses the gesture's initial camera. Reconstruct that same
        // orbit even if one or more input frames ran while the GPU was busy.
        let session = orbitSession
        let origin = target, startRight = right, startUp = up, startDepth = depth
        pickPivot?(point) { [weak self] anchor in
            guard let self, self.orbitSession == session, let anchor else { return }
            let delta = anchor - origin
            self.pivot = anchor
            self.pivotOffset = Point(simd_dot(delta, startRight), simd_dot(delta, startUp), simd_dot(delta, startDepth))
            if self.right != startRight || self.up != startUp {
                self.target = anchor - self.world(self.pivotOffset)
                self.updateProjection()
            }
        }
    }

    fileprivate func rotate(dx: CGFloat, dy: CGFloat) {
        guard dx != 0 || dy != 0 else { return }
        startManual(.orbit)
        automatic = false
        orbitDelta -= SIMD2(Float(dx), Float(dy)) * (2 * .pi / viewSize.y)
        applyInput()
    }

    fileprivate func move(from previous: CGPoint, to current: CGPoint, scale: Float) {
        guard previous != current || scale != 1 else { return }
        startManual(scale == 1 ? .pan : [.pan, .zoom])
        automatic = false
        pivot = nil
        if scale != 1, scale.isFinite, scale > 0 {
            let before = offset(at: previous)
            zoomScale = max(minimumZoom, min(manualMaximumZoom, zoomScale * scale))
            target += before - offset(at: previous)
        }
        panRemainder += offset(at: previous) - offset(at: current)
        applyInput()
    }

    private func applyInput() {
        if UIAccessibility.isReduceMotionEnabled {
            step(amount: 1)
        } else {
            startMotion()
        }
    }

    private func startMotion() {
        guard !isAnimating else { return }
        lastTick = CACurrentMediaTime()
        isAnimating = true
        changed?()
    }

    func advance(to timestamp: CFTimeInterval) {
        guard isAnimating else { return }
        if let motion = captionMotion {
            let t = Float(min(1, max(0, (timestamp - motion.start) / 0.44)))
            let ease = t * t * (3 - 2 * t)
            target = motion.from + (motion.to - motion.from) * ease
            zoomScale = motion.fromZoom + (motion.toZoom - motion.fromZoom) * ease
            updateProjection()
            if t >= 1 || host?.window == nil { stopMotion() }
            return
        }
        let elapsed = max(0, min(0.06, timestamp - lastTick))
        lastTick = timestamp
        // The Web controls consume 24% of the remaining rotation/pan per 60-Hz frame.
        let finished = simd_length_squared(orbitDelta) < 1e-12
            && simd_length_squared(panRemainder) < pow(unitsPerPoint * 0.005, 2)
        step(amount: UIAccessibility.isReduceMotionEnabled || finished ? 1 : 1 - pow(0.76, Float(elapsed * 60)))
        if finished || host?.window == nil { stopMotion(keepPivot: true) }
    }

    private func step(amount: Float) {
        let delta = orbitDelta * amount
        azimuth += delta.x
        polar = min(.pi * 0.49, max(0.12, polar + delta.y))
        if delta != .zero {
            updateAxes()
            if let pivot { target = pivot - world(pivotOffset) }
        }
        target += panRemainder * amount
        orbitDelta *= 1 - amount
        panRemainder *= 1 - amount
        constrainOverview()
        updateProjection()
    }

    fileprivate func endOrbitInput() {
        // A quick release still consumes the queued rotation and its inertia.
        orbitSession &+= 1
    }

    func stopMotion(keepPivot: Bool = false) {
        captionMotion = nil
        isAnimating = false
        orbitDelta = .zero
        panRemainder = .zero
        if !keepPivot {
            endOrbitInput()
            pivot = nil
        }
    }
}

/// Tracks the remaining finger when a pinch ends, so resuming orbit never inherits a stale delta.
private final class LayerOrbitGesture: UIGestureRecognizer {
    weak var camera: LayerCamera?
    private var fingers = Set<UITouch>()
    private var center = CGPoint.zero
    private var distance: CGFloat = 0
    private var first = CGPoint.zero
    private var moved = false
    private var modifierPan = false

    private func sample() -> (CGPoint, CGFloat) {
        guard let a = fingers.first?.location(in: view) else { return (.zero, 0) }
        guard fingers.count == 2, let b = fingers.dropFirst().first?.location(in: view) else { return (a, 0) }
        return (CGPoint(x: (a.x + b.x) * 0.5, y: (a.y + b.y) * 0.5), hypot(a.x - b.x, a.y - b.y))
    }

    private func rebase() {
        (center, distance) = sample()
        first = center
        moved = false
        camera?.stopMotion()
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if touches.first?.type == .indirectPointer {
            if event.buttonMask.contains(.secondary) { state = .failed; return }
            modifierPan = event.buttonMask.contains(UIEvent.ButtonMask(rawValue: 4))
                || !event.modifierFlags.intersection([.shift, .control, .command]).isEmpty
        }
        fingers.formUnion(touches)
        camera?.contact(true)
        rebase()
        if fingers.count == 2 && state == .possible { state = .began }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard !fingers.isEmpty, fingers.count <= 2 else { return }
        let (next, span) = sample()
        if fingers.count == 1 && !moved && hypot(next.x - first.x, next.y - first.y) <= 6 { return }
        if state == .possible { state = .began } else { state = .changed }
        if !moved, fingers.count == 1, !modifierPan { camera?.startOrbit(at: first) }
        moved = true
        if fingers.count == 2 || modifierPan {
            let scale = distance > 0 && span > 0 ? Float(span / distance) : 1
            camera?.move(from: center, to: next, scale: scale)
        } else {
            camera?.rotate(dx: next.x - center.x, dy: next.y - center.y)
        }
        center = next
        distance = span
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        fingers.subtract(touches)
        if fingers.isEmpty {
            camera?.endOrbitInput()
            camera?.contact(false)
            state = state == .possible ? .failed : .ended
        } else { rebase() }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        camera?.stopMotion()
        camera?.contact(false)
        state = .cancelled
    }

    override func reset() {
        super.reset()
        fingers.removeAll()
        camera?.contact(false)
        modifierPan = false
        moved = false
    }
}

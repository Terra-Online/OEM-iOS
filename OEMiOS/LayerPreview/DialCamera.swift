import CoreGraphics
import simd

struct DialCamera {
    static let pivot = SIMD3<Float>(140, 303.5, -130)
    static let near: Float = 0.1
    static let far: Float = 30_000

    struct Snapshot: Equatable {
        var center: SIMD2<Float>
        var size: Float
        var pitch: Float = 0
        var yaw: Float = 0
        var fitted = false
    }

    private let region: String
    private let bounds: DialScenePack.Bounds
    private let resetCenter: SIMD2<Float>
    private let dijiangFit: SIMD2<Float>
    private(set) var snapshot: Snapshot
    private(set) var resetSize: Float = 750
    private(set) var viewport = CGSize.zero
    private var viewportOffset: Float = 0
    private let horizontalWidthScale: Float
    private var goal: Snapshot?
    private var wheelAnchor: (from: Snapshot, point: CGPoint)?
    private var passive = SIMD4<Float>.zero
    private var passiveGoal = SIMD4<Float>.zero
    var isMoving: Bool { goal != nil || passive != passiveGoal }

    var requestedSnapshot: Snapshot { goal ?? snapshot }

    init(_ manifest: DialScenePack.Manifest, saved: Snapshot?, horizontalWidthScale: Float = LayerFraming.horizontalScale) {
        self.horizontalWidthScale = horizontalWidthScale
        region = manifest.region
        bounds = manifest.bounds
        dijiangFit = manifest.dijiangFit.map { SIMD2($0[0], $0[1]) } ?? .zero
        resetCenter = SIMD2(manifest.center[0], manifest.center[1])
        snapshot = saved ?? Snapshot(center: resetCenter, size: 750, fitted: true)
    }

    mutating func resize(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        viewport = size
        let aspect = Float(size.width / size.height)
        let effectiveAspect = aspect * horizontalWidthScale
        let halfWidth = max(resetCenter.x - bounds.min[0], bounds.max[0] - resetCenter.x)
        switch region {
        case "Weekraid_1":
            let portrait = 1 - Self.smoothstep(aspect, lo: 0.62, hi: 0.91)
            resetSize = max(750, (38 + 4 + 12 * portrait) * 15 / effectiveAspect)
            viewportOffset = 0.115 * portrait
        case "Dijiang":
            viewportOffset = 0.08 * (1 - Self.smoothstep(aspect, lo: 0.65, hi: 1.15))
            resetSize = max(230, 1.18 * dijiangFit.x / effectiveAspect, dijiangFit.y / (0.85 - 2 * viewportOffset))
        case "Wuling":
            resetSize = max(750, (bounds.max[1] - bounds.min[1]) * 0.54, halfWidth * 1.08 / effectiveAspect)
        default:
            resetSize = max(750, halfWidth / effectiveAspect)
        }
        cancelNavigation()
        if snapshot.fitted { snapshot.size = resetSize }
        clamp(&snapshot)
        snapshot.fitted = snapshot.size == resetSize
    }

    mutating func reset() {
        neutralizeParallax()
        queue(Snapshot(center: resetCenter, size: resetSize, fitted: true))
    }

    mutating func zoom(steps: Int) {
        var next = requestedSnapshot
        let level = log2(750 / next.size)
        next.size = 750 / pow(2, level + Float(steps) * 0.5)
        wheelAnchor = nil
        queue(next)
    }

    mutating func orbit(by delta: CGPoint) {
        var next = requestedSnapshot
        next.yaw += Float(delta.x) * 0.35
        next.pitch += Float(delta.y) * 0.25
        queue(next)
    }

    mutating func pan(by delta: CGPoint) {
        var next = requestedSnapshot
        pan(&next, by: delta)
        queue(next)
    }

    mutating func pinch(before: CGFloat, after: CGFloat, at oldMidpoint: CGPoint, by delta: CGPoint) {
        var next = requestedSnapshot
        if before > 0 && after > 0 {
            let size = min(resetSize, max(200, next.size * Float(before / after)))
            next = zoomAt(next, size: size, point: oldMidpoint)
        }
        pan(&next, by: delta)
        queue(next)
    }

    mutating func wheel(delta: CGFloat, at point: CGPoint) {
        let from = snapshot
        let size = min(resetSize, max(200, requestedSnapshot.size * pow(0.88, -Float(min(300, max(-300, delta))) / 100)))
        guard size != requestedSnapshot.size else { return }
        wheelAnchor = (from, point)
        queue(zoomAt(from, size: size, point: point))
    }

    mutating func beginGesture(orbit: Bool) {
        if wheelAnchor != nil { cancelNavigation() }
        if orbit { neutralizeParallax() }
        else { passiveGoal = passive }
    }

    mutating func focus(on anchor: [Float], frame: Frame) {
        let next = snapshot
        let point = frame.view * SIMD4(anchor[0], anchor[1], anchor[2], 1)
        wheelAnchor = nil
        queue(Snapshot(center: next.center + SIMD2(point.x, point.y), size: next.size * 0.66,
                       pitch: next.pitch, yaw: next.yaw))
    }

    mutating func setParallax(at point: CGPoint?, locked: Bool, reducedMotion: Bool) {
        if reducedMotion { neutralizeParallax(); return }
        guard wheelAnchor == nil else { return }
        if locked { passiveGoal = passive; return }
        guard let point, viewport.width > 0, viewport.height > 0 else { passiveGoal = .zero; return }
        func deadZone(_ value: CGFloat) -> Float {
            let magnitude = min(1, abs(value))
            let scaled = Float(max(0, magnitude - 0.03) / 0.97)
            return value < 0 ? -scaled : scaled
        }
        let x = deadZone(2 * point.x / viewport.width - 1)
        let y = deadZone(1 - 2 * point.y / viewport.height)
        passiveGoal = SIMD4(-3 * y, 6 * x, -45 * x, -28 * y)
    }

    mutating func cancelNavigation() {
        goal = nil
        wheelAnchor = nil
    }

    mutating func neutralizeParallax() {
        passive = .zero
        passiveGoal = .zero
    }

    mutating func advance(dt: Float, reducedMotion: Bool) {
        if let goal {
            let settled = abs(goal.size - snapshot.size) < 0.02 &&
                simd_distance(goal.center, snapshot.center) < 0.02 &&
                abs(goal.pitch - snapshot.pitch) < 0.01 && abs(goal.yaw - snapshot.yaw) < 0.01
            let step: Float = reducedMotion || settled ? 1 : 1 - pow(0.76, dt * 60)
            if step == 1 {
                snapshot = goal
                cancelNavigation()
            } else {
                let size = snapshot.size + (goal.size - snapshot.size) * step
                if let anchor = wheelAnchor {
                    snapshot.center = zoomAt(anchor.from, size: size, point: anchor.point).center
                } else {
                    snapshot.center += (goal.center - snapshot.center) * step
                }
                snapshot.size = size
                snapshot.pitch += (goal.pitch - snapshot.pitch) * step
                snapshot.yaw += (goal.yaw - snapshot.yaw) * step
                clamp(&snapshot)
                snapshot.fitted = snapshot.size == resetSize
            }
        }
        if reducedMotion { neutralizeParallax() }
        if passive != passiveGoal, wheelAnchor == nil {
            let difference = passiveGoal - passive
            if abs(difference.x) < 0.001 && abs(difference.y) < 0.001 &&
                simd_length_squared(SIMD2(difference.z, difference.w)) < 0.0001 {
                passive = passiveGoal
            } else {
                passive += difference * (1 - exp(-min(dt, 0.1) / 0.35))
            }
        }
    }

    private mutating func queue(_ pose: Snapshot) {
        guard viewport.height > 0 else { return }
        var next = pose
        clamp(&next)
        next.fitted = next.size == resetSize
        goal = next
    }

    private func zoomAt(_ from: Snapshot, size: Float, point: CGPoint) -> Snapshot {
        var next = from
        let scale = 2 * (from.size - size) / Float(viewport.height)
        next.center += SIMD2(Float(point.x - viewport.width / 2), Float(viewport.height / 2 - point.y)) * scale
        next.size = size
        return next
    }

    private func pan(_ next: inout Snapshot, by delta: CGPoint) {
        next.center += SIMD2(-Float(delta.x), Float(delta.y)) * (2 * next.size / Float(viewport.height))
    }

    private func clamp(_ pose: inout Snapshot) {
        let aspect = Float(viewport.width / viewport.height)
        pose.size = min(resetSize, max(200, pose.size))
        pose.pitch = min(28, max(-28, pose.pitch))
        pose.yaw = min(50, max(-50, pose.yaw))
        let travel = resetSize * 0.15 + (resetSize - pose.size) * 0.88
        let overflow = resetSize * aspect * (horizontalWidthScale - 1)
        let extent = SIMD2(max(travel * max(1, aspect), overflow + travel), travel)
        pose.center = simd_clamp(pose.center, resetCenter - extent, resetCenter + extent)
    }

    var cameraWorld: simd_float4x4 {
        let radians = Float.pi / 180
        func rotation(_ pitch: Float, _ yaw: Float) -> simd_quatf {
            simd_quatf(angle: -pitch * radians, axis: SIMD3(1, 0, 0)) *
                simd_quatf(angle: -yaw * radians, axis: SIMD3(0, 1, 0))
        }
        let orientation = rotation(snapshot.pitch, snapshot.yaw) * rotation(passive.x, passive.y)
        var world = simd_float4x4(orientation)
        let local = SIMD3(snapshot.center.x - Self.pivot.x, snapshot.center.y - Self.pivot.y, 10130)
        world.columns.3 = SIMD4(Self.pivot + SIMD3(passive.z, passive.w, 0) + orientation.act(local), 1)
        return world
    }

    struct Frame {
        let world, view, matrix, inverse: simd_float4x4
        let viewport: CGSize

        func project(_ point: [Float]) -> (point: CGPoint, visible: Bool)? {
            let ndc = matrix * SIMD4(point[0], point[1], point[2], 1)
            guard ndc.z > 0, ndc.z < 1 else { return nil }
            return (CGPoint(x: CGFloat((1 + ndc.x) / 2) * viewport.width,
                            y: CGFloat((1 - ndc.y) / 2) * viewport.height),
                    abs(ndc.x) < 0.95 && abs(ndc.y) < 0.89)
        }
    }

    var frame: Frame {
        let world = cameraWorld
        let view = world.inverse
        let matrix = projection * view
        return Frame(world: world, view: view, matrix: matrix, inverse: matrix.inverse, viewport: viewport)
    }

    private var projection: simd_float4x4 {
        let aspect = Float(viewport.width / viewport.height)
        let size = snapshot.size
        let depth = Self.far - Self.near
        let offset = viewportOffset * resetSize / size
        return simd_float4x4(columns: (
            SIMD4(1 / (size * aspect), 0, 0, 0),
            SIMD4(0, 1 / size, 0, 0),
            SIMD4(0, 0, -1 / depth, 0),
            SIMD4(0, 2 * offset, -Self.near / depth, 1)
        ))
    }

    private static func smoothstep(_ x: Float, lo: Float, hi: Float) -> Float {
        let t = min(1, max(0, (x - lo) / (hi - lo)))
        return t * t * (3 - 2 * t)
    }
}

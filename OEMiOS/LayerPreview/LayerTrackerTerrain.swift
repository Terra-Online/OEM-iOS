import Foundation
import simd

struct LayerTerrainRay {
    let origin, direction: SIMD3<Float>
    var near: Float = 0
    var far: Float = .infinity
}

struct LayerTerrainTriangle: Sendable {
    let a, b, c: SIMD3<Float>
    var rim = false
    var gameElevations: SIMD3<Float>?

    var supportsPlayer: Bool {
        let normal = simd_cross(b - a, c - a)
        let length = simd_length_squared(normal)
        return !rim && length > 0 && normal.y >= 0 && 4 * normal.y * normal.y >= length
    }

    func distance(_ ray: LayerTerrainRay, upper: Float, clip: SIMD2<Float>?) -> Float? {
        let ab = b - a, ac = c - a
        let perpendicular = simd_cross(ray.direction, ac)
        let determinant = simd_dot(ab, perpendicular)
        guard abs(determinant) > 1e-7 else { return nil }
        let inverse = 1 / determinant
        let offset = ray.origin - a
        let u = simd_dot(offset, perpendicular) * inverse
        guard u >= 0, u <= 1 else { return nil }
        let q = simd_cross(offset, ab)
        let v = simd_dot(ray.direction, q) * inverse
        guard v >= 0, u + v <= 1 else { return nil }
        let t = simd_dot(ac, q) * inverse
        guard t >= ray.near && t <= upper else { return nil }
        if let clip {
            let y = gameElevations.map { simd_dot($0, SIMD3(1 - u - v, u, v)) } ?? ray.origin.y + ray.direction.y * t
            guard y >= clip.x, y <= clip.y else { return nil }
        }
        return t
    }
}

/// Each mesh owns an immutable tree. Its local ray uses the same parameter as the
/// world ray, even for a scaled landmark, so distances compare across meshes.
struct LayerTerrainBVH: Sendable {
    fileprivate struct Node: Sendable {
        let low, high: SIMD3<Float>
        let start, end: Int
        let right: Int

        func intersects(_ ray: LayerTerrainRay, upper: Float) -> Bool {
            var enter = ray.near, leave = upper
            for axis in 0..<3 {
                let d = ray.direction[axis], o = ray.origin[axis]
                if abs(d) < 1e-12 {
                    if o < low[axis] || o > high[axis] { return false }
                } else {
                    let a = (low[axis] - o) / d, b = (high[axis] - o) / d
                    enter = max(enter, min(a, b))
                    leave = min(leave, max(a, b))
                    if enter > leave { return false }
                }
            }
            return true
        }
    }
    fileprivate let nodes: [Node]
    fileprivate let triangles: [LayerTerrainTriangle]

    init(_ source: [LayerTerrainTriangle]) throws {
        var nodes = [Node]()
        var triangles = source
        func build(_ start: Int, _ end: Int, depth: Int) throws {
            try Task.checkCancellation()
            var low = SIMD3<Float>(repeating: .infinity), high = -low
            for i in start..<end {
                let t = triangles[i]
                low = simd_min(low, simd_min(t.a, simd_min(t.b, t.c)))
                high = simd_max(high, simd_max(t.a, simd_max(t.b, t.c)))
            }
            let at = nodes.count
            nodes.append(Node(low: low, high: high, start: start, end: end, right: 0))
            guard end - start > 12, depth < 30 else { return }
            let size = high - low
            let axis = size.x >= max(size.y, size.z) ? 0 : size.y >= size.z ? 1 : 2
            let plane = (low[axis] + high[axis]) * 1.5
            var left = start, right = end
            while left < right {
                let t = triangles[left]
                if t.a[axis] + t.b[axis] + t.c[axis] < plane { left += 1 }
                else { right -= 1; triangles.swapAt(left, right) }
            }
            let middle = left == start || left == end ? (start + end) / 2 : left
            try build(start, middle, depth: depth + 1)
            let second = nodes.count
            try build(middle, end, depth: depth + 1)
            nodes[at] = Node(low: low, high: high, start: start, end: end, right: second)
        }
        if !source.isEmpty { try build(0, source.count, depth: 0) }
        self.nodes = nodes
        self.triangles = triangles
    }

    static func exposedEdges(positions: LayerVectors, indices: LayerIndices) -> [SIMD2<UInt32>] {
        var edges = [UInt64: SIMD2<UInt32>]()
        for i in stride(from: 0, to: indices.count - indices.count % 3, by: 3) {
            let a = indices[i], b = indices[i + 1], c = indices[i + 2]
            func add(_ a: UInt32, _ b: UInt32) {
                guard a != b, a < positions.count, b < positions.count,
                      simd_distance_squared(positions[Int(a)], positions[Int(b)]) >= 1 else { return }
                let key = UInt64(min(a, b)) << 32 | UInt64(max(a, b))
                if edges[key] != nil { edges[key] = SIMD2(repeating: UInt32.max) }
                else { edges[key] = [a, b] }
            }
            add(a, b); add(b, c); add(c, a)
        }
        return edges.sorted(by: { $0.key < $1.key }).compactMap { $0.value.x == UInt32.max ? nil : $0.value }
    }
}

final class LayerTerrainBudget {
    private var times = [Double](repeating: -.infinity, count: 96)
    private var cursor = 0
    private var calls = 0
    private var now = 0.0
    private(set) var deferrals = 0
    private(set) var totalCalls = 0
    var deadline: Double { max(now, times[cursor] + 1000) }

    func begin(_ time: Double) { now = time; calls = 0 }
    func take() -> Bool {
        guard calls < 8, now >= times[cursor] + 1000 else { deferrals += 1; return false }
        times[cursor] = now
        cursor = (cursor + 1) % times.count
        calls += 1
        totalCalls += 1
        return true
    }
}

struct LayerTerrainMesh: Sendable {
    let tree: LayerTerrainBVH
    let batch: Int
    let landmark: Bool
}

struct LayerTerrainVisibility: Equatable {
    var eligible: Bool
    var clip: SIMD2<Float>?
    var inverse = matrix_identity_float4x4

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.eligible == rhs.eligible && lhs.clip == rhs.clip && simd_equal(lhs.inverse, rhs.inverse)
    }
}

/// Traversal keeps stack and leaf cursor between frames. A chunk can yield
/// inside a leaf, including a dense or degenerate mesh with a single large leaf.
final class LayerTerrainQuery {
    enum Kind { case support, decoration, sight }
    enum Result { case pending, hit(Float), miss }
    private var meshIndex = 0
    private var depth = 0
    private var stack = [Int](repeating: 0, count: 32)
    private var triangle = 0
    private var end = 0
    private var local = LayerTerrainRay(origin: .zero, direction: .zero)
    private var ray = LayerTerrainRay(origin: .zero, direction: .zero)
    private var nearest = Float.infinity
    private var found = false
    private var kind = Kind.support
    private var snapshot = [LayerTerrainVisibility]()

    func start(_ ray: LayerTerrainRay, kind: Kind, visibility: [LayerTerrainVisibility]) {
        self.ray = ray; nearest = ray.far; found = false
        self.kind = kind; snapshot = visibility
        meshIndex = 0; depth = 0; triangle = 0; end = 0
    }

    func advance(_ meshes: [LayerTerrainMesh], budget: LayerTerrainBudget) -> Result {
        var operations = 0
        while meshIndex < meshes.count {
            let entry = meshes[meshIndex]
            let tree = entry.tree
            if depth == 0 && triangle == end {
                defer { meshIndex += 1 }
                let visibility = snapshot[meshIndex]
                guard visibility.eligible, !tree.nodes.isEmpty, kind == .sight || !entry.landmark else { continue }
                let lo = ray.near, hi = nearest
                guard lo <= hi else { continue }
                let inv = visibility.inverse
                let o = inv * SIMD4(ray.origin, 1), d = inv * SIMD4(ray.direction, 0)
                local = LayerTerrainRay(origin: [o.x, o.y, o.z], direction: [d.x, d.y, d.z], near: lo, far: hi)
                guard tree.nodes[0].intersects(local, upper: hi) else { continue }
                stack[0] = 0; depth = 1
                meshIndex -= 1
                continue
            }
            if operations == 0, !budget.take() { return .pending }
            operations = (operations + 1) % 192
            if triangle < end {
                let face = tree.triangles[triangle]
                triangle += 1
                if kind != .support || face.supportsPlayer,
                   let t = face.distance(local, upper: min(local.far, nearest), clip: snapshot[meshIndex].clip) {
                    nearest = t; found = true
                }
            } else {
                depth -= 1
                let index = stack[depth]
                let node = tree.nodes[index]
                if node.intersects(local, upper: min(local.far, nearest)) {
                    if node.right == 0 { triangle = node.start; end = node.end }
                    else {
                        stack[depth] = node.right
                        stack[depth + 1] = index + 1
                        depth += 2
                    }
                }
            }
            if depth == 0 && triangle == end { meshIndex += 1 }
        }
        return found ? .hit(nearest) : .miss
    }
}

struct LayerTerrainSightFrame {
    let cursor: LayerTrackerCursorPose
    let pose: LayerTrackerPose
    let frame: LayerTrackerFrame
    let ppu, speed: Float
}

final class LayerTerrainSight {
    private struct Angle {
        var yaw, elevation: Float
    }
    private struct Score {
        let angle: Angle
        var center = false
        var local = 0, forward = 0
        var clearance: Float = 8
        var travel: Float = 0
        var obstructed: Bool { center || local >= 2 }

        func beats(_ other: Self) -> Bool {
            if center != other.center { return !center }
            if local != other.local { return local < other.local }
            if forward != other.forward { return forward < other.forward }
            if clearance.rounded() != other.clearance.rounded() { return clearance.rounded() > other.clearance.rounded() }
            return travel < other.travel
        }
        func improves(_ current: Self) -> Bool {
            !center && (current.center || local < current.local || (local == current.local && forward < current.forward))
        }
    }
    private enum Phase { case idle, ground, incumbent, sweep, verifyWinner, verifyIncumbent }
    private let ray = LayerTerrainQuery()
    private var phase = Phase.idle
    private var snapshot: LayerTerrainSightFrame?
    private var visibility = [LayerTerrainVisibility]()
    private var score = Score(angle: Angle(yaw: 0, elevation: 0))
    private var angleIndex = 0, witness = 0
    private var work = false
    private var center = SIMD3<Float>.zero
    private var forward: SIMD3<Float>?
    private var away = SIMD3<Float>.zero
    private var scores = [Score]()
    private var angles = [Angle]()
    private var winner: Score?
    private var blockedFor = 0.0, checkStarted = 0.0
    private var checkedAt = -Double.infinity, next = -Double.infinity, cooldown = -Double.infinity
    private var turning = false
    private var visibilityRevision = -1
    private let world: LayerWorldFrame

    init(world: LayerWorldFrame) {
        self.world = world
        scores.reserveCapacity(12)
        angles.reserveCapacity(12)
    }

    func cancel(reset: Bool = false) {
        phase = .idle; snapshot = nil; work = false; blockedFor = 0
        next = -.infinity; checkedAt = -.infinity
        if reset { cooldown = -.infinity; turning = false }
    }

    private func changed(_ a: LayerTerrainSightFrame, _ b: LayerTerrainSightFrame) -> Bool {
        let pa = a.pose.orbit, pb = b.pose.orbit
        let turn = pa.yaw - pb.yaw
        return simd_distance_squared(a.cursor.position, b.cursor.position) >= 0.25 ||
            abs(atan2(sin(turn), cos(turn))) >= .pi / 45 || abs(pa.elevation - pb.elevation) >= .pi / 45 ||
            abs(a.pose.zoom / b.pose.zoom - 1) >= 0.05 || abs(pa.radius - pb.radius) >= 1 ||
            simd_distance_squared(a.pose.target, b.pose.target) >= 1 ||
            a.frame.near != b.frame.near || a.frame.far != b.frame.far || (a.speed > 0) != (b.speed > 0) ||
            (a.speed > 0 && abs(atan2(sin(a.cursor.heading - b.cursor.heading), cos(a.cursor.heading - b.cursor.heading))) >= .pi / 15)
    }

    func update(now: Double, live: LayerTerrainSightFrame, meshes: [LayerTerrainMesh], visibility fresh: [LayerTerrainVisibility],
                revision: Int, budget: LayerTerrainBudget, tracker: LayerTrackerCamera) -> Double {
        if tracker.turning { cancel(); turning = true; return .infinity }
        if turning { cooldown = now + 5000; turning = false }
        if revision != visibilityRevision { visibilityRevision = revision; cancel() }
        if phase == .idle {
            guard now >= next || snapshot.map({ changed($0, live) }) != false || visibility != fresh else { return next }
            guard now >= checkStarted + 250 || snapshot == nil else { return checkStarted + 250 }
            snapshot = live; visibility = fresh; checkStarted = now
            let p = live.cursor.position
            let iconHeight = boundIcon(30 / max(1e-6, live.ppu)) * 0.13
            center = p
            center.y = max(world.offsetWorldY(p.y, metres: 0.35), p.y + iconHeight)
            forward = nil
            let orbit = live.pose.orbit
            score = Score(angle: Angle(yaw: orbit.yaw, elevation: orbit.elevation))
            witness = 0
            if live.speed > 0 {
                let d = min(8, max(4, live.speed))
                away = p + SIMD3(sin(live.cursor.heading) * d, 0, cos(live.cursor.heading) * d)
                away.y = world.offsetWorldY(away.y, metres: 3)
                ray.start(LayerTerrainRay(origin: away + [0, 0.08, 0], direction: [0, -1, 0],
                                          far: away.y - world.offsetWorldY(away.y, metres: -12)),
                          kind: .support, visibility: visibility)
                phase = .ground
            } else { phase = .incumbent }
        }
        if phase == .ground {
            switch ray.advance(meshes, budget: budget) {
            case .pending: return budget.deadline
            case .miss: break
            case .hit(let distance):
                let height = away.y + 0.08 - distance
                away.y = max(world.offsetWorldY(height, metres: 0.35), height + boundIcon(30 / max(1e-6, live.ppu)) * 0.13)
                forward = away
            }
            phase = .incumbent
        }
        guard let snapshot else { return .infinity }
        if changed(snapshot, live) || ((phase == .incumbent || phase == .verifyWinner || phase == .verifyIncumbent) && visibility != fresh) {
            cancel()
            return now + 250
        }
        while phase != .idle {
            if !advanceScore(snapshot, meshes: meshes, budget: budget) { return budget.deadline }
            let orbit = snapshot.pose.orbit
            switch phase {
            case .incumbent:
                next = score.obstructed ? now + 250 : .infinity
                if !score.obstructed { blockedFor = 0; checkedAt = -.infinity; phase = .idle; return next }
                if checkedAt.isFinite { blockedFor += max(0, min(250, checkStarted - checkedAt)) }
                checkedAt = now
                guard blockedFor >= 1250, now >= cooldown else { phase = .idle; return next }
                scores.removeAll(keepingCapacity: true)
                angles.removeAll(keepingCapacity: true)
                for degrees: Float in [0, 45, -45, 90, -90, 135, -135, 180] {
                    angles.append(Angle(yaw: orbit.yaw + degrees * .pi / 180, elevation: orbit.elevation))
                }
                angleIndex = 0; phase = .sweep; beginScore(angles[0])
            case .sweep:
                scores.append(score)
                angleIndex += 1
                if angleIndex == 8 {
                    scores.sort { $0.beats($1) }
                    if scores[0].local > 0 {
                        for i in 0..<2 {
                            let angle = scores[i].angle
                            for offset in [-Float.pi / 15, Float.pi / 15] {
                                let elevation = min(snapshot.frame.maxElevation, max(snapshot.frame.minElevation, angle.elevation + offset))
                                if elevation != angle.elevation { angles.append(Angle(yaw: angle.yaw, elevation: elevation)) }
                            }
                        }
                    }
                }
                if angleIndex < angles.count { beginScore(angles[angleIndex]); continue }
                guard let best = scores.min(by: { $0.beats($1) }), !best.center else {
                    cooldown = now + 5000; phase = .idle; return next
                }
                visibility = fresh
                phase = .verifyWinner
                beginScore(best.angle)
            case .verifyWinner:
                guard !score.center else { cooldown = now + 5000; phase = .idle; return next }
                winner = score; phase = .verifyIncumbent
                beginScore(Angle(yaw: orbit.yaw, elevation: orbit.elevation))
            case .verifyIncumbent:
                if let winner, score.obstructed, winner.improves(score) {
                    tracker.turnForTerrain(yaw: winner.angle.yaw, elevation: winner.angle.elevation)
                    blockedFor = 0; phase = .idle; return now
                }
                cooldown = now + 5000; phase = .idle; return next
            case .idle, .ground: return next
            }
        }
        return next
    }

    private func beginScore(_ angle: Angle) { score = Score(angle: angle); witness = 0; work = false }

    private func advanceScore(_ frame: LayerTerrainSightFrame, meshes: [LayerTerrainMesh], budget: LayerTerrainBudget) -> Bool {
        let orbit = frame.pose.orbit
        let angle = score.angle
        let depth = LayerTrackerPose.depth(yaw: angle.yaw, elevation: angle.elevation)
        let side = SIMD3(cos(angle.yaw), 0, -sin(angle.yaw))
        while witness < (forward == nil ? 3 : 4) {
            if !work {
                let p = witness == 3 ? forward! : center + side * (witness == 1 ? 1.5 : witness == 2 ? -1.5 : 0)
                let distance = orbit.radius + simd_dot(depth, frame.pose.target - p)
                let near = max(0.04, distance - frame.frame.far)
                let far = distance - frame.frame.near
                guard far > near else { witness += 1; continue }
                ray.start(LayerTerrainRay(origin: p, direction: depth, near: near, far: far), kind: .sight, visibility: visibility)
                work = true
            }
            switch ray.advance(meshes, budget: budget) {
            case .pending: return false
            case .miss: break
            case .hit(let distance):
                if witness == 0 { score.center = true }
                if witness < 3 { score.local += 1 } else { score.forward = 1 }
                score.clearance = min(score.clearance, distance)
            }
            witness += 1; work = false
        }
        let delta = angle.yaw - orbit.yaw
        score.travel = abs(atan2(sin(delta), cos(delta))) + 1.75 * abs(angle.elevation - orbit.elevation)
        return true
    }
}

func boundIcon(_ scale: Float) -> Float { min(20, max(0.55, scale)) }

#if LAYER_AO_BAKER
// The offline baker uses a separate traversal and never consumes the locator's
// incremental query state or its per-frame terrain budget.
extension LayerTerrainBVH {
    func contactDistance(_ ray: LayerTerrainRay, limit: Float, scratch: inout [Int]) -> Float {
        guard !nodes.isEmpty else { return limit }
        scratch.removeAll(keepingCapacity: true)
        scratch.append(0)
        var closest = limit
        while let i = scratch.popLast() {
            let node = nodes[i]
            guard node.intersects(ray, upper: closest) else { continue }
            if node.right == 0 {
                for j in node.start..<node.end {
                    if let distance = triangles[j].distance(ray, upper: closest, clip: nil) { closest = distance }
                }
            } else {
                scratch.append(node.right)
                scratch.append(i + 1)
            }
        }
        return closest
    }
}
#endif

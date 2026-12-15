import Foundation
import simd

struct LayerSpring {
    var value: Float = 0
    var velocity: Float = 0

    mutating func snap(_ goal: Float) { value = goal; velocity = 0 }

    func settled(_ goal: Float, error: Float, speed: Float) -> Bool {
        abs(value - goal) <= error && abs(velocity) <= speed
    }

    @discardableResult
    mutating func step(_ goal: Float, dt: Float, time: Float, rate: Float = .infinity,
                       error: Float = 0.0001, speed: Float? = nil, instant: Bool = false) -> Bool {
        let speed = speed ?? error
        if instant || settled(goal, error: error, speed: speed) {
            snap(goal)
            return false
        }
        if dt > 0 {
            let w = 2 / time
            let e = value - goal
            let b = velocity + w * e
            let q = exp(-w * dt)
            let change = (e + b * dt) * q - e
            let limited = bound(change, -rate * dt, rate * dt)
            value += limited
            velocity = limited == change ? (velocity - w * b * dt) * q : limited / dt
            if settled(goal, error: error, speed: speed) { snap(goal); return false }
        }
        return true
    }

    mutating func constrain(_ low: Float, _ high: Float) {
        if value <= low { value = low; velocity = max(0, velocity) }
        if value >= high { value = high; velocity = min(0, velocity) }
    }
}

private func bound(_ n: Float, _ low: Float, _ high: Float) -> Float { max(low, min(high, n)) }
private func radians(_ degrees: Float) -> Float { degrees * .pi / 180 }
private func wrap(_ angle: Float) -> Float { atan2(sin(angle), cos(angle)) }
private func nearest(_ angle: Float, from: Float) -> Float { from + wrap(angle - from) }
private func mix(_ a: Float, _ b: Float, _ t: Float) -> Float { a + (b - a) * t }

struct LayerTrackerPose: Equatable {
    var eye, target: SIMD3<Float>
    var zoom: Float

    var orbit: (yaw: Float, elevation: Float, radius: Float) {
        let d = eye - target
        let r = max(1e-6, simd_length(d))
        return (atan2(-d.x, -d.z), asin(bound(d.y / r, -1, 1)), r)
    }

    static func depth(yaw: Float, elevation: Float) -> SIMD3<Float> {
        let horizontal = cos(elevation)
        return [-sin(yaw) * horizontal, sin(elevation), -cos(yaw) * horizontal]
    }
}

struct LayerTrackerFrame {
    let width, height, left, bottom, frameHeight, minZoom, maxZoom: Float
    let reducedMotion: Bool
    let near, far: Float
    var baseline: Float {
        bound(frameHeight * min(max(1, width - left), max(1, height - bottom)) / (100 * height), minZoom, maxZoom)
    }
    let minElevation = Float.pi * 0.01
    let maxElevation = Float.pi * 0.5 - 0.12
}

struct LayerTrackerPreference: Equatable {
    var heading, elevation, zoomRatio: Float
}

struct LayerTrackerViewState: Equatable {
    var mode: LocatorViewMode = .off
    var follow = false
    var centered = true
    var returnID: UInt64 = 0
    var binding: LocatorBinding?
    var preference: LayerTrackerPreference?
}

struct LayerTrackerCursorPose: Equatable {
    let position: SIMD3<Float>
    let heading, pitch: Float
    let moving: Bool
}

struct LayerTrackerOutput {
    var pose: LayerTrackerPose?
    var cursor: LayerTrackerCursorPose?
    var animating = false
    var deadline = Double.infinity
}

private struct VectorSpring {
    var x = LayerSpring(), y = LayerSpring(), z = LayerSpring()
    var value: SIMD3<Float> { [x.value, y.value, z.value] }
    mutating func snap(_ goal: SIMD3<Float>) {
        x.snap(goal.x); y.snap(goal.y); z.snap(goal.z)
    }
    mutating func stop() { x.velocity = 0; y.velocity = 0; z.velocity = 0 }
    mutating func constrain(_ lo: SIMD3<Float>, _ hi: SIMD3<Float>) {
        x.constrain(lo.x, hi.x); y.constrain(lo.y, hi.y); z.constrain(lo.z, hi.z)
    }
    mutating func step(_ goal: SIMD3<Float>, dt: Float, time: Float, error: Float,
                       speed: Float, instant: Bool) -> Bool {
        let a = x.step(goal.x, dt: dt, time: time, error: error, speed: speed, instant: instant)
        let b = y.step(goal.y, dt: dt, time: time, error: error, speed: speed, instant: instant)
        let c = z.step(goal.z, dt: dt, time: time, error: error, speed: speed, instant: instant)
        return a || b || c
    }
}

final class LayerTrackerCamera {
    struct Channels: OptionSet {
        let rawValue: Int
        static let orbit = Self(rawValue: 1)
        static let zoom = Self(rawValue: 2)
        static let pan = Self(rawValue: 4)
    }
    enum Flight { case grounded, airborne, landing }
    private enum Owner { case auto, free, returning }

    private struct Moment {
        var position = SIMD3<Float>.zero
        var target = SIMD3<Float>.zero
        var yaw: Float = 0
        var elevation: Float = 0
        var radius: Float = 1
        var zoom: Float = 0
        var heading: Float = 0
        var pitch: Float = 0
        var time: Double = 0
    }

    private let world: LayerWorldFrame
    private let design: LayerTrackerPreference
    private let orbitRadius: Float
    private var view = LayerTrackerViewState()
    private(set) var preference: LayerTrackerPreference
    private var incumbent: LayerTrackerPreference?
    private var owner = Owner.auto
    private var held = false
    private var settling = false
    private var manualAnchor: TrackerSample?
    private var movedDuringGesture = false
    private var manualStart: LayerTrackerPose?
    private var manualFlight = false
    private var manualChannels: Channels = []
    private var oneShot = false
    private var seed = true
    private var centerOnce = true
    private var writing = false
    private var frame: LayerTrackerFrame?
    private(set) var sample: TrackerSample?
    private(set) var flight = Flight.grounded
    private var motion: (dy: Float, vy: Float)?
    private var supportSequence: UInt64?
    private var nearbySupport = false
    private var highClearances = 0
    private var strongVertical = 0
    private var landingAt = Double.infinity
    private var cadence: Float = 1
    private var movingUntil = -Double.infinity
    private(set) var horizontalSpeed: Float = 0
    private var cursorHeading: Float
    private var desiredPitch: Float = 0
    private var destination = SIMD3<Float>.zero
    private var low = SIMD3<Float>.zero
    private var high = SIMD3<Float>.zero
    private var position = VectorSpring()
    private var cursorYaw = LayerSpring(), cursorPitch = LayerSpring()
    private var yaw = LayerSpring(), elevation = LayerSpring(), radius = LayerSpring(), logZoom = LayerSpring()
    private var left = LayerSpring(), bottom = LayerSpring()
    private var offset = VectorSpring(), base = VectorSpring()
    private var clock: Double?
    private var remainder = 0.0
    private static let step = 1.0 / 120
    private var history = [Moment](repeating: Moment(), count: 4)
    private var historyIndex = 0
    private var historyCount = 0
    private var rendered = Moment()
    private var outputPose: LayerTrackerPose?

    var turning: Bool { incumbent != nil }
    var savedPreference: LayerTrackerPreference { incumbent ?? preference }
    private var wantsCamera: Bool { (view.follow || oneShot) && owner != .free }
    var terrainAllowed: Bool { wantsCamera && writing && !held && flight == .grounded && frame?.reducedMotion == false }

    init(world: LayerWorldFrame, direction: SIMD3<Float>, span: Float) {
        self.world = world
        orbitRadius = max(1, span * 2)
        let heading = atan2(-direction.x, -direction.z)
        design = LayerTrackerPreference(heading: heading, elevation: asin(direction.y), zoomRatio: 1)
        preference = design
        cursorHeading = heading
        cursorYaw.snap(heading)
    }

    func setView(_ next: LayerTrackerViewState) {
        guard next != view else { return }
        let explicit = next.returnID > 0 && next.returnID != view.returnID
        if next.binding != view.binding {
            clearSample()
            owner = .auto
            held = false; settling = false; movedDuringGesture = false
            manualAnchor = nil; manualStart = nil; manualChannels = []
            preference = next.preference ?? design
            incumbent = nil
        }
        if explicit || (next.follow && !view.follow) || next.centered != view.centered {
            oneShot = explicit && !next.follow
            manualChannels = []
            startReturn()
        } else if !next.follow && view.follow {
            owner = .auto; oneShot = false; held = false; settling = false; writing = false
            manualAnchor = nil
        }
        if next.mode == .off { clearSample(); preference = design; incumbent = nil }
        view = next
    }

    private func startReturn() { owner = .returning; seed = true; centerOnce = true; writing = false }

    func hold() {
        guard view.follow, view.centered, !held else { return }
        held = true
        if !settling { manualAnchor = sample; movedDuringGesture = false }
        settling = false
        writing = false
        if owner != .free { seed = true }
    }

    func beginManual(_ channels: Channels, pose: LayerTrackerPose) {
        guard view.follow, view.centered else { return }
        if !held && !settling && owner != .free { manualAnchor = sample; movedDuringGesture = false }
        owner = .free
        if manualStart == nil {
            manualStart = pose
            manualFlight = flight != .grounded && frame?.reducedMotion == false
        }
        manualChannels.formUnion(channels)
        seed = true; writing = false
    }

    func release(settle: Bool, pose: LayerTrackerPose) {
        guard held else { return }
        held = false
        settling = settle && owner == .free
        if !settling { settleManual(pose) }
        returnAfterMovement()
    }

    func finishInput(pose: LayerTrackerPose) {
        guard !held else { return }
        settling = false
        settleManual(pose)
        returnAfterMovement()
    }

    private func settleManual(_ pose: LayerTrackerPose) {
        guard let start = manualStart, let f = frame else { return }
        let a = start.orbit, b = pose.orbit
        if manualChannels.contains(.orbit), abs(wrap(b.yaw - a.yaw)) > 1e-4 || abs(b.elevation - a.elevation) > 1e-4 {
            preference.heading = nearest(b.yaw, from: preference.heading)
            preference.elevation = bound(manualFlight ? preference.elevation + b.elevation - a.elevation : b.elevation,
                                         f.minElevation, f.maxElevation)
            incumbent = nil
        }
        if manualChannels.contains(.zoom), abs(log(pose.zoom / start.zoom)) > 1e-4 {
            let ratio = manualFlight ? preference.zoomRatio * pose.zoom / start.zoom : pose.zoom / f.baseline
            preference.zoomRatio = min(ratio, f.maxZoom / f.baseline)
        }
        manualStart = nil; manualChannels = []
    }

    private func returnAfterMovement() {
        if owner == .free, !held, !settling, movedDuringGesture { startReturn() }
    }

    private func clearSample() {
        sample = nil
        seed = true; centerOnce = true; writing = false
        movingUntil = -.infinity
        outputPose = nil
        resetFlight()
    }

    private func resetFlight() {
        flight = .grounded
        motion = nil
        invalidateSupport()
    }

    func invalidateSupport() {
        supportSequence = nil
        nearbySupport = false
        highClearances = 0; strongVertical = 0
        landingAt = .infinity
    }

    @discardableResult
    func setSample(_ next: TrackerSample?) -> Bool {
        guard let next else {
            let changed = sample != nil
            clearSample()
            return changed
        }
        let prior = sample
        let sameLevel = prior?.level == next.level
        if let prior, sameLevel, next.sequence <= prior.sequence || next.receivedAtMs < prior.receivedAtMs { return false }
        advance(next.receivedAtMs, event: true)
        let dt = prior.map { Float((next.receivedAtMs - $0.receivedAtMs) / 1000) } ?? 0
        let delta = prior.map { next.position - $0.position } ?? .zero
        let horizontal = hypot(delta.x, delta.z)
        let horizon = min(dt, 2)
        let teleport = sameLevel && (horizontal > max(80, 45 * horizon) || abs(delta.y) > max(120, 75 * horizon))
        let discontinuity = !sameLevel || teleport
        let gap = dt > 4
        sample = next
        motion = nil
        if held || owner == .free {
            if manualAnchor == nil { manualAnchor = next }
            if let anchor = manualAnchor {
                let delta = next.position - anchor.position
                if teleport || (anchor.level == next.level && (hypot(delta.x, delta.z) >= 0.20 || abs(delta.y) >= 0.40)) {
                    movedDuringGesture = true
                    returnAfterMovement()
                }
            }
        }
        if gap || discontinuity {
            cadence = 1; horizontalSpeed = 0; movingUntil = -.infinity; desiredPitch = 0
            position.stop()
            resetFlight()
        }
        let previousGoal = destination
        destination = world.world(next.position)
        low = simd_min(position.value, simd_min(previousGoal, destination))
        high = simd_max(position.value, simd_max(previousGoal, destination))
        if discontinuity {
            position.snap(destination)
            low = destination; high = destination
            cursorHeading = nearest(teleport ? cursorYaw.value : design.heading, from: cursorYaw.value)
            cursorYaw.snap(cursorHeading); cursorPitch.snap(0)
            if wantsCamera { startReturn() }
            record(clock ?? next.receivedAtMs, reset: true)
            return true
        }
        guard !gap else { return true }
        if horizontal >= 0.15 - 1e-7 { cursorHeading = nearest(atan2(delta.x, -delta.z), from: rendered.heading) }
        if dt > 0 {
            motion = (delta.y, delta.y / dt)
            if horizontal >= 0.20 || abs(delta.y) >= 0.40 { cadence = 0.75 * cadence + 0.25 * bound(dt, 0.5, 1.5) }
            horizontalSpeed = horizontal >= 0.15 - 1e-7 ? horizontal / dt : 0
            if horizontalSpeed > 0 || abs(delta.y) >= 0.15 { movingUntil = next.receivedAtMs + 1250 * Double(dt) }
        }
        desiredPitch = bound(atan2(destination.y - previousGoal.y, max(horizontal, 0.15)), -radians(18), radians(18))
        return true
    }

    func setSupport(sequence: UInt64, clearance: Float?, now: Double) {
        guard sequence == sample?.sequence, supportSequence != sequence else { return }
        if let prior = supportSequence, prior + 1 != sequence {
            highClearances = 0; strongVertical = 0; landingAt = .infinity
        }
        supportSequence = sequence
        let (dy, vy) = motion ?? (0, .infinity)
        let strong = clearance == nil && abs(vy) >= 4 && abs(dy) >= 2
        if strong {
            let direction = dy > 0 ? 1 : -1
            strongVertical = strongVertical * direction > 0 ? strongVertical + direction : direction
        } else { strongVertical = 0 }
        highClearances = (clearance ?? 0) >= 2.5 && nearbySupport ? highClearances + 1 : 0
        if let clearance, clearance < 1.8 { nearbySupport = true }
        let launch = motion != nil && (((clearance ?? 0) >= 1.8 && abs(dy) >= 1 && abs(vy) >= 1.8) ||
            highClearances >= 2 || abs(strongVertical) >= 2)
        if flight != .airborne, launch {
            stopTerrainTurn()
            flight = .airborne
            landingAt = .infinity
        } else if flight == .airborne {
            if motion != nil, (clearance ?? .infinity) <= 0.65, abs(vy) <= 1.2, !launch {
                if !landingAt.isFinite { landingAt = now + 600 }
            } else { landingAt = .infinity }
        }
    }

    func turnForTerrain(yaw: Float, elevation: Float) {
        incumbent = preference
        preference.heading = nearest(yaw, from: rendered.yaw)
        preference.elevation = elevation
    }

    private func stopTerrainTurn() {
        guard incumbent != nil else { return }
        preference.heading = rendered.yaw; preference.elevation = rendered.elevation
        yaw.snap(rendered.yaw)
        incumbent = nil
    }

    private func tick(_ now: Double, dt: Float, instant: Bool) -> Bool {
        guard let sample else { return false }
        if flight == .airborne, now >= sample.receivedAtMs + 4000 {
            resetFlight(); flight = .landing
        }
        let moving = now < movingUntil
        var busy = position.step(destination, dt: dt, time: bound(0.55 * cadence, 0.28, 0.78),
                                 error: 0.01, speed: 0.03, instant: instant)
        position.constrain(low, high)
        busy = cursorYaw.step(cursorHeading, dt: dt, time: 0.07, instant: instant) || busy
        busy = cursorPitch.step(moving ? desiredPitch : 0, dt: dt, time: 0.18, instant: instant) || busy
        if flight == .airborne, supportSequence == sample.sequence, now >= landingAt {
            flight = .landing; landingAt = .infinity
        }
        guard let f = frame, writing else { return busy }
        let airborne = flight == .airborne && !f.reducedMotion
        let yawBusy = yaw.step(nearest(preference.heading, from: yaw.value), dt: dt, time: 0.8, rate: radians(25), instant: instant)
        let elevationGoal = airborne ? bound(radians(74), f.minElevation, f.maxElevation - radians(1))
            : bound(preference.elevation, f.minElevation, f.maxElevation)
        let tiltBusy = elevation.step(elevationGoal, dt: dt, time: airborne ? 0.45 : 0.9,
                                      rate: radians(airborne ? 40 : 12), instant: instant)
        elevation.constrain(f.minElevation, f.maxElevation)
        var cameraBusy = radius.step(orbitRadius, dt: dt, time: 0.27, instant: instant) || yawBusy || tiltBusy
        let zoom = bound(f.baseline * preference.zoomRatio, f.minZoom, f.maxZoom)
        let zoomBusy = logZoom.step(log(zoom * (airborne ? 1.30 : 1)), dt: dt,
                                   time: airborne ? 0.35 : flight == .landing ? 0.7 : 0.28, instant: instant)
        cameraBusy = zoomBusy || cameraBusy
        if flight == .landing && !tiltBusy && !zoomBusy { flight = .grounded }
        if turning && !yawBusy && !tiltBusy { incumbent = nil }
        cameraBusy = left.step(f.left, dt: dt, time: 0.25, error: 0.02, instant: instant) || cameraBusy
        cameraBusy = bottom.step(f.bottom, dt: dt, time: 0.25, error: 0.02, instant: instant) || cameraBusy

        let depth = LayerTrackerPose.depth(yaw: yaw.value, elevation: elevation.value)
        let right = simd_normalize(simd_cross(SIMD3(0, 1, 0), depth))
        let up = simd_cross(depth, right)
        let ppu = f.height * exp(logZoom.value) / f.frameHeight
        let tolerance = 0.25 / (sqrt(3) * ppu)
        let distance: Float = moving && flight != .airborne && !f.reducedMotion ? min(6, 0.35 * horizontalSpeed) : 0
        var lead = SIMD3(sin(cursorHeading) * distance, 0, cos(cursorHeading) * distance)
        let centered = centerOnce || view.centered
        if centered { lead = depth * simd_dot(lead, depth) }
        let correction = lead - right * (left.value / (2 * ppu)) - up * (bottom.value / (2 * ppu))
        if !centered {
            let delta = position.value - base.value - lead
            let x = simd_dot(delta, right), y = simd_dot(delta, up)
            let xLimit = max(1, f.width - left.value) / (4 * ppu)
            let yLimit = max(1, f.height - bottom.value) / (4 * ppu)
            let goal = base.value + right * (x - bound(x, -xLimit, xLimit)) + up * (y - bound(y, -yLimit, yLimit))
            cameraBusy = base.step(goal, dt: dt, time: 0.20, error: tolerance * 0.01,
                                   speed: tolerance, instant: instant) || cameraBusy
        }
        cameraBusy = offset.step(correction, dt: dt, time: owner == .returning ? 0.27 : 0.25, error: tolerance,
                                 speed: tolerance, instant: instant) || cameraBusy
        if !cameraBusy && centerOnce { base.snap(position.value); centerOnce = false }
        return busy || cameraBusy
    }

    private func read(_ time: Double) -> Moment {
        Moment(position: position.value, target: offset.value + (view.centered || centerOnce ? position.value : base.value),
               yaw: yaw.value, elevation: elevation.value, radius: radius.value, zoom: logZoom.value,
               heading: cursorYaw.value, pitch: cursorPitch.value, time: time)
    }

    private func record(_ time: Double, reset: Bool = false) {
        if reset { historyCount = 0 }
        if historyCount > 0 && time - history[historyIndex].time < 1e-6 { return }
        historyIndex = (historyIndex + 1) % 4
        historyCount = min(4, historyCount + 1)
        history[historyIndex] = read(time)
    }

    private func advance(_ raw: Double, event: Bool = false) {
        let previous = clock ?? raw
        let now = max(previous, raw)
        clock = now
        guard sample != nil else { return }
        let elapsed = (now - previous) / 1000
        if elapsed > 2 || frame?.reducedMotion == true {
            _ = tick(now, dt: 0, instant: true)
            remainder = 0
            record(now, reset: true)
            return
        }
        remainder += elapsed
        while remainder + 1e-10 >= Self.step {
            remainder = max(0, remainder - Self.step)
            let time = now - remainder * 1000
            _ = tick(time, dt: Float(Self.step), instant: false)
            record(time)
        }
        if event && remainder > 1e-9 {
            _ = tick(now, dt: Float(remainder), instant: false)
            remainder = 0
            record(now)
        }
    }

    func update(now: Double, frame next: LayerTrackerFrame, current: LayerTrackerPose, canWrite: Bool) -> LayerTrackerOutput {
        let owns = canWrite && wantsCamera && !held && sample != nil
        if next.reducedMotion { stopTerrainTurn() }
        if !owns { writing = false }
        advance(now)
        let taking = owns && (!writing || seed)
        if taking {
            if owner == .returning { settleManual(current) }
            let orbit = current.orbit
            yaw.snap(nearest(orbit.yaw, from: preference.heading))
            elevation.snap(orbit.elevation)
            radius.snap(orbit.radius)
            logZoom.snap(log(current.zoom))
            offset.snap(current.target - position.value)
            left.snap(next.left); bottom.snap(next.bottom)
            centerOnce = true; seed = false
        }
        writing = owns
        frame = next
        guard let sample else { return LayerTrackerOutput() }
        let busy = tick(now, dt: 0, instant: next.reducedMotion)
        if taking || next.reducedMotion { remainder = 0; record(clock ?? now, reset: true) }
        rendered = read(now)
        if busy && historyCount > 0 && !taking && !next.reducedMotion {
            let presentation = (clock ?? now) - Self.step * 1000
            var to = history[historyIndex], from = to
            for i in 1..<historyCount {
                from = history[(historyIndex + 4 - i) % 4]
                if from.time <= presentation { break }
                to = from
            }
            let a = from.time == to.time ? 1 : bound(Float((presentation - from.time) / (to.time - from.time)), 0, 1)
            rendered.position = from.position + (to.position - from.position) * a
            rendered.target = from.target + (to.target - from.target) * a
            rendered.yaw = mix(from.yaw, to.yaw, a); rendered.elevation = mix(from.elevation, to.elevation, a)
            rendered.radius = mix(from.radius, to.radius, a); rendered.zoom = mix(from.zoom, to.zoom, a)
            rendered.heading = mix(from.heading, to.heading, a); rendered.pitch = mix(from.pitch, to.pitch, a)
        }
        let moving = now < movingUntil && !next.reducedMotion
        let cursor = LayerTrackerCursorPose(position: rendered.position, heading: rendered.heading, pitch: rendered.pitch, moving: moving)
        if owns {
            let eye = rendered.target + LayerTrackerPose.depth(yaw: rendered.yaw, elevation: rendered.elevation) * rendered.radius
            outputPose = taking && !next.reducedMotion ? current : LayerTrackerPose(eye: eye, target: rendered.target, zoom: exp(rendered.zoom))
            if !busy && owner == .returning { owner = .auto; oneShot = false }
        } else { outputPose = nil }
        let stale = flight == .airborne ? sample.receivedAtMs + 4000 : .infinity
        return LayerTrackerOutput(pose: outputPose, cursor: cursor, animating: !next.reducedMotion && busy,
                                  deadline: min(moving ? movingUntil : .infinity, landingAt, stale))
    }
}

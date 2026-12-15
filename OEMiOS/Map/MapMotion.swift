import Foundation
import CoreGraphics

/// All positions are map units; velocities, resistance and stop tolerances are
/// screen points. The viewport's recognizers never own a second camera offset.
struct MapMotion {
    enum Phase: String { case idle, dragging, pinching, quickZoom, inertia, returning, navigation }
    private(set) var center = CGPoint.zero
    private(set) var factor: CGFloat = 1
    private(set) var phase = Phase.idle
    private(set) var boundary = MapCoverage.Domain.Result(center: .zero, outerDistance: 0, rest: .zero, distance: 0, visibleFraction: 0, coverageFraction: 0, fallback: false)
    private(set) var size = CGSize.zero
    private(set) var maximumFactor: CGFloat = 16
    private var coverage: MapCoverage?
    private var domain: MapCoverage.Domain?
    private var domainFactor: CGFloat = 0
    private var lastZoomPoint: CGPoint?
    private var lastZoomFactor: CGFloat = 0
    private var zoomAnchor: CGPoint?
    private var zoomScreen: CGPoint?
    private var velocity = CGPoint.zero
    private var previousTime: Double?
    private var transition: Transition?
    var animating: Bool { phase == .inertia || phase == .returning || phase == .navigation }
    var limit: CGFloat { min(80, min(size.width, size.height) * 0.18) }
    var targetVisibleFraction: CGFloat { domain?.targetFraction ?? 0 }
    var legalFactor: CGFloat { max(1, min(factor, maximumFactor)) }

    private struct Transition {
        let origin: CGPoint
        let destination: CGPoint
        let fromFactor: CGFloat
        let toFactor: CGFloat
        let start: Double
        let duration: Double
    }

    mutating func configure(coverage: MapCoverage, size: CGSize, position: (center: CGPoint, factor: CGFloat)? = nil) {
        self.coverage = coverage
        self.size = size
        maximumFactor = max(1, coverage.maximumScale * 4)
        domain = nil
        if let position {
            set(center: position.center, factor: position.factor)
        } else {
            update(center, factor: factor, elastic: false)
        }
    }

    mutating func interrupt() {
        phase = .idle
        velocity = .zero
        previousTime = nil
        transition = nil
    }

    mutating func begin(_ phase: Phase) {
        interrupt()
        self.phase = phase
        lastZoomPoint = nil
        zoomAnchor = nil
        zoomScreen = nil
    }

    mutating func set(center: CGPoint, factor: CGFloat, resting: Bool = true) {
        interrupt()
        lastZoomPoint = nil
        update(center, factor: max(1, min(factor, maximumFactor)), elastic: false)
        if resting {
            self.center = boundary.rest
            boundary = MapCoverage.Domain.Result(center: self.center, outerDistance: 0, rest: self.center, distance: 0,
                visibleFraction: domain?.visibleFraction(at: self.center) ?? 0, coverageFraction: domain?.effectiveFraction(at: self.center) ?? 0, fallback: boundary.fallback)
        }
    }

    mutating func drag(_ translation: CGPoint) {
        guard translation != .zero else { return }
        update(CGPoint(x: center.x - translation.x / factor, y: center.y - translation.y / factor), factor: factor, elastic: true)
    }

    mutating func zoom(_ requested: CGFloat, anchor: CGPoint, screen: CGPoint, elastic: Bool) {
        zoomAnchor = anchor
        zoomScreen = screen
        var logarithm = log(max(0.001, requested))
        let upper = log(maximumFactor)
        if elastic {
            if logarithm < 0 { logarithm = -0.18 * tanh(-logarithm / 0.18) }
            if logarithm > upper { logarithm = upper + 0.18 * tanh((logarithm - upper) / 0.18) }
        } else { logarithm = max(0, min(logarithm, upper)) }
        let next = exp(logarithm)
        let point = CGPoint(x: anchor.x - (screen.x - size.width / 2) / next,
                            y: anchor.y - (screen.y - size.height / 2) / next)
        guard lastZoomPoint != point || lastZoomFactor != next else { return }
        update(point, factor: next, elastic: true)
        lastZoomPoint = point
        lastZoomFactor = next
    }

    mutating func end(velocity: CGPoint = .zero, inertia: Bool = false, at time: Double) {
        if boundary.distance * factor > 0.5 || abs(log(factor / legalFactor)) > 0.0001 {
            startReturn(at: time)
        } else if inertia && hypot(velocity.x, velocity.y) > 30 {
            let speed = hypot(velocity.x, velocity.y), multiplier = min(1, 2500 / speed)
            self.velocity = CGPoint(x: -velocity.x * multiplier, y: -velocity.y * multiplier)
            phase = .inertia
            previousTime = time
        } else {
            interrupt()
            center = boundary.rest
            boundary = result(at: center)
        }
    }

    mutating func navigate(to point: CGPoint, factor: CGFloat, at time: Double, animated: Bool) {
        let targetFactor = max(1, min(factor, maximumFactor))
        let destination = coverage?.domain(viewport: size, factor: targetFactor).rest(point) ?? point
        if !animated { set(center: destination, factor: targetFactor); return }
        interrupt()
        phase = .navigation
        transition = Transition(origin: center, destination: destination, fromFactor: self.factor, toFactor: targetFactor,
                                start: time, duration: 0.28)
    }

    mutating func advance(at time: Double) {
        if phase == .inertia {
            guard let previousTime, time > previousTime else { return }
            // Integrate only to the stopping speed, even if a callback spans it.
            let decayRate: CGFloat = 5
            let stopSpeed: CGFloat = 20
            let untilStop = max(0, log(hypot(velocity.x, velocity.y) / stopSpeed) / decayRate)
            let elapsed = time - previousTime
            let dt = min(elapsed, untilStop)
            self.previousTime = time
            let decay = exp(-decayRate * dt)
            let travel = (1 - decay) / decayRate
            let next = CGPoint(x: center.x + velocity.x * travel / factor, y: center.y + velocity.y * travel / factor)
            velocity = CGPoint(x: velocity.x * decay, y: velocity.y * decay)
            update(next, factor: factor, elastic: true)
            if boundary.distance * factor > 0.5 { startReturn(at: previousTime + dt) }
            else if elapsed >= untilStop { end(at: time) }
        } else if let transition, phase == .returning || phase == .navigation {
            let elapsed = max(0, time - transition.start)
            let t = min(1, elapsed / transition.duration)
            // A finite, monotonic ease-out has no long low-velocity tail. Both
            // zoom correction and spatial return finish under the same owner.
            let progress = 1 - pow(1 - t, 3)
            let nextFactor = transition.fromFactor * pow(transition.toFactor / transition.fromFactor, progress)
            let denominator = 1 - transition.fromFactor / transition.toFactor
            let fraction = abs(denominator) > 1e-8 ? (1 - transition.fromFactor / nextFactor) / denominator : progress
            let next = CGPoint(x: transition.origin.x + (transition.destination.x - transition.origin.x) * fraction,
                               y: transition.origin.y + (transition.destination.y - transition.origin.y) * fraction)
            update(next, factor: nextFactor, elastic: false)
            if t >= 1 {
                interrupt()
                update(transition.destination, factor: transition.toFactor, elastic: false)
            }
        }
    }

    private mutating func startReturn(at time: Double) {
        let targetFactor = legalFactor
        var requested = center
        if targetFactor != factor, let zoomAnchor, let zoomScreen {
            requested = CGPoint(x: zoomAnchor.x - (zoomScreen.x - size.width / 2) / targetFactor,
                                y: zoomAnchor.y - (zoomScreen.y - size.height / 2) / targetFactor)
        }
        let destination = targetFactor == factor ? boundary.rest : (coverage?.domain(viewport: size, factor: targetFactor).rest(requested) ?? requested)
        phase = .returning
        velocity = .zero
        previousTime = nil
        transition = Transition(origin: center, destination: destination, fromFactor: factor, toFactor: targetFactor,
                                start: time, duration: 0.32)
    }

    private mutating func update(_ point: CGPoint, factor: CGFloat, elastic: Bool) {
        let before = boundary.outerDistance * self.factor
        self.factor = factor
        boundary = result(at: point, previousOuterDistance: before, elastic: elastic)
        center = boundary.center
    }

    private mutating func result(at point: CGPoint, previousOuterDistance: CGFloat = 0, elastic: Bool = false) -> MapCoverage.Domain.Result {
        if domain == nil || domainFactor != factor {
            domain = coverage?.domain(viewport: size, factor: factor)
            domainFactor = factor
        }
        return domain?.resolve(point, previousOuterDistance: previousOuterDistance, factor: factor, limit: elastic ? limit : 0) ?? MapCoverage.Domain.Result(center: point, outerDistance: 0, rest: point, distance: 0, visibleFraction: 0, coverageFraction: 0, fallback: false)
    }
}

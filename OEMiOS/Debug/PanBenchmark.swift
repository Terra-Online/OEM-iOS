#if DEBUG
import UIKit
import Darwin

// Launch-only diagnostics: no UI, gesture synthesis, persisted camera changes,
// or display link when no benchmark is requested. Other native map layers
// can account for synchronous work with record(_:seconds:).
@MainActor enum MapPanProbe {
    fileprivate static weak var recorder: PanBenchmark?
    static weak var interaction: InteractionTrace?
    static var activeMarkers: Int?
    static var isActive: Bool { recorder?.measuring == true || interaction?.isActive == true }
    static func record(_ name: String, seconds: Double) {
        if let recorder, recorder.measuring { recorder.record(name, seconds: seconds) }
        interaction?.record(name, seconds: seconds)
    }
}

private struct PanSamples {
    var values: [Double] = []
    mutating func append(_ seconds: Double) { values.append(seconds) }
    var report: [String: Any] {
        let sorted = values.sorted()
        func percentile(_ fraction: Double) -> Double { sorted.percentile(fraction) * 1_000 }
        return ["count": values.count, "totalMs": values.reduce(0, +) * 1_000,
                "meanMs": values.isEmpty ? 0 : values.reduce(0, +) * 1_000 / Double(values.count),
                "p50Ms": percentile(0.5), "p95Ms": percentile(0.95), "p99Ms": percentile(0.99),
                "maximumMs": percentile(1), "over120HzBudget": values.filter { $0 > 1.0 / 120 }.count,
                "over25Ms": values.filter { $0 > 0.025 }.count,
                "over50Ms": values.filter { $0 > 0.050 }.count, "over100Ms": values.filter { $0 > 0.100 }.count]
    }
}

private extension Array where Element: Numeric {
    // The caller sorts once before requesting the nearest-rank percentiles.
    func percentile(_ fraction: Double) -> Element {
        guard !isEmpty else { return .zero }
        return self[Swift.max(0, Int(ceil(Double(count) * fraction)) - 1)]
    }
}

@MainActor final class PanBenchmark: NSObject {
    private let info: [String: Any]
    private let path: [CGPoint]
    private let step: (CGPoint, CGFloat) -> CGPoint?
    private let zoomRange: ClosedRange<CGFloat>?
    private let factor: CGFloat
    private let reset: () -> Void
    private let completion: () -> Void
    private var link: CADisplayLink?
    private var epoch: CFTimeInterval?
    private var measuredStart: CFTimeInterval?
    private var previousTimestamp: CFTimeInterval?
    private var previousArrival: CFTimeInterval?
    private var previousCamera: CGPoint?
    private var mainCPUStart: Double?
    private var previousMainCPU: Double?
    private var samples: [String: PanSamples] = [:]
    private var activeMarkers: [Int] = []
    private var admittedDistance: CGFloat = 0
    private var requestedDistance: CGFloat = 0
    private var callbacks = 0
    private var missedCadence = 0
    private var finished = false
    private var preparedMeasuredPass = false
    private let delay: Double
    private let duration: Double
    fileprivate private(set) var measuring = false

    init(info: [String: Any], size: CGSize, factor: CGFloat, zoomRange: ClosedRange<CGFloat>?,
         step: @escaping (CGPoint, CGFloat) -> CGPoint?, reset: @escaping () -> Void, completion: @escaping () -> Void) {
        self.info = info
        self.factor = factor
        self.zoomRange = zoomRange
        self.step = step
        self.reset = reset
        self.completion = completion
        // Same warm and measured path, expressed in screen points. Include long
        // vertical and diagonal legs and reversals rather than tiny local pans.
        let width = size.width * 2, height = size.height * 2
        path = LaunchOptions.inertiaBenchmark ? [] : [.zero, CGPoint(x: 0, y: height), .zero, CGPoint(x: width, y: height),
                CGPoint(x: -width, y: -height), .zero]
        func argument(_ name: String, fallback: Double, range: ClosedRange<Double>) -> Double {
            let prefix = "--map-pan-benchmark-\(name)="
            let value = LaunchOptions.value(prefix).flatMap(Double.init) ?? fallback
            return value.isFinite ? min(range.upperBound, max(range.lowerBound, value)) : fallback
        }
        delay = argument("delay", fallback: 0.75, range: 0...60)
        duration = argument("duration", fallback: 6, range: 2...30)
    }

    func start(maximumFPS: Int) {
        let link = CADisplayLink(target: self, selector: #selector(advance(_:)))
        let maximum = Float(max(1, maximumFPS))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: maximum, maximum: maximum, preferred: maximum)
        self.link = link
        MapPanProbe.recorder = self
        var start = info
        start["delaySeconds"] = delay
        start["passSeconds"] = duration
        start["path"] = path.map { [$0.x, $0.y] }
        if let zoomRange { start["zoomFactorRange"] = [zoomRange.lowerBound, zoomRange.upperBound] }
        Self.emit("MapPanBenchmarkStart", start)
        link.add(to: .main, forMode: .common)
    }

    func record(_ name: String, seconds: Double) { samples[name, default: PanSamples()].append(seconds) }

    @objc private func advance(_ link: CADisplayLink) {
        let arrival = CACurrentMediaTime()
        if epoch == nil { epoch = arrival }
        guard let epoch else { return }
        let elapsed = arrival - epoch
        guard elapsed >= delay else { return }
        let measuredEpoch = delay + duration + 0.75
        if elapsed < delay + duration {
            _ = replay(at: (elapsed - delay) / duration)
            return
        }
        if elapsed < measuredEpoch {
            if !preparedMeasuredPass { reset(); preparedMeasuredPass = true }
            return
        }
        if !measuring {
            // Normalize the input before measurement; neither the final warm
            // displacement nor cached pending layout is counted as pan input.
            if !preparedMeasuredPass { reset(); preparedMeasuredPass = true }
            previousCamera = replay(at: 0)
            measuring = true
            measuredStart = arrival
            mainCPUStart = ProcessMetrics.mainThreadCPU()
            previousMainCPU = mainCPUStart
            Self.emit("MapPanBenchmarkMeasured", ["clock": arrival])
        }
        guard let measuredStart else { return }
        let progress = min(1, (arrival - measuredStart) / duration)
        if let previousTimestamp { record("displayTimestampInterval", seconds: link.timestamp - previousTimestamp) }
        if let previousArrival {
            record("displayArrivalInterval", seconds: arrival - previousArrival)
            let mainCPU = ProcessMetrics.mainThreadCPU()
            if let mainCPU, let previousMainCPU { record("mainCPUInterval", seconds: mainCPU - previousMainCPU) }
            previousMainCPU = mainCPU
        }
        if let previousTimestamp {
            let expected = link.targetTimestamp - link.timestamp
            if expected > 0, link.timestamp - previousTimestamp > expected * 1.5 { missedCadence += 1 }
        }
        previousTimestamp = link.timestamp
        previousArrival = arrival
        callbacks += 1
        let begun = CACurrentMediaTime()
        if let camera = replay(at: progress), let previousCamera {
            admittedDistance += hypot(camera.x - previousCamera.x, camera.y - previousCamera.y)
            self.previousCamera = camera
        }
        record("replayStep", seconds: CACurrentMediaTime() - begun)
        if let count = MapPanProbe.activeMarkers { activeMarkers.append(count) }
        if progress >= 1 { finish(status: "completed") }
    }

    private func replay(at fraction: Double) -> CGPoint? {
        if LaunchOptions.inertiaBenchmark { return step(.zero, factor) }
        guard let zoomRange else { return step(point(at: fraction), factor) }
        let phase = fraction * .pi * 4
        let weight = (1 - cos(phase)) / 2
        let lower = log2(zoomRange.lowerBound), upper = log2(zoomRange.upperBound)
        let zoom = pow(2, lower + (upper - lower) * weight)
        return step(.zero, zoom)
    }

    private func point(at fraction: Double) -> CGPoint {
        let scaled = min(1, max(0, fraction)) * Double(path.count - 1)
        let index = min(path.count - 2, Int(scaled))
        let weight = scaled - Double(index)
        let from = path[index], to = path[index + 1]
        return CGPoint(x: from.x + (to.x - from.x) * weight, y: from.y + (to.y - from.y) * weight)
    }

    private func finish(status: String) {
        guard !finished else { return }
        finished = true
        let cpuEnd = ProcessMetrics.mainThreadCPU()
        let now = CACurrentMediaTime()
        link?.invalidate()
        link = nil
        measuring = false
        MapPanProbe.recorder = nil
        if zoomRange == nil {
            requestedDistance = zip(path, path.dropFirst()).reduce(0) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }
        }
        var report = info
        report["status"] = status
        report["passSeconds"] = duration
        report["measuredWallSeconds"] = measuredStart.map { now - $0 } ?? 0
        if let cpuEnd, let mainCPUStart { report["mainCPUSeconds"] = cpuEnd - mainCPUStart }
        report["displayCallbacks"] = callbacks
        report["missedCadenceIntervals"] = missedCadence
        report["requestedDistancePoints"] = requestedDistance
        report["admittedDistancePoints"] = admittedDistance
        report["path"] = path.map { [$0.x, $0.y] }
        if let zoomRange { report["zoomFactorRange"] = [zoomRange.lowerBound, zoomRange.upperBound] }
        report["metrics"] = samples.mapValues(\.report)
        if ProcessInfo.processInfo.arguments.contains("--benchmark-samples") {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("map-frame-samples.json")
            do {
                let milliseconds = samples.mapValues { $0.values.map { $0 * 1_000 } }
                try JSONEncoder().encode(milliseconds).write(to: file, options: .atomic)
                report["samplesFile"] = file.path
            } catch { report["samplesError"] = error.localizedDescription }
        }
        let counts = activeMarkers.sorted()
        if let maximum = counts.last {
            report["activeMarkers"] = ["samples": counts.count, "p50": counts.percentile(0.5),
                "p95": counts.percentile(0.95), "p99": counts.percentile(0.99), "maximum": maximum]
        }
        report["notes"] = "Display-link intervals are pacing diagnostics, not proof of presented frames or physical 120 fps. Main CPU includes deferred SwiftUI/layout on this thread; rootAssignment excludes deferred work."
        Self.emit("MapPanBenchmark", report)
        completion()
    }

    func cancel() { finish(status: "cancelled") }

    static func emit(_ marker: String, _ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return }
        FileHandle.standardOutput.write(Data("[\(marker)] \(json)\n".utf8))
    }
}
#endif

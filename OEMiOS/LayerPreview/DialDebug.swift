#if DEBUG
import Foundation
import CoreGraphics
import QuartzCore
import os

enum DialDebug {
    static let region = LaunchOptions.dialRegion
    static let fixture = region == nil ? nil : LaunchOptions.value("--dial-fixture=")
    static let resetsCamera = fixture != nil || LaunchOptions.layerExactWebFit
    static let benchmarkSeconds: Double? = LaunchOptions.dialBenchmark == "orbit-pinch-pan"
        ? LaunchOptions.dialBenchmarkSeconds ?? 10 : nil
    static let fixedTime = region == nil ? nil : LaunchOptions.value("--dial-clock-ms=")
        .flatMap(Float.init).flatMap { $0.isFinite && $0 >= 0 ? $0 / 1000 : nil }

    @MainActor
    static func makeMap(region: String) -> MapState {
        let defaults = UserDefaults(suiteName: "com.terraonline.oemios.dial-fixture") ?? .standard
        let map = MapState(defaults: defaults)
        map.selectRegion(region)
        map.currentSubregion = nil
        map.language = "zh-CN"
        map.theme = LaunchOptions.panelTheme ?? "dark"
        return map
    }

    fileprivate static let log = Logger(subsystem: "com.terraonline.oemios", category: "DialParity")

    static func presented(region: String, width: Int, height: Int) {
        log.notice("dial.ready.\(region, privacy: .public) \(width)x\(height)")
    }

    static func failed(_ error: Error) {
        log.error("\(error.localizedDescription, privacy: .public)")
    }
}

@MainActor
final class DialBenchmark {
    private enum Phase { case initial, replay, coldSwitch, warmSwitch, finished }

    private struct Ring {
        private var values: [Double]
        private(set) var count = 0

        init(capacity: Int) { values = Array(repeating: 0, count: capacity) }

        mutating func append(_ value: Double) {
            values[count % values.count] = value
            count += 1
        }

        func summary() -> Summary? {
            let ordered = values.prefix(min(values.count, count)).sorted()
            guard let max = ordered.last else { return nil }
            func percentile(_ p: Double) -> Double {
                ordered[Int(ceil(Double(ordered.count) * p)) - 1]
            }
            return Summary(samples: ordered.count, p50: percentile(0.50), p95: percentile(0.95),
                           p99: percentile(0.99), max: max)
        }
    }

    private struct Summary: Encodable {
        let samples: Int
        let p50, p95, p99, max: Double
    }

    private struct Report: Encodable {
        let region, platform, replay, presentationClock, residentByteSource: String
        let requestedSeconds, targetHz: Double
        let cpuEncodeMs, gpuExecutionMs, presentationIntervalMs: Summary?
        let rawIntervalsOver8_33Ms, missedCadenceDeadlines, unavailableDrawables, skippedInFlight: Int
        let initialReadyMs, coldSwitchMs, warmSwitchMs: Double?
        let warmPreparedCacheHit: Bool
        let peakPhysFootprintBytes: UInt64?
        let peakResidentBufferBytes, peakResidentTextureBytes, drawCallsPerFrame: Int
    }

    private let region, other: String
    private let seconds: Double
    private var phase = Phase.initial
    private var start = 0.0
    private var lastPresent: Double?
    private var targetHz = 60.0
    private var cpu, gpu, intervals: Ring
    private var rawIntervals = 0, deadlines = 0, unavailable = 0, inFlight = 0
    private var peakBuffers = 0, peakTextures = 0, drawCalls = 0
    private var peakFootprint: UInt64?
    private var measuredFootprintAt = 0.0
    private var initialReadyMs, coldSwitchMs: Double?
    private var requestSwitch: ((String) -> Void)?
    private var cycle = -1
    private var contactStage = 0
    var isReplaying: Bool { phase == .replay }

    init(region: String, seconds: Double) {
        self.region = region
        other = region == "Dijiang" ? "Weekraid_1" : "Dijiang"
        self.seconds = seconds
        let capacity = max(128, Int(ceil(seconds * 144)))
        cpu = Ring(capacity: capacity)
        gpu = Ring(capacity: capacity)
        intervals = Ring(capacity: capacity)
    }

    func ready(region: String, latency: Double, cached: Bool, rate: Double, at time: Double,
               switchTo: ((String) -> Void)?) {
        sampleFootprint(at: time)
        switch phase {
        case .initial where region == self.region:
            initialReadyMs = latency * 1000
            targetHz = rate
            start = time
            requestSwitch = switchTo
            phase = .replay
        case .coldSwitch where region == other:
            coldSwitchMs = latency * 1000
            phase = .warmSwitch
            scheduleSwitch(to: self.region)
        case .warmSwitch where region == self.region:
            phase = .finished
            write(warmMilliseconds: latency * 1000, cached: cached)
            requestSwitch = nil
        default: break
        }
    }

    func advance(at time: Double, canvas: DialMetalCanvas, viewport: CGSize) {
        guard phase == .replay else { return }
        let elapsed = time - start
        let cycleLength = 1.25
        let currentCycle = Int(elapsed / cycleLength)
        let t = elapsed.truncatingRemainder(dividingBy: cycleLength)
        let x = viewport.width * 0.5, y = viewport.height * 0.5
        let first = CGPoint(x: x - 60 + 48 * sin(t * 4.5), y: y + 30 * sin(t * 6))
        let second = CGPoint(x: first.x + 99 + 42 * sin((t - 0.45) * 7), y: first.y + 25 * sin(t * 7))
        if currentCycle != cycle || elapsed >= seconds {
            if contactStage == 2 { canvas.endContact(2, at: second) }
            if contactStage > 0 && contactStage < 4 { canvas.endContact(1, at: first) }
            contactStage = 0
            cycle = currentCycle
        }
        if elapsed >= seconds {
            canvas.updatePointer(nil)
            phase = .coldSwitch
            scheduleSwitch(to: other)
            return
        }
        sampleFootprint(at: time)
        if t < 0.23 || t >= 1.10 {
            if contactStage == 3 {
                canvas.endContact(1, at: first)
                contactStage = 4
            }
            let sweep = 0.5 + 0.36 * sin(elapsed * 8)
            canvas.updatePointer(CGPoint(x: viewport.width * sweep, y: y + 35 * cos(elapsed * 9)))
            return
        }
        if contactStage == 0 {
            canvas.updatePointer(nil)
            canvas.beginContact(1, at: first)
            contactStage = 1
        }
        if t >= 0.46 && t < 0.85, contactStage == 1 {
            canvas.beginContact(2, at: second)
            contactStage = 2
        }
        if t >= 0.85 && contactStage == 2 {
            canvas.endContact(2, at: second)
            contactStage = 3
        }
        canvas.moveContact(1, to: first)
        if contactStage == 2 { canvas.moveContact(2, to: second) }
    }

    private func scheduleSwitch(to destination: String) {
        DispatchQueue.main.async { [weak self] in self?.requestSwitch?(destination) }
    }

    private func sampleFootprint(at time: Double) {
        guard time - measuredFootprintAt >= 0.2 else { return }
        measuredFootprintAt = time
        if let footprint = ProcessMetrics.footprint() { peakFootprint = max(peakFootprint ?? 0, footprint) }
    }

    func encoded(seconds: Double, bufferBytes: Int, textureBytes: Int, drawCalls: Int) {
        peakBuffers = max(peakBuffers, bufferBytes)
        peakTextures = max(peakTextures, textureBytes)
        if phase == .replay {
            self.drawCalls = drawCalls
            cpu.append(seconds * 1000)
        }
    }

    func completed(gpuSeconds: Double?) {
        if phase == .replay, let gpuSeconds { gpu.append(gpuSeconds * 1000) }
    }

    func presented(at time: Double) {
        guard phase == .replay else { return }
        if let lastPresent, time > lastPresent {
            let interval = time - lastPresent
            intervals.append(interval * 1000)
            if interval > 0.00833 { rawIntervals += 1 }
            deadlines += max(0, Int((interval * targetHz).rounded()) - 1)
        }
        lastPresent = time
    }

    func unavailableDrawable() {
        if phase == .replay { unavailable += 1 }
    }

    func skippedInFlight() {
        if phase == .replay { inFlight += 1 }
    }

    private func write(warmMilliseconds: Double, cached: Bool) {
        #if targetEnvironment(simulator)
        let platform = "simulator"
        let presentationClock = "First CADisplayLink tick after simulator drawable commit"
        let residentByteSource = "Metal allocated size with uncompressed estimates where unavailable"
        #else
        let platform = "device"
        let presentationClock = "CAMetalDrawable.presentedTime"
        let residentByteSource = "Metal allocated size"
        #endif
        let report = Report(region: region, platform: platform, replay: "orbit-pinch-pan",
                            presentationClock: presentationClock, residentByteSource: residentByteSource,
                            requestedSeconds: seconds, targetHz: targetHz,
                            cpuEncodeMs: cpu.summary(), gpuExecutionMs: gpu.summary(), presentationIntervalMs: intervals.summary(),
                            rawIntervalsOver8_33Ms: rawIntervals, missedCadenceDeadlines: deadlines,
                            unavailableDrawables: unavailable, skippedInFlight: inFlight,
                            initialReadyMs: initialReadyMs, coldSwitchMs: coldSwitchMs, warmSwitchMs: warmMilliseconds,
                            warmPreparedCacheHit: cached, peakPhysFootprintBytes: peakFootprint,
                            peakResidentBufferBytes: peakBuffers, peakResidentTextureBytes: peakTextures,
                            drawCallsPerFrame: drawCalls)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        do {
            let data = try encoder.encode(report)
            let directory = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                                       appropriateFor: nil, create: true)
            try data.write(to: directory.appendingPathComponent("dial-benchmark-\(region).json"), options: .atomic)
            DialDebug.log.notice("dial.benchmark \(String(decoding: data, as: UTF8.self), privacy: .public)")
        } catch {
            DialDebug.failed(error)
        }
    }
}
#endif

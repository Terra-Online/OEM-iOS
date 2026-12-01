#if DEBUG
import UIKit

private struct InteractionCost: Codable, Sendable {
    var count = 0
    var totalMs = 0.0
    var maximumMs = 0.0

    mutating func add(_ seconds: Double) {
        count += 1
        totalMs += seconds * 1_000
        maximumMs = max(maximumMs, seconds * 1_000)
    }
}

private struct InteractionPacket: Codable, Sendable {
    let schema: Int
    let id: String
    let key: String
    let viewport: [Double]
    let selectionCount: Int
    let startClock: Double
    let duration: Double
    let reason: String
    let gestures: [String]
    let droppedRows: Int
    let costs: [String: InteractionCost]
    let rows: [InteractionTrace.Row]
}

private let interactionOutput = DispatchQueue(label: "com.terraonline.oemios.interaction-trace", qos: .utility)

private func emitInteraction<T: Encodable & Sendable>(_ marker: String, _ value: T) {
    interactionOutput.async {
        guard let json = try? JSONEncoder().encode(value) else { return }
        var line = Data("[\(marker)] ".utf8)
        line.append(json)
        line.append(0x0A)
        FileHandle.standardOutput.write(line)
    }
}

/// Real delegate callbacks only: no display link, requested frame rate, camera
/// replay or state publication. Encoding and console writes stay off the UI thread.
@MainActor final class InteractionTrace {
    enum Channel: String, Codable, Sendable {
        case panBegin, pinchBegin, scroll, zoom, panEnd, decelerationEnd
        case zoomEnd, quickBegin, quickEnd, animationEnd, settle, layout
    }

    struct Context: Codable, Sendable {
        let key: String
        let viewport: [Double]
        let selectionCount: Int
    }

    struct Row: Codable, Sendable {
        var t: Double = 0
        let channel: Channel
        // Points are in map coordinates; origin/reference and offsets are in
        // screen points. Reference is the requested SwiftUI root camera, not
        // evidence that SwiftUI has committed its display list.
        let rawCenter: [Double]
        let requestedCenter: [Double]
        let admittedCenter: [Double]
        let biasBefore: [Double]
        let biasAfter: [Double]
        // Bits: raw1, requested2, admitted4. Rest distance is screen points
        // reused from render(), avoiding another reachability search per row.
        let insideHard: Int
        let restDistance: Double
        let camera: [Double]
        let reference: [Double]?
        let offset: [Double]
        let pan: [Double]
        let recognizers: [Int]
        // Flags: dragging1, decelerating2, zooming4, zoomBouncing8,
        // tracking16, applying32, quickZoom64, programmaticZoom128.
        let flags: Int
        // Layer arrays: position.x/y, scale.x/y. Screen arrays are the host's
        // top-left in viewport coordinates, using each tree's bounds origin.
        let hostModel: [Double]
        let hostPresentation: [Double]?
        let worldModel: [Double]
        let worldPresentation: [Double]?
        let screenModel: [Double]
        let screenPresentation: [Double]?
    }

    private struct Ready: Encodable, Sendable {
        let flag = "--trace-map-interaction"
        let maximumRows = 2_048
        let quietMilliseconds = 100
        let cadence = "viewport callbacks; no display link or frame-rate request"
    }

    private let canFinish: () -> Bool
    private let maximumRows = 2_048
    private var context: Context?
    private var id = ""
    private var startClock = 0.0
    private var lastActivity = 0.0
    private var gestures = Set<String>()
    private var rows: [Row] = []
    private var costs: [String: InteractionCost] = [:]
    private var droppedRows = 0
    private var finishRequested = false
    private var quietCheckScheduled = false
    private var epoch = 0
    private(set) var isActive = false

    init(canFinish: @escaping () -> Bool) {
        self.canFinish = canFinish
        emitInteraction("MapInteractionTraceReady", Ready())
    }

    func begin(_ gesture: String, context: Context) {
        if !isActive {
            epoch += 1
            isActive = true
            self.context = context
            id = UUID().uuidString
            startClock = CACurrentMediaTime()
            rows = []
            rows.reserveCapacity(maximumRows)
            costs = [:]
            droppedRows = 0
            gestures = []
            quietCheckScheduled = false
            MapPanProbe.interaction = self
        }
        gestures.insert(gesture)
        finishRequested = false
        lastActivity = CACurrentMediaTime()
    }

    func append(_ sample: Row) {
        guard isActive else { return }
        let now = CACurrentMediaTime()
        lastActivity = now
        guard rows.count < maximumRows else { droppedRows += 1; return }
        var row = sample
        row.t = now - startClock
        rows.append(row)
    }

    func record(_ name: String, seconds: Double) {
        guard isActive else { return }
        costs[name, default: InteractionCost()].add(seconds)
        lastActivity = CACurrentMediaTime()
    }

    func requestFinish() {
        guard isActive else { return }
        finishRequested = true
        scheduleQuietCheck()
    }

    private func scheduleQuietCheck() {
        guard !quietCheckScheduled else { return }
        quietCheckScheduled = true
        let ticket = epoch
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self, self.epoch == ticket else { return }
            self.quietCheckScheduled = false
            guard self.isActive, self.finishRequested else { return }
            guard self.canFinish(), CACurrentMediaTime() - self.lastActivity >= 0.1 else {
                self.scheduleQuietCheck()
                return
            }
            self.finish(reason: "settled")
        }
    }

    func finish(reason: String) {
        guard isActive, let context else { return }
        let packet = InteractionPacket(schema: 1, id: id, key: context.key, viewport: context.viewport,
            selectionCount: context.selectionCount, startClock: startClock,
            duration: CACurrentMediaTime() - startClock, reason: reason,
            gestures: gestures.sorted(), droppedRows: droppedRows, costs: costs, rows: rows)
        isActive = false
        epoch += 1
        quietCheckScheduled = false
        if MapPanProbe.interaction === self { MapPanProbe.interaction = nil }
        rows = []
        emitInteraction("MapInteractionTrace", packet)
    }
}
#endif

import CoreGraphics
import Foundation
import Observation

struct MapCamera: Equatable, Sendable {
    let size: CGSize
    let origin: CGPoint
    let factor: Double

    func project(_ point: CGPoint) -> CGPoint {
        CGPoint(x: origin.x + point.x * factor, y: origin.y + point.y * factor)
    }

    func unproject(_ point: CGPoint) -> CGPoint {
        CGPoint(x: (point.x - origin.x) / factor, y: (point.y - origin.y) / factor)
    }
}

@MainActor protocol MapCameraSink: AnyObject {
    func present(_ camera: MapCamera, region: String)
}

/// Native camera updates drive continuous projection. SwiftUI observes only changes to content
/// selection or layout, rather than fractional camera motion.
@MainActor @Observable final class MapPresentation {
    nonisolated static let unclusteredZoom = 2
    @ObservationIgnored private(set) var camera: MapCamera
    @ObservationIgnored private(set) var region: String
    private(set) var size: CGSize
    private(set) var clusterZoom: Int
    private(set) var tileZoom: Int
    private(set) var siteLabels: Bool
    @ObservationIgnored private var sinks: [Sink] = []
    @ObservationIgnored private var state: State
    @ObservationIgnored private var pending: State?
    @ObservationIgnored private var publicationScheduled = false

    private struct State: Equatable {
        let size: CGSize
        let clusterZoom: Int
        let tileZoom: Int
        let siteLabels: Bool

        init(_ camera: MapCamera) {
            size = camera.size
            let zoom = log2(camera.factor)
            clusterZoom = min(Int(round(zoom)), MapPresentation.unclusteredZoom)
            tileZoom = max(0, Int(floor(zoom)))
            siteLabels = zoom > 0.25
        }
    }

    private final class Sink {
        weak var target: (any MapCameraSink)?
        init(_ target: any MapCameraSink) { self.target = target }
    }

    init(camera: MapCamera = MapCamera(size: .zero, origin: .zero, factor: 1), region: String = "") {
        self.camera = camera
        self.region = region
        let state = State(camera)
        self.state = state
        size = state.size
        clusterZoom = state.clusterZoom
        tileZoom = state.tileZoom
        siteLabels = state.siteLabels
    }

    func present(_ camera: MapCamera, region: String) {
        guard camera != self.camera || region != self.region else { return }
        self.camera = camera
        self.region = region
        // Snapshot registration, so a sink can add/remove views while culling.
        // Removal clears the shared weak box before a pending callback sees it.
        let current = sinks
        var hasDeadSink = false
        for sink in current {
            if let target = sink.target { target.present(camera, region: region) }
            else { hasDeadSink = true }
        }
        if hasDeadSink { sinks.removeAll { $0.target == nil } }
        let next = State(camera)
        guard publicationScheduled || next != state else { return }
        pending = next
        guard !publicationScheduled else { return }
        publicationScheduled = true
        // Scroll callbacks also run inside representable updates and layout.
        // Publish only the latest semantic state outside that graph evaluation.
        DispatchQueue.main.async { [weak self] in
            guard let self, let next = self.pending else { return }
            self.pending = nil
            self.publicationScheduled = false
            guard next != self.state else { return }
            let previous = self.state
            self.state = next
            if next.size != previous.size { self.size = next.size }
            if next.clusterZoom != previous.clusterZoom { self.clusterZoom = next.clusterZoom }
            if next.tileZoom != previous.tileZoom { self.tileZoom = next.tileZoom }
            if next.siteLabels != previous.siteLabels { self.siteLabels = next.siteLabels }
        }
    }

    func add(_ target: any MapCameraSink) {
        sinks.removeAll { $0.target == nil }
        guard !sinks.contains(where: { $0.target === target }) else { return }
        sinks.append(Sink(target))
        target.present(camera, region: region)
    }

    func remove(_ target: any MapCameraSink) {
        for sink in sinks where sink.target === target { sink.target = nil }
        sinks.removeAll { $0.target == nil }
    }
}

import Metal
import SwiftUI
import UIKit

final class MapAnnotation {
    enum Content: Equatable {
        case label(MapLabelArtwork)
        case marker(MarkerArtwork)
        case player
    }

    let id: String
    let point: CGPoint
    let content: Content
    let title: String?
    let members: [String]
    let activate: (() -> Void)?

    init(id: String, point: CGPoint, content: Content, title: String? = nil,
         members: [String] = [], activate: (() -> Void)? = nil) {
        self.id = id
        self.point = point
        self.content = content
        self.title = title
        self.members = members
        self.activate = activate
    }

}

struct MarkerItem: Sendable {
    enum Payload: Sendable {
        case point(Catalog.Point)
        case cluster([String])
    }

    struct Anchor: Sendable {
        let id: String
        let point: CGPoint
        let payload: Payload?
    }

    let anchor: Anchor
    let artwork: MarkerArtwork
    let title: String?

    var id: String { anchor.id }
    var point: CGPoint { anchor.point }
    var hitBounds: CGRect {
        artwork.noFrame ? CGRect(x: -25, y: -30, width: 50, height: 55)
            : CGRect(x: -16, y: -32, width: 32, height: 32)
    }
}

struct MarkerSnapshot: Sendable {
    /// The same geometry can serve several artwork revisions.
    final class Layout: Sendable {
        let spatialIndex: MarkerSpatialIndex
        let idToIndex: [String: Int]
        let memberToIndex: [String: Int]

        init(_ anchors: [MarkerItem.Anchor]) {
            var ids: [String: Int] = [:]
            var members: [String: Int] = [:]
            ids.reserveCapacity(anchors.count)
            for (i, anchor) in anchors.enumerated() {
                ids[anchor.id] = i
                switch anchor.payload {
                case .point(let point): members[point.id] = i
                case .cluster(let cluster):
                    for id in cluster { members[id] = i }
                case nil: break
                }
            }
            spatialIndex = MarkerSpatialIndex(points: anchors.map(\.point))
            idToIndex = ids
            memberToIndex = members
        }

        static let empty = Layout([])
    }

    let revision: UInt64
    let region: String
    let zoom: Int
    let animated: Bool
    let items: [MarkerItem]
    let layout: Layout

    static func empty(region: String, zoom: Int) -> Self {
        Self(revision: 0, region: region, zoom: zoom, animated: false, items: [], layout: .empty)
    }
}

@MainActor protocol MapMarkerTapHost: AnyObject {
    var markerQuickZoom: UIGestureRecognizer? { get }
}

struct MapAnnotations: UIViewRepresentable {
    let labels: [MapAnnotation]
    let markers: MarkerSnapshot
    let player: MapAnnotation?
    let region: String
    let zoom: Int
    let presentation: MapPresentation
    var activeTier: Int? = nil
    var displayedTileRegion: String? = nil
    let onActivate: (MarkerItem.Payload) -> Void

    func makeUIView(context: Context) -> Plane { Plane() }

    func updateUIView(_ view: Plane, context: Context) {
        view.update(labels: labels, markers: markers, player: player, region: region, zoom: zoom,
                    presentation: presentation, activeTier: activeTier, displayedTileRegion: displayedTileRegion, onActivate: onActivate)
    }

    static func dismantleUIView(_ view: Plane, coordinator: ()) { view.dispose() }

    final class Plane: UIView, MapCameraSink, UIGestureRecognizerDelegate {
        private struct Entry {
            let artwork: SIMD4<UInt32>
            let parts: SIMD4<UInt32>
            let fastImage: UInt32
            let fastBounds: CGRect
            let noFrame: Bool
            let offLayer: Bool
            let hasSubIcon: Bool
            let richBounds: CGRect
            var pose: MarkerPose?
            var hovered: Bool

            @MainActor init(_ content: MapAnnotation.Content, atlas: MarkerAtlas, hovered: Bool = false) {
                self.hovered = hovered
                switch content {
                case .label(let label):
                    artwork = SIMD4(atlas.register(.label(label)), 0, 0, 0)
                    parts = .zero
                    pose = nil
                case .player:
                    artwork = SIMD4(atlas.register(.player), 0, 0, 0)
                    parts = .zero
                    pose = nil
                case .marker(let art):
                    let image = atlas.register(.image(art.image, sub: false, contain: art.noFrame))
                    let sub = art.subIcon.map { atlas.register(.image($0, sub: true, contain: true)) } ?? 0
                    let selection = art.subIcon == nil ? 0 : atlas.register(.selection)
                    let hover = art.subIcon == nil ? 0 : atlas.register(.hover)
                    let badge = art.count > 1 ? atlas.register(.count(art.count, noFrame: art.noFrame))
                        : art.tier != 0 ? atlas.register(.tier(art.tier)) : 0
                    artwork = SIMD4(image, sub, selection, badge)
                    parts = SIMD4(art.noFrame ? 0 : atlas.register(.frame),
                                  art.noFrame ? 0 : atlas.register(.border),
                                  art.noFrame ? 0 : atlas.register(.pointer),
                                  (hover << 2) | (art.count > 1 ? 2 : 1))
                    pose = MarkerPose(art, hovered: hovered)
                    noFrame = art.noFrame
                    offLayer = art.offLayer
                    hasSubIcon = art.subIcon != nil
                    fastBounds = art.noFrame ? Self.imageBounds : MarkerAtlas.pinBounds
                    richBounds = Self.bounds(for: art)
                    if art.subIcon != nil || art.highlighted {
                        fastImage = 0
                    } else if art.noFrame {
                        fastImage = image
                    } else {
                        fastImage = atlas.register(art.completed ? .completedMarker(image: art.image, offLayer: art.offLayer)
                                                   : .staticMarker(image: art.image))
                    }
                    return
                }
                fastImage = artwork.x
                fastBounds = .zero
                richBounds = .zero
                noFrame = false
                offLayer = false
                hasSubIcon = false
            }

            private static let imageBounds = CGRect(x: -25, y: -25, width: 50, height: 50)

            static func bounds(for art: MarkerArtwork) -> CGRect {
                art.noFrame ? CGRect(x: -32, y: -39, width: 64, height: 71)
                    : CGRect(x: -32, y: -50, width: art.subIcon == nil ? 64 : 92, height: 69)
            }

            @MainActor private func includingBadge(in atlas: MarkerAtlas, base: CGRect, shift: Float = 0) -> CGRect {
                guard artwork.w != 0 else { return base }
                let info = atlas.slot(artwork.w).info
                guard info.w > 0 else { return base }
                let badge = MarkerBadge.bounds(width: info.x, height: info.y, count: (parts.w & 3) == 2, noFrame: noFrame)
                return base.union(badge.offsetBy(dx: 0, dy: CGFloat(shift) + (noFrame ? 0 : -16))).intersection(richBounds)
            }

            @MainActor func marker(point: CGPoint, opacity: Float, motion: MarkerMotion?, now: CFTimeInterval,
                                   atlas: MarkerAtlas, fast: ((FastMarkerInstance) -> Void)?,
                                   rich: (MarkerInstance) -> Void) {
                guard opacity > 0, let target = pose else { return }
                let activeMotion = motion.flatMap { now < $0.end ? $0 : nil }
                if let fast, activeMotion == nil, !hovered, fastImage != 0, atlas.slot(fastImage).info.w > 0 {
                    let bounds = includingBadge(in: atlas, base: fastBounds)
                    // Completed framed composites already desaturate only the icon,
                    // preserving the yellow disc. Plain frames are neutral gray.
                    let grayscale = !noFrame && target.background > 0 ? 0 : target.grayscale
                    fast(FastMarkerInstance(point: point, bounds: bounds, center: CGPoint(x: 0, y: fastBounds.midY),
                                            image: fastImage, badge: artwork.w, count: (parts.w & 3) == 2, noFrame: noFrame,
                                            opacity: opacity * target.opacity, grayscale: grayscale, imageAlpha: target.imageAlpha))
                    return
                }

                let pose = activeMotion?.sample(target, now: now, noFrame: noFrame) ?? target
                let bounds: CGRect
                if hasSubIcon || pose.ringAlpha > 0 || (!noFrame && pose.arrow > 0) {
                    bounds = richBounds
                } else {
                    let base = noFrame ? fastBounds.offsetBy(dx: 0, dy: CGFloat(pose.shift)) : MarkerAtlas.pinBounds
                    bounds = includingBadge(in: atlas, base: base, shift: pose.shift)
                }
                rich(MarkerInstance(point: point, bounds: bounds, opacity: opacity, artwork: artwork,
                                    parts: parts, pose: pose, offLayer: offLayer, noFrame: noFrame))
            }

            @MainActor func overlayBounds(point: CGPoint, viewport: CGRect, atlas: MarkerAtlas) -> CGRect? {
                let slot = atlas.slot(artwork.x)
                guard slot.info.w > 0 else { return nil }
                let width = CGFloat(slot.info.x), height = CGFloat(slot.info.y)
                let bounds = CGRect(x: -width / 2, y: -height / 2, width: width, height: height)
                return bounds.offsetBy(dx: point.x, dy: point.y).intersects(viewport) ? bounds : nil
            }
        }

        private struct Transition {
            let from: CGPoint
            let to: CGPoint
            let start: CFTimeInterval
            let retiring: Bool
            var end: CFTimeInterval { start + 0.32 }

            func position(_ now: CFTimeInterval) -> CGPoint {
                guard now < end else { return to }
                let t = CGFloat(MarkerMotion.Curve.presto.value((now - start) / 0.32))
                return CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t)
            }

            func opacity(_ now: CFTimeInterval) -> Float {
                retiring ? 1 - MarkerMotion.Curve.presto.value((now - start) / 0.32)
                    : MarkerMotion.Curve.presto.value((now - start) / 0.16)
            }
        }

        private struct RetiringEntry {
            let item: MarkerItem
            let transition: Transition
            var entry: Entry?
            let motion: MarkerMotion?
        }

        private typealias Overlay = (annotation: MapAnnotation, entry: Entry)

        private final class DisplayTarget: NSObject {
            weak var plane: Plane?
            init(_ plane: Plane) { self.plane = plane }
            @objc func tick() { plane?.tick() }
        }

        private final class AccessibleMarker: UIAccessibilityElement {
            var activate: (() -> Void)?
            override func accessibilityActivate() -> Bool {
                guard let activate else { return false }
                activate()
                return true
            }
        }

        private weak var presentation: MapPresentation?
        private var region: String?
        private var selectedRegion: String?
        private var activeTier: Int?
        private var regionRevision = 0
        private var waitsForRegionFrame = false
        private var labelStyle: MapLabelArtwork.Style?
        private var camera: MapCamera?
        private var markers = MarkerSnapshot.empty(region: "", zoom: 0)
        private var entries: [Entry?] = []
        private var labels: [Overlay] = []
        private var player: Overlay?
        private var onActivate: ((MarkerItem.Payload) -> Void)?
        private var legacyActions: [String: () -> Void] = [:]
        private var legacyRevision = UInt64.max
        private var transitions: [Int: Transition] = [:]
        private var motions: [Int: MarkerMotion] = [:]
        private var retiring: [RetiringEntry] = []
        private var motionEnd: CFTimeInterval = 0
        private var travel: CGFloat = 0
        private var cullMargin: CGFloat = 64
        private var overlaySlots: [UInt32] = []
        private var link: CADisplayLink?
        private var atlas: MarkerAtlas?
        private var accessible: [String: AccessibleMarker] = [:]
        private var disposed = false
        private var frameNeeded = true
        private var retryOnDisplay = false
        private var canRetryDrawable = true
        private var fallback = false
        private let surface = CAMetalLayer()
        private lazy var tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        private weak var quickZoom: UIGestureRecognizer?
        private lazy var hover = UIHoverGestureRecognizer(target: self, action: #selector(hovered(_:)))
        private weak var hoverOwner: UIView?
        private var hoverPoint: CGPoint?
        private var hoverIndex: Int?
        private var renderer: MarkerRenderer?

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            isOpaque = false
            isAccessibilityElement = false
            tap.cancelsTouchesInView = false
            tap.delegate = self
            addGestureRecognizer(tap)
            NotificationCenter.default.addObserver(self, selector: #selector(render), name: UIApplication.didBecomeActiveNotification, object: nil)
            NotificationCenter.default.addObserver(self, selector: #selector(trimLabelBitmaps),
                                                   name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
            if let device = MTLCreateSystemDefaultDevice() {
                do {
                    let renderer = try MarkerRenderer(device: device)
                    self.renderer = renderer
                    renderer.ready = { [weak self] in self?.rendererReady() }
                    renderer.drawableUnavailable = { [weak self] in
                        guard let self, self.canRetryDrawable else { return }
                        self.retryOnDisplay = true
                        self.updateLink(now: CACurrentMediaTime())
                    }
                    surface.device = device
                    surface.pixelFormat = .bgra8Unorm
                    surface.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
                    surface.isOpaque = false
                    surface.presentsWithTransaction = false
                    surface.maximumDrawableCount = 3
                    layer.addSublayer(surface)
                } catch {
                    NSLog("Map marker renderer unavailable: %@", String(describing: error))
                    fallback = true
                    contentMode = .redraw
                }
            } else {
                fallback = true
                contentMode = .redraw
            }
        }

        required init?(coder: NSCoder) { fatalError("Map annotations are created programmatically") }

        // The standalone annotation harness also supplies custom marker IDs and actions.
        func update(items: [MapAnnotation], region: String, zoom: Int, presentation: MapPresentation, animated: Bool) {
            legacyRevision -= 1
            var labels: [MapAnnotation] = []
            var player: MapAnnotation?
            var markers: [MarkerItem] = []
            var actions: [String: () -> Void] = [:]
            for item in items {
                switch item.content {
                case .label: labels.append(item)
                case .player: player = item
                case .marker(let art):
                    let payload: MarkerItem.Payload? = item.members.isEmpty ? nil : .cluster(item.members)
                    markers.append(MarkerItem(anchor: .init(id: item.id, point: item.point, payload: payload),
                                              artwork: art, title: item.title))
                    actions[item.id] = item.activate
                }
            }
            let snapshot = MarkerSnapshot(revision: legacyRevision, region: region, zoom: zoom, animated: animated,
                                          items: markers, layout: .init(markers.map(\.anchor)))
            update(labels: labels, markers: snapshot, player: player, region: region, zoom: zoom,
                   presentation: presentation, onActivate: { _ in })
            legacyActions = actions
        }

        func update(labels: [MapAnnotation], markers: MarkerSnapshot, player: MapAnnotation?, region: String,
                    zoom: Int, presentation: MapPresentation, activeTier: Int? = nil, displayedTileRegion: String? = nil,
                    onActivate: @escaping (MarkerItem.Payload) -> Void) {
            guard !disposed else { return }
            selectedRegion = region
            if let displayedTileRegion, displayedTileRegion != region {
                if displayedTileRegion != self.region {
                    camera = nil
                    surface.isHidden = true
                    if fallback { setNeedsDisplay() }
                }
                updateHover(nil)
                return
            }
            #if DEBUG
            let started = MapPanProbe.isActive ? CACurrentMediaTime() : 0
            defer { if started > 0 { MapPanProbe.record("markers.layout", seconds: CACurrentMediaTime() - started) } }
            #endif
            let sameRegion = self.region == region
            let nextStyle = labels.first.flatMap { item -> MapLabelArtwork.Style? in
                if case .label(let label) = item.content { return label.style }
                return nil
            }
            let restyling = nextStyle != nil && labelStyle != nil && nextStyle != labelStyle
            if atlas == nil {
                atlas = MarkerAtlas(device: renderer?.device, queue: renderer?.queue) { [weak self] in self?.atlasChanged() }
            }
            let tierChanged = self.activeTier != activeTier
            self.activeTier = activeTier
            if !sameRegion || restyling || tierChanged {
                entries.removeAll()
                accessible.removeAll()
                if !sameRegion || restyling { labelStyle = nil }
                for i in retiring.indices { retiring[i].entry = nil }
                if tierChanged { motions.removeAll() }
            }
            if let nextStyle { labelStyle = nextStyle }
            if !sameRegion, let atlas, atlas.needsReclamation { reclaimAtlas(atlas) }
            if !sameRegion {
                regionRevision += 1
                waitsForRegionFrame = !fallback
                setMarkerOpacity(fallback ? 1 : 0)
            }
            self.region = region
            self.onActivate = onActivate
            legacyActions.removeAll()
            guard let atlas else { return }

            let now = CACurrentMediaTime()
            let next = markers.region == region ? markers : .empty(region: region, zoom: zoom)
            if !sameRegion || next.revision != self.markers.revision {
                let camera = presentation.region == region ? presentation.camera : nil
                replaceMarkers(with: next, camera: camera, now: now,
                               animate: sameRegion && !UIAccessibility.isReduceMotionEnabled && !restyling && !tierChanged)
            }

            if !sameRegion || restyling || !self.labels.elementsEqual(labels, by: { Self.matches($0.annotation, $1) }) {
                self.labels = labels.map { ($0, Entry($0.content, atlas: atlas)) }
            }
            if let player {
                let entry = sameRegion && !restyling ? self.player?.entry : nil
                self.player = (player, entry ?? Entry(player.content, atlas: atlas))
            } else { self.player = nil }
            overlaySlots = self.labels.map { $0.entry.artwork.x }
            if let player = self.player { overlaySlots.append(player.entry.artwork.x) }
            updateCullMargin()

            renderer?.prepare(capacity: markers.items.count + retiring.count + self.labels.count + (player == nil ? 0 : 1))
            atlas.flush()
            if self.presentation !== presentation {
                self.presentation?.remove(self)
                self.presentation = presentation
                presentation.add(self)
            } else { present(presentation.camera, region: presentation.region) }
            updateLink(now: now)
        }

        private static func matches(_ a: MapAnnotation, _ b: MapAnnotation) -> Bool {
            a.id == b.id && a.point == b.point && a.content == b.content
        }

        private func replaceMarkers(with next: MarkerSnapshot, camera: MapCamera?, now: CFTimeInterval, animate: Bool) {
            let old = markers
            let sameLayout = old.layout === next.layout
            let hoverID = hoverIndex.map { old.items[$0].id }
            let nextHover = animate ? hoverID.flatMap { next.layout.idToIndex[$0] } : nil
            var nextTransitions: [Int: Transition] = [:]
            var nextMotions: [Int: MarkerMotion] = [:]
            var nextRetiring: [RetiringEntry] = []
            var nextEntries = [Entry?](repeating: nil, count: next.items.count)
            if animate, let camera {
                let area = Self.viewport(camera)
                let animateClusters = !sameLayout && (next.animated || old.zoom != next.zoom)
                let visible = area.insetBy(dx: -64 / camera.factor, dy: -64 / camera.factor)
                if animateClusters {
                    // Leave room for follow-through during the 320 ms transition.
                    let margin = max(area.width, area.height) * 0.125 + 96 / camera.factor
                    let rect = area.insetBy(dx: -margin, dy: -margin)
                    let oldRect = rect.insetBy(dx: -travel, dy: -travel)
                    next.layout.spatialIndex.visit(in: rect) { i in
                        guard rect.contains(next.items[i].point) else { return }
                        let item = next.items[i]
                        if let previous = old.layout.idToIndex[item.id], old.items[previous].point == item.point {
                            return
                        }
                        if let from = Self.centroid(item, in: old, position: { position($0, at: now) }) {
                            nextTransitions[i] = Transition(from: from, to: item.point, start: now, retiring: false)
                        }
                    }
                    old.layout.spatialIndex.visit(in: oldRect) { i in
                        let from = position(i, at: now)
                        guard rect.contains(from) else { return }
                        let item = old.items[i]
                        guard next.layout.idToIndex[item.id] == nil,
                              let to = Self.centroid(item, in: next, position: { next.items[$0].point }) else { return }
                        let transition = Transition(from: from, to: to, start: now, retiring: true)
                        let entry = entries.indices.contains(i) ? entries[i] : nil
                        nextRetiring.append(RetiringEntry(item: item, transition: transition, entry: entry, motion: motions[i]))
                    }
                }

                for (i, transition) in transitions where transition.end > now {
                    let item = old.items[i]
                    guard let j = next.layout.idToIndex[item.id], nextTransitions[j] == nil,
                          next.items[j].point == item.point else { continue }
                    nextTransitions[j] = transition
                }
                nextRetiring.append(contentsOf: retiring.filter {
                    $0.transition.end > now && next.layout.idToIndex[$0.item.id] == nil
                })

                func updateAppearance(_ i: Int) {
                    let item = next.items[i]
                    guard let j = old.layout.idToIndex[item.id] else { return }
                    let oldArt = old.items[j].artwork.styled(activeTier: activeTier)
                    let art = item.artwork.styled(activeTier: activeTier)
                    let oldEntry = entries.indices.contains(j) ? entries[j] : nil
                    if oldArt == art, let oldEntry { nextEntries[i] = oldEntry }
                    guard oldArt.noFrame == art.noFrame else { return }
                    if oldArt != art {
                        let previous = oldEntry?.pose ?? MarkerPose(oldArt, hovered: j == hoverIndex)
                        let from = motions[j]?.sample(previous, now: now, noFrame: oldArt.noFrame) ?? previous
                        nextMotions[i] = MarkerMotion(from: from, to: MarkerPose(art, hovered: i == nextHover),
                                                     start: now, noFrame: art.noFrame)
                    } else if let motion = motions[j], motion.end > now {
                        nextMotions[i] = motion
                    }
                }
                if !animateClusters {
                    next.layout.spatialIndex.visit(in: visible) { i in
                        if visible.contains(next.items[i].point) { updateAppearance(i) }
                    }
                }
                for (i, motion) in motions where motion.end > now {
                    if let j = next.layout.idToIndex[old.items[i].id],
                       animateClusters || !visible.contains(next.items[j].point) {
                        updateAppearance(j)
                    }
                }
                // Keep the hover pose even if this marker was outside the appearance query.
                if let nextHover, let hoverIndex, entries.indices.contains(hoverIndex),
                   next.items[nextHover].artwork == old.items[hoverIndex].artwork {
                    nextEntries[nextHover] = entries[hoverIndex]
                }
            }

            markers = next
            entries = nextEntries
            hoverIndex = nextHover
            motions = nextMotions
            transitions = nextTransitions
            retiring = nextRetiring
            travel = 0
            motionEnd = 0
            for motion in motions.values { motionEnd = max(motionEnd, motion.end) }
            for transition in transitions.values {
                travel = max(travel, abs(transition.from.x - transition.to.x), abs(transition.from.y - transition.to.y))
                motionEnd = max(motionEnd, transition.end)
            }
            for entry in retiring { motionEnd = max(motionEnd, entry.transition.end) }
        }

        private static func centroid(_ item: MarkerItem, in snapshot: MarkerSnapshot,
                                     position: (Int) -> CGPoint) -> CGPoint? {
            let layout = snapshot.layout
            switch item.anchor.payload {
            case .point(let point):
                return (layout.idToIndex[item.id] ?? layout.memberToIndex[point.id]).map(position)
            case .cluster(let members):
                var x: CGFloat = 0, y: CGFloat = 0, count: CGFloat = 0
                for member in members {
                    guard let i = layout.memberToIndex[member] ?? layout.idToIndex[member] else { continue }
                    let point = position(i)
                    x += point.x; y += point.y; count += 1
                }
                return count == 0 ? nil : CGPoint(x: x / count, y: y / count)
            case nil:
                return (layout.idToIndex[item.id] ?? layout.memberToIndex[item.id]).map(position)
            }
        }

        private static func viewport(_ camera: MapCamera) -> CGRect {
            CGRect(origin: camera.unproject(.zero),
                   size: CGSize(width: camera.size.width / camera.factor, height: camera.size.height / camera.factor))
        }

        private func position(_ i: Int, at now: CFTimeInterval) -> CGPoint {
            transitions[i]?.position(now) ?? markers.items[i].point
        }

        private func entry(at i: Int, atlas: MarkerAtlas) -> Entry {
            if entries.isEmpty { entries = [Entry?](repeating: nil, count: markers.items.count) }
            if let entry = entries[i] { return entry }
            let entry = Entry(.marker(markers.items[i].artwork.styled(activeTier: activeTier)), atlas: atlas, hovered: hoverIndex == i)
            entries[i] = entry
            return entry
        }

        private func updateCullMargin() {
            guard let atlas else { return }
            cullMargin = 64
            for slot in overlaySlots {
                let info = atlas.slot(slot).info
                cullMargin = max(cullMargin, CGFloat(max(info.x, info.y)) / 2)
            }
        }

        @objc private func trimLabelBitmaps() { MapLabelArtwork.discardBitmaps() }

        private func atlasChanged() {
            updateCullMargin()
            render()
        }

        private func reclaimAtlas(_ old: MarkerAtlas) {
            guard let renderer, let fence = renderer.queue.makeCommandBuffer() else { return }
            // Earlier draws and atlas uploads retain their own Metal resources.
            // Rebuild only after the GPU has consumed them.
            fence.addCompletedHandler { [weak self, weak old] _ in
                Task { @MainActor in
                    guard let self, let old, !self.disposed, self.atlas === old, let renderer = self.renderer else { return }
                    self.replaceAtlas(device: renderer.device, queue: renderer.queue)
                    self.render()
                }
            }
            fence.commit()
        }

        private func replaceAtlas(device: MTLDevice?, queue: MTLCommandQueue?) {
            atlas?.dispose()
            let atlas = MarkerAtlas(device: device, queue: queue) { [weak self] in self?.atlasChanged() }
            self.atlas = atlas
            entries.removeAll()
            for i in retiring.indices { retiring[i].entry = nil }
            labels = labels.map { ($0.annotation, Entry($0.annotation.content, atlas: atlas)) }
            if let player { self.player = (player.annotation, Entry(player.annotation.content, atlas: atlas)) }
            overlaySlots = labels.map { $0.entry.artwork.x }
            if let player { overlaySlots.append(player.entry.artwork.x) }
            updateCullMargin()
            atlas.flush()
        }

        private func rendererReady() {
            if let error = renderer?.compilationError {
                NSLog("Map marker renderer unavailable: %@", String(describing: error))
                renderer = nil
                surface.removeFromSuperlayer()
                fallback = true
                waitsForRegionFrame = false
                setMarkerOpacity(1)
                contentMode = .redraw
                if atlas != nil { replaceAtlas(device: nil, queue: nil) }
            }
            render()
        }

        func fadeAnnotations(in region: String, progress: Float) {
            guard self.region == region, !waitsForRegionFrame else { return }
            setMarkerOpacity(1 - progress)
        }

        private func setMarkerOpacity(_ opacity: Float) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            (fallback ? layer : surface).opacity = opacity
            CATransaction.commit()
        }

        func present(_ camera: MapCamera, region: String) {
            // The departing surface remains frozen until the tile host hands off.
            guard self.region == region, selectedRegion == region else { return }
            self.camera = camera
            surface.isHidden = false
            if let hoverPoint { updateHover(hit(hoverPoint)) }
            render()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            let scale = min(traitCollection.displayScale, MarkerAtlas.scale)
            let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
            let changed = surface.frame != bounds || surface.drawableSize != size
            if changed {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                surface.frame = bounds
                surface.contentsScale = scale
                surface.drawableSize = size
                CATransaction.commit()
            }
            if changed || frameNeeded { drawFrame() }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil {
                var ancestor = superview
                while let view = ancestor {
                    if let host = view as? MapMarkerTapHost, let quick = host.markerQuickZoom {
                        if quickZoom !== quick { tap.require(toFail: quick); quickZoom = quick }
                        if hoverOwner !== view { view.addGestureRecognizer(hover); hoverOwner = view }
                        break
                    }
                    ancestor = view.superview
                }
                render()
                setNeedsLayout()
            } else {
                hoverOwner?.removeGestureRecognizer(hover)
                hoverOwner = nil
                hoverPoint = nil
                updateHover(nil)
            }
            updateLink(now: CACurrentMediaTime())
        }

        private func updateLink(now: CFTimeInterval) {
            guard (now < motionEnd || retryOnDisplay), window != nil, !disposed else {
                link?.invalidate(); link = nil
                return
            }
            guard link == nil else { return }
            let link = CADisplayLink(target: DisplayTarget(self), selector: #selector(DisplayTarget.tick))
            let fps = Float(window?.windowScene?.screen.maximumFramesPerSecond ?? 60)
            link.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, fps), maximum: fps, preferred: fps)
            link.add(to: .main, forMode: .common)
            self.link = link
        }

        private func tick() {
            let now = CACurrentMediaTime()
            let retryingStaticFrame = retryOnDisplay && now >= motionEnd
            retryOnDisplay = false
            if now >= motionEnd {
                retiring.removeAll(keepingCapacity: true)
                transitions.removeAll(keepingCapacity: true)
                motions.removeAll(keepingCapacity: true)
                motionEnd = 0
                travel = 0
                updateLink(now: now)
            }
            render()
            // If a static frame still has no drawable, wait for new content or reactivation.
            if retryingStaticFrame { canRetryDrawable = false }
        }

        @objc private func render() {
            canRetryDrawable = true
            guard !disposed, camera != nil, atlas != nil else { return }
            if fallback { setNeedsDisplay(); return }
            frameNeeded = true
            // Begin obtaining the drawable during camera delivery, while UIKit lays out the HUD.
            // Only resize needs to wait for layoutSubviews to update the Metal surface.
            if window != nil, bounds.size == camera?.size, surface.frame == bounds, !bounds.isEmpty {
                drawFrame()
            } else { setNeedsLayout() }
        }

        private func drawFrame() {
            guard !disposed, let camera, atlas != nil, !fallback else { return }
            guard let renderer, window != nil, bounds.size == camera.size, bounds.width > 0, bounds.height > 0,
                  surface.drawableSize.width > 0, surface.drawableSize.height > 0 else {
                frameNeeded = true
                return
            }
            frameNeeded = false
            if retryOnDisplay {
                retryOnDisplay = false
                updateLink(now: CACurrentMediaTime())
            }
            // Drawable availability can lag the camera. Sample current geometry once it arrives.
            renderer.requestDrawable(from: surface) { [weak self] drawable in
                guard let self, !self.disposed, self.window != nil, let camera = self.camera,
                      self.bounds.size == camera.size, let atlas = self.atlas else { return }
                guard drawable.texture.width == Int(self.surface.drawableSize.width),
                      drawable.texture.height == Int(self.surface.drawableSize.height) else {
                    self.render()
                    return
                }
                let revision = self.regionRevision
                let reveal: (@MainActor @Sendable () -> Void)?
                if self.waitsForRegionFrame {
                    reveal = { [weak self] in
                        guard let self, self.regionRevision == revision, self.waitsForRegionFrame else { return }
                        self.waitsForRegionFrame = false
                        self.setMarkerOpacity(1)
                    }
                } else {
                    reveal = nil
                }
                renderer.draw(drawable: drawable, size: camera.size, atlas: atlas, onRendered: reveal) { buffer in
                    self.visit(camera: camera, atlas: atlas, fast: { buffer.append($0) }, rich: { buffer.append($0) })
                }
            }
        }

        private func visit(camera: MapCamera, atlas: MarkerAtlas, fast: ((FastMarkerInstance) -> Void)? = nil,
                           rich: (MarkerInstance) -> Void) {
            #if DEBUG
            let started = MapPanProbe.isActive ? CACurrentMediaTime() : 0
            var active = 0
            defer {
                if started > 0 { MapPanProbe.record("markers.cull", seconds: CACurrentMediaTime() - started) }
                MapPanProbe.activeMarkers = active
            }
            #endif
            atlas.beginLabelRequests()
            defer { atlas.flush() }
            let now = CACurrentMediaTime()
            let margin = cullMargin / camera.factor + travel
            let viewport = Self.viewport(camera)
            let screen = CGRect(origin: .zero, size: camera.size)
            let width = camera.size.width, height = camera.size.height
            let items = markers.items
            if entries.isEmpty, !items.isEmpty { entries = [Entry?](repeating: nil, count: items.count) }
            let hasTransitions = !transitions.isEmpty
            let hasMotions = !motions.isEmpty

            func isVisible(_ point: CGPoint, bounds: CGRect) -> Bool {
                let x = point.x + bounds.origin.x
                let y = point.y + bounds.origin.y
                return x < width && y < height && x + bounds.size.width > 0 && y + bounds.size.height > 0
            }

            var edgeLabels: [(slot: UInt32, distance: CGFloat)] = []
            func drawOverlay(_ overlay: Overlay) {
                let point = camera.project(overlay.annotation.point)
                if case .label(let label) = overlay.annotation.content, atlas.slot(overlay.entry.artwork.x).info.w == 0 {
                    // Width is fixed by MapPlaceLabel. The atlas page bounds any drawable height.
                    let halfWidth = ceil(label.textWidth / 2 + MapLabelArtwork.padding)
                    let possible = screen.insetBy(dx: -halfWidth, dy: -MarkerAtlas.maximumLabelHeight / 2)
                    guard possible.contains(point) else { return }
                    // A tall label can reach the viewport even while its anchor is outside.
                    let distance = max(-point.y, point.y - height)
                    if distance <= 0 {
                        atlas.requestLabel(overlay.entry.artwork.x)
                    } else {
                        edgeLabels.append((overlay.entry.artwork.x, distance))
                    }
                    return
                }
                guard let bounds = overlay.entry.overlayBounds(point: point, viewport: screen, atlas: atlas) else { return }
                if let fast {
                    fast(FastMarkerInstance(point: point, bounds: bounds, image: overlay.entry.artwork.x))
                } else {
                    rich(MarkerInstance(point: point, bounds: bounds, opacity: 1, artwork: overlay.entry.artwork))
                }
            }

            for label in labels { drawOverlay(label) }
            edgeLabels.sort { $0.distance < $1.distance }
            for label in edgeLabels { atlas.requestLabel(label.slot) }
            markers.layout.spatialIndex.visit(in: viewport.insetBy(dx: -margin, dy: -margin)) { i in
                let transition = hasTransitions ? transitions[i] : nil
                let point = camera.project(transition?.position(now) ?? items[i].point)
                let cached = entries[i]
                guard isVisible(point, bounds: cached?.richBounds ?? Entry.bounds(for: items[i].artwork)) else { return }
                let entry = cached ?? entry(at: i, atlas: atlas)
                entry.marker(point: point, opacity: transition?.opacity(now) ?? 1, motion: hasMotions ? motions[i] : nil,
                             now: now, atlas: atlas, fast: fast, rich: rich)
                #if DEBUG
                active += 1
                #endif
            }
            for i in retiring.indices {
                let transition = retiring[i].transition
                guard now < transition.end else { continue }
                let point = camera.project(transition.position(now))
                let art = retiring[i].item.artwork.styled(activeTier: activeTier)
                let bounds = Entry.bounds(for: art)
                guard isVisible(point, bounds: bounds) else { continue }
                let entry = retiring[i].entry ?? Entry(.marker(art), atlas: atlas)
                retiring[i].entry = entry
                entry.marker(point: point, opacity: transition.opacity(now), motion: retiring[i].motion,
                             now: now, atlas: atlas, fast: fast, rich: rich)
            }
            if let player { drawOverlay(player) }
        }

        private func hit(_ point: CGPoint) -> Int? {
            guard !disposed, selectedRegion == region, presentation?.region == region, let camera else { return nil }
            let now = CACurrentMediaTime()
            let origin = camera.unproject(point)
            let margin = 32 / camera.factor + travel
            let area = CGRect(x: origin.x - margin, y: origin.y - margin, width: margin * 2, height: margin * 2)
            return markers.layout.spatialIndex.last(in: area) { i in
                let anchor = camera.project(position(i, at: now))
                return markers.items[i].hitBounds.contains(CGPoint(x: point.x - anchor.x, y: point.y - anchor.y))
            }
        }

        func marker(at point: CGPoint) -> String? { hit(point).map { markers.items[$0].id } }

        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            guard isUserInteractionEnabled, !isHidden, alpha > 0.01, bounds.contains(point), hit(point) != nil else { return nil }
            return self
        }

        @objc private func tapped(_ tap: UITapGestureRecognizer) {
            if let i = hit(tap.location(in: self)) { activate(markers.items[i].id) }
        }

        private func activate(_ id: String) {
            guard selectedRegion == region, presentation?.region == region else { return }
            if let action = legacyActions[id] { action(); return }
            if let i = markers.layout.idToIndex[id], let payload = markers.items[i].anchor.payload { onActivate?(payload) }
        }

        @objc private func hovered(_ gesture: UIHoverGestureRecognizer) {
            switch gesture.state {
            case .began, .changed: hoverPoint = gesture.location(in: self)
            default: hoverPoint = nil
            }
            updateHover(hoverPoint.flatMap(hit))
            render()
        }

        private func updateHover(_ index: Int?) {
            guard index != hoverIndex, let atlas else { return }
            let now = CACurrentMediaTime()
            func retarget(_ i: Int?, hovered: Bool) {
                guard let i else { return }
                let art = markers.items[i].artwork.styled(activeTier: activeTier)
                var entry = entry(at: i, atlas: atlas)
                let previous = entry.pose!
                let target = MarkerPose(art, hovered: hovered)
                let from = motions[i]?.sample(previous, now: now, noFrame: art.noFrame) ?? previous
                let motion = UIAccessibility.isReduceMotionEnabled ? nil
                    : MarkerMotion(from: from, to: target, start: now, noFrame: art.noFrame)
                entry.pose = target
                entry.hovered = hovered
                entries[i] = entry
                motions[i] = motion
                if let motion { motionEnd = max(motionEnd, motion.end) }
            }
            retarget(hoverIndex, hovered: false)
            retarget(index, hovered: true)
            hoverIndex = index
            atlas.flush()
            updateLink(now: now)
        }

        override var accessibilityElements: [Any]? {
            get {
                guard UIAccessibility.isVoiceOverRunning, selectedRegion == region, presentation?.region == region, let camera, !disposed else { return nil }
                let now = CACurrentMediaTime()
                let viewport = CGRect(origin: .zero, size: camera.size)
                let area = Self.viewport(camera)
                let margin = 32 / camera.factor + travel
                var result: [AccessibleMarker] = []
                var next: [String: AccessibleMarker] = [:]
                markers.layout.spatialIndex.visit(in: area.insetBy(dx: -margin, dy: -margin)) { i in
                    guard result.count < 64 else { return }
                    let item = markers.items[i]
                    let point = camera.project(position(i, at: now))
                    let frame = item.hitBounds.offsetBy(dx: point.x, dy: point.y).intersection(viewport)
                    guard !frame.isEmpty else { return }
                    let element = accessible[item.id] ?? AccessibleMarker(accessibilityContainer: self)
                    element.accessibilityTraits = .button
                    element.accessibilityLabel = item.title
                    element.accessibilityFrameInContainerSpace = frame
                    let id = item.id
                    element.activate = { [weak self] in self?.activate(id) }
                    next[item.id] = element
                    result.append(element)
                }
                accessible = next
                return result
            }
            set {}
        }

        override func draw(_ rect: CGRect) {
            guard fallback, let atlas, let camera, let context = UIGraphicsGetCurrentContext() else { return }
            #if DEBUG
            let started = MapPanProbe.isActive ? CACurrentMediaTime() : 0
            defer { if started > 0 { MapPanProbe.record("markers.draw", seconds: CACurrentMediaTime() - started) } }
            #endif
            visit(camera: camera, atlas: atlas) { instance in
                MarkerBitmapFallback.draw(instance, atlas: atlas, context: context)
            }
        }

        func dispose() {
            disposed = true
            presentation?.remove(self)
            presentation = nil
            camera = nil
            link?.invalidate()
            link = nil
            hoverOwner?.removeGestureRecognizer(hover)
            hoverOwner = nil
            atlas?.dispose()
            atlas = nil
            entries.removeAll()
            labels.removeAll()
            player = nil
            retiring.removeAll()
            transitions.removeAll()
            motions.removeAll()
            accessible.removeAll()
            legacyActions.removeAll()
            onActivate = nil
            markers = .empty(region: "", zoom: 0)
            surface.removeFromSuperlayer()
            renderer = nil
            #if DEBUG
            MapPanProbe.activeMarkers = 0
            #endif
        }
    }
}

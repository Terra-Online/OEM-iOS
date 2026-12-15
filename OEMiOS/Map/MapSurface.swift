import Metal
import SwiftUI

struct MapSurface: View {
    @Environment(MapState.self) private var map
    @Binding var scale: CGFloat
    let recenterToken: Int
    @State private var overdragged = false

    var body: some View {
        ZStack {
            // The pattern is screen-fixed, including during UIKit's zoom spring.
            // Keeping it outside the zooming view avoids inverse-scale jumps.
            MapBackground(overdragged: overdragged)
            MapViewport(scale: $scale, overdragged: $overdragged, recenterToken: recenterToken, cameraRevision: map.cameraRevision) { presentation in
                MapContent(presentation: presentation)
            }
            .contentShape(Rectangle())
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            OEMResources.cache.removeAllObjects()
            MapCoverage.trimCache(keepingRegion: map.region, source: map.tileSource, layer: map.layer)
        }
    }
}

private struct MapContent: View {
    private struct Expansion {
        let region: String
        let zoom: Int
        var ids: Set<String>
    }

    @Environment(MapState.self) private var map
    @Environment(\.colorScheme) private var scheme
    @State private var expansion: Expansion?
    @State private var markerLayout = MarkerLayoutStore()
    let presentation: MapPresentation

    var body: some View {
        let size = presentation.size
        let region = map.region
        let zoom = presentation.clusterZoom
        let expanded = expansion.flatMap { $0.region == region && $0.zoom == zoom ? $0.ids : nil } ?? []
        let request = MarkerLayoutStore.Request(map: map, zoom: zoom, expanded: expanded)
        let snapshot = markerLayout.snapshot(for: request)
        let displayedTileRegion = presentation.displayedTileRegion
        let tier = Int(map.layer.dropFirst(2)) ?? 0
        ZStack(alignment: .topLeading) {
            MapTiles(presentation: presentation)
                .allowsHitTesting(false)
            MapOverlayGeometry(presentation: presentation)
                .allowsHitTesting(false)
            MapAnnotations(labels: labels, markers: snapshot, player: player,
                           region: region, zoom: zoom, presentation: presentation,
                           activeTier: map.layer.hasPrefix("_b") ? -tier : tier,
                           displayedTileRegion: displayedTileRegion) { payload in
                guard map.region == region else { return }
                switch payload {
                case .point(let point):
                    map.clickMarker(point)
                case .cluster(let ids):
                    if expansion?.region == region, expansion?.zoom == zoom {
                        expansion?.ids.formUnion(ids)
                    } else {
                        expansion = Expansion(region: region, zoom: zoom, ids: Set(ids))
                    }
                }
            }
        }
        .frame(width: size.width, height: size.height)
        .clipped()
        .contentShape(Rectangle())
        .onAppear { markerLayout.request(request, displaying: snapshot.revision, map: map) }
        .onChange(of: request) { _, request in markerLayout.request(request, displaying: snapshot.revision, map: map) }
        .onChange(of: zoom) { _, _ in if expansion != nil { expansion = nil } }
        .onChange(of: region) { _, _ in if expansion != nil { expansion = nil } }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            markerLayout.releaseMemory(map: map)
        }
        .onDisappear { markerLayout.cancel() }
    }

    private var labels: [MapAnnotation] {
        guard map.labelsEnabled, let region = MapOverlayData.regions[map.region] else { return [] }
        return region.labels.compactMap { label in
            let flat = map.messages.region[label.region + ".sub.name"] != nil
            guard label.type == (flat || presentation.siteLabels ? "site" : "sub") else { return nil }
            return MapAnnotation(id: "label:" + label.id,
                point: CGPoint(x: label.point[0], y: label.point[1]),
                content: .label(MapLabelArtwork(title: MapOverlayData.title(label, map: map), language: map.language,
                    rightToLeft: map.layoutDirection == .rightToLeft, dark: scheme == .dark, isSub: label.type == "sub")))
        }
    }

    private var player: MapAnnotation? {
        guard let player = map.playerPosition, player.region == map.region else { return nil }
        return MapAnnotation(id: "player", point: CGPoint(x: player.x, y: player.y), content: .player)
    }
}

@MainActor @Observable private final class MarkerLayoutStore {
    struct Membership: Equatable, Sendable {
        let owner: ObjectIdentifier
        let region: String
        let selected: Set<String>
        let collected: Set<String>
        let nearby: Set<String>
        let hideCompleted: Bool
        let clustered: Bool
        let selectAll: Bool

        var isEmpty: Bool { selected.isEmpty && nearby.isEmpty && !selectAll }
    }

    struct Appearance: Equatable, Sendable {
        let language: String
        let highlighted: Set<String>
    }

    struct Level: Hashable, Sendable {
        let zoom: Int
        let expanded: Set<String>
    }

    struct Request: Equatable, Sendable {
        let membership: Membership
        let appearance: Appearance
        let level: Level

        @MainActor init(map: MapState, zoom: Int, expanded: Set<String>) {
            #if DEBUG
            let selectAll = LaunchOptions.benchmarkSelectAll
            let clustered = map.clusterEnabled && !LaunchOptions.benchmarkUnclustered
            #else
            let selectAll = false
            let clustered = map.clusterEnabled
            #endif
            membership = Membership(owner: ObjectIdentifier(map), region: map.region,
                selected: selectAll ? [] : map.selected, collected: map.collected, nearby: map.locatorNearbyIDs,
                hideCompleted: !selectAll && map.hideCompleted, clustered: clustered, selectAll: selectAll)
            appearance = Appearance(language: map.language, highlighted: map.highlighted)
            level = Level(zoom: clustered ? zoom : MapPresentation.unclusteredZoom, expanded: clustered ? expanded : [])
        }
    }

    private struct Source: Sendable {
        let items: [String: Catalog.Item]
        let eligible: Set<String>
        let collectible: Set<String>
        let byType: [(String, [Catalog.Point])]

        init(points: [Catalog.Point], items: [Catalog.Item], membership: Membership) {
            self.items = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let categories: Set<String> = ["boss", "collection", "mob", "natural", "valuable", "exploration"]
            eligible = Set(items.lazy.filter { categories.contains($0.category) }.map(\.id))
            let collectible = Set(items.filter(\.isCollectible).map(\.id))
            self.collectible = collectible
            let points = points.filter {
                let isCollected = collectible.contains($0.type) && membership.collected.contains($0.id)
                return (membership.selectAll || membership.selected.contains($0.type) || membership.nearby.contains($0.id))
                    && (!membership.hideCompleted || !isCollected)
            }
            let grouped = Dictionary(grouping: points, by: \.type)
            byType = grouped.keys.sorted().map { ($0, grouped[$0]!) }
        }

        func groups(zoom: Int, collected: Set<String>) -> [MarkerGroup] {
            var groups: [MarkerGroup] = []
            for (type, points) in byType {
                if Task.isCancelled { return [] }
                if zoom < MapPresentation.unclusteredZoom && eligible.contains(type) {
                    groups.append(contentsOf: MarkerGroup.cluster(points, scale: pow(2, Double(zoom))))
                } else {
                    groups.append(contentsOf: points.map { MarkerGroup(points: [$0], x: $0.x, y: $0.y) })
                }
            }
            return MarkerGroup.ordered(groups, collected: collected, collectible: collectible)
        }
    }

    private struct Geometry: Sendable {
        let groups: [MarkerGroup]
        let anchors: [MarkerItem.Anchor]
        let layout: MarkerSnapshot.Layout

        init(_ groups: [MarkerGroup]) {
            self.groups = groups
            let anchors = groups.map { group -> MarkerItem.Anchor in
                let point = CGPoint(x: group.x, y: group.y)
                if group.points.count == 1 {
                    let member = group.points[0]
                    return MarkerItem.Anchor(id: "marker:" + member.id, point: point, payload: .point(member))
                }
                let members = group.points.map(\.id)
                let id = "cluster:" + members.map { "marker:" + $0 }.joined(separator: ",")
                return MarkerItem.Anchor(id: id, point: point, payload: .cluster(members))
            }
            self.anchors = anchors
            layout = MarkerSnapshot.Layout(anchors)
        }

        func expanding(_ ids: Set<String>, collected: Set<String>, collectible: Set<String>) -> Geometry {
            let visible = groups.flatMap { group in
                group.points.count > 1 && group.points.contains { ids.contains($0.id) }
                    ? group.points.map { MarkerGroup(points: [$0], x: $0.x, y: $0.y) } : [group]
            }
            return Geometry(MarkerGroup.ordered(visible, collected: collected, collectible: collectible))
        }

        func snapshot(revision: UInt64, request: Request, level: Level, animated: Bool,
                      items: [String: Catalog.Item], collectible: Set<String>, messages: [String: String]) -> MarkerSnapshot {
            let markers = zip(groups, anchors).map { group, anchor in
                let point = group.points[0]
                let item = items[point.type]
                let clustered = group.points.count > 1
                let noFrame = item?.noFrame == true && (clustered || item?.subIcon == nil)
                let subIcon = clustered && noFrame ? nil : item?.subIcon
                let artwork = MarkerArtwork(image: clustered || subIcon != nil ? point.type : item?.icon ?? point.type,
                    subIcon: subIcon, count: group.points.count, tier: point.tier, noFrame: noFrame,
                    offLayer: false,
                    completed: !clustered && collectible.contains(point.type) && request.membership.collected.contains(point.id),
                    highlighted: !clustered && (request.appearance.highlighted.contains(point.id)
                        || request.membership.nearby.contains(point.id)))
                let title = item.map { messages["markerType.key." + $0.id] ?? $0.title } ?? point.type
                return MarkerItem(anchor: anchor, artwork: artwork, title: title)
            }
            return MarkerSnapshot(revision: revision, region: request.membership.region, zoom: level.zoom,
                                  animated: animated, items: markers, layout: layout)
        }
    }

    private var publication: UInt64 = 0
    @ObservationIgnored private var published: MarkerSnapshot?
    @ObservationIgnored private var requested: Request?
    @ObservationIgnored private var membership: Membership?
    @ObservationIgnored private var appearance: Appearance?
    @ObservationIgnored private var source: Source?
    @ObservationIgnored private var geometry: [Level: Geometry] = [:]
    @ObservationIgnored private var ready: [Level: MarkerSnapshot] = [:]
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var revision: UInt64 = 0
    @ObservationIgnored private var publishedOwner: ObjectIdentifier?

    deinit { task?.cancel() }

    func snapshot(for request: Request) -> MarkerSnapshot {
        _ = publication
        if request.membership.isEmpty { return .empty(region: request.membership.region, zoom: request.level.zoom) }
        if membership == request.membership, appearance == request.appearance, let exact = ready[request.level] {
            return exact
        }
        if let current = published, current.region == request.membership.region, publishedOwner == request.membership.owner {
            return current
        }
        return .empty(region: request.membership.region, zoom: request.level.zoom)
    }

    func cancel() {
        generation += 1
        task?.cancel()
        task = nil
        requested = nil
    }

    func releaseMemory(map: MapState) {
        let active = requested
        cancel()
        let displayed = published
        ready = ready.filter { $0.value.revision == displayed?.revision }
        geometry = geometry.filter { $0.key.zoom == displayed?.zoom }
        guard let active, active.membership.region == map.region else { return }
        if ready[active.level] != nil || active.membership.isEmpty {
            requested = active
        } else {
            // Finish the requested layout if the displayed snapshot is a
            // fallback. Restart only that level, without warming other zooms.
            request(active, displaying: displayed?.revision ?? 0, map: map, prefetch: false)
        }
    }

    func request(_ request: Request, displaying revision: UInt64, map: MapState, prefetch: Bool = true) {
        guard requested != request else { return }
        let expanding = !request.level.expanded.isEmpty && requested?.level.expanded != request.level.expanded
        let sameMembership = membership == request.membership
        let sameAppearance = appearance == request.appearance
        if sameMembership, sameAppearance, let exact = ready[request.level], task != nil {
            requested = request
            publish(exact, owner: request.membership.owner, displaying: revision)
            return
        }
        cancel()
        requested = request
        if !sameMembership {
            source = nil
            geometry.removeAll()
            membership = request.membership
        }
        if !sameMembership || !sameAppearance {
            ready.removeAll()
            appearance = request.appearance
        }
        if request.membership.isEmpty {
            publish(.empty(region: request.membership.region, zoom: request.level.zoom),
                    owner: request.membership.owner, displaying: revision)
            return
        }

        let active = request.level
        let base = Level(zoom: active.zoom, expanded: [])
        let warm = request.membership.clustered ? [2, 1, 0, -1].map { Level(zoom: $0, expanded: []) } : []
        let levels = (prefetch ? [active] + (active == base ? [] : [base]) + warm.filter { $0 != base } : [active])
            .filter { ready[$0] == nil }
        if let exact = ready[active] { publish(exact, owner: request.membership.owner, displaying: revision) }
        guard !levels.isEmpty else { return }

        let generation = generation
        let firstRevision = self.revision + 1
        self.revision += UInt64(levels.count)
        let points = map.points
        let items = map.catalog.items
        let messages = map.messages.game
        let cachedSource = source
        let cachedGeometry = geometry
        task = Task.detached(priority: .userInitiated) { [weak self] in
            let source = cachedSource ?? Source(points: points, items: items, membership: request.membership)
            var geometry = cachedGeometry
            for (offset, level) in levels.enumerated() {
                guard !Task.isCancelled else { return }
                let base = Level(zoom: level.zoom, expanded: [])
                if geometry[base] == nil {
                    geometry[base] = Geometry(source.groups(zoom: base.zoom, collected: request.membership.collected))
                }
                let layout = geometry[level] ?? geometry[base]!.expanding(level.expanded,
                    collected: request.membership.collected, collectible: source.collectible)
                guard !Task.isCancelled else { return }
                let snapshot = layout.snapshot(revision: firstRevision + UInt64(offset), request: request,
                                               level: level, animated: expanding && level == active,
                                               items: source.items, collectible: source.collectible, messages: messages)
                guard !Task.isCancelled else { return }
                await self?.accept(snapshot, level: level, layout: layout, base: geometry[base]!, source: source,
                                   generation: generation)
            }
            await self?.finish(generation: generation)
        }
    }

    private func accept(_ snapshot: MarkerSnapshot, level: Level, layout: Geometry, base: Geometry, source: Source,
                        generation: UInt64) {
        guard self.generation == generation, !Task.isCancelled, let requested else { return }
        self.source = source
        geometry[Level(zoom: level.zoom, expanded: [])] = base
        geometry[level] = layout
        ready[level] = snapshot
        // Keep one expanded variant and up to six ordinary zoom levels.
        geometry = geometry.filter { $0.key.expanded.isEmpty || $0.key == requested.level }
        ready = ready.filter { $0.key.expanded.isEmpty || $0.key == requested.level }
        if geometry.keys.lazy.filter({ $0.expanded.isEmpty }).count > 6,
           let obsolete = geometry.keys.filter({ $0.expanded.isEmpty && $0.zoom != requested.level.zoom })
               .min(by: { (ready[$0]?.revision ?? 0) < (ready[$1]?.revision ?? 0) }) {
            geometry.removeValue(forKey: obsolete)
            ready.removeValue(forKey: obsolete)
        }
        if requested.level == level { publish(snapshot, owner: requested.membership.owner) }
    }

    private func finish(generation: UInt64) {
        if self.generation == generation { task = nil }
    }

    private func publish(_ snapshot: MarkerSnapshot, owner: ObjectIdentifier, displaying revision: UInt64? = nil) {
        guard published?.revision != snapshot.revision || published?.region != snapshot.region || publishedOwner != owner else { return }
        publishedOwner = owner
        published = snapshot
        // A ready snapshot already read by body needs no second view update.
        if revision != snapshot.revision { publication += 1 }
    }
}

// A batch owns decoded imagery independently of view identity. Same-region
// generations follow the live camera; departing regions retain their last frame.
private struct MapTiles: UIViewRepresentable {
    @Environment(MapState.self) private var map
    @Environment(\.displayScale) private var displayScale
    let presentation: MapPresentation

    func makeUIView(context: Context) -> TileImagery { TileImagery() }
    func updateUIView(_ view: TileImagery, context: Context) {
        view.connect(map: map, presentation: presentation, displayScale: displayScale)
    }
    static func dismantleUIView(_ view: TileImagery, coordinator: ()) { view.disconnect() }
}

private enum TilePlane {
    final class Plane: UIView {
        private var tiles: [String: (layer: CALayer, image: CGImage)] = [:]
        private let base = CALayer()
        private let floors = CALayer()
        private var entries: [TileRequest.Tile] = []
        private var displayScale: CGFloat = 1
        private var laidOutCamera: MapCamera?

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            isOpaque = false
            isUserInteractionEnabled = false
            clipsToBounds = true
            layer.addSublayer(base)
            layer.addSublayer(floors)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func update(entries: [TileRequest.Tile], images: [String: UIImage], camera: MapCamera, displayScale: CGFloat) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            self.entries = entries
            self.displayScale = displayScale
            var needed = Set<String>()
            for tile in entries {
                guard let image = images[tile.path], let bitmap = image.cgImage else { continue }
                needed.insert(tile.path)
                let tileLayer: CALayer
                if let existing = tiles[tile.path] {
                    tileLayer = existing.layer
                    if existing.image !== bitmap {
                        tileLayer.contents = bitmap
                        tiles[tile.path] = (tileLayer, bitmap)
                    }
                } else {
                    tileLayer = CALayer()
                    tileLayer.contents = bitmap
                    tileLayer.contentsGravity = .resize
                    tileLayer.minificationFilter = .linear
                    tileLayer.magnificationFilter = .linear
                    tileLayer.allowsEdgeAntialiasing = false
                    (tile.isBase ? base : floors).addSublayer(tileLayer)
                    tiles[tile.path] = (tileLayer, bitmap)
                }
                tileLayer.contentsScale = image.scale
            }
            // Retain the request's safety-margin tiles as well as visible ones.
            // Core Animation clips them without rebinding unchanged image data.
            for path in tiles.keys.filter({ !needed.contains($0) }) {
                tiles.removeValue(forKey: path)?.layer.removeFromSuperlayer()
            }
            layout(camera)
        }

        func present(_ camera: MapCamera) {
            guard camera != laidOutCamera else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layout(camera)
            CATransaction.commit()
        }
        private func layout(_ camera: MapCamera) {
            #if DEBUG
            let started = MapPanProbe.isActive ? CACurrentMediaTime() : 0
            defer { if started > 0 { MapPanProbe.record("tiles.geometry", seconds: CACurrentMediaTime() - started) } }
            #endif
            laidOutCamera = camera
            let bounds = CGRect(origin: .zero, size: camera.size)
            base.frame = bounds
            floors.frame = bounds
            for tile in entries { tiles[tile.path]?.layer.frame = tile.frame(camera: camera, displayScale: displayScale) }
        }
    }
}

private struct TileRequest: Hashable {
    struct Tile: Identifiable, Hashable {
        let x: Int
        let y: Int
        let path: String
        let side: Double
        let isBase: Bool
        var id: String { path }

        func frame(camera: MapCamera, displayScale: CGFloat) -> CGRect {
            let scale = displayScale > 0 ? displayScale : 1
            let unit = side * camera.factor
            func edge(_ index: Int, origin: CGFloat) -> CGFloat {
                ((origin + CGFloat(index) * unit) * scale).rounded() / scale
            }
            // Evaluate each shared edge from its world grid index. Rounding
            // a tile's origin and width separately can leave a pixel gap or
            // overlap at fractional zoom, especially at negative indices.
            let left = edge(x, origin: camera.origin.x)
            let right = edge(x + 1, origin: camera.origin.x)
            let top = edge(y, origin: camera.origin.y)
            let bottom = edge(y + 1, origin: camera.origin.y)
            return CGRect(x: left, y: top, width: right - left, height: bottom - top)
        }

    }
    struct Grid: Hashable {
        let suffix: String
        let level: Int
        let x0: Int
        let y0: Int
        let x1: Int
        let y1: Int

        init(suffix: String, level: Int, camera: MapCamera) {
            self.suffix = suffix
            self.level = level
            let side = 200 / pow(2, Double(level)) * camera.factor
            x0 = Int(floor(-camera.origin.x / side)) - 1
            y0 = Int(floor(-camera.origin.y / side)) - 1
            x1 = Int(ceil((camera.size.width - camera.origin.x) / side))
            y1 = Int(ceil((camera.size.height - camera.origin.y) / side))
        }
    }
    struct Signature: Hashable {
        let source: String
        let region: String
        let layer: String
        let base: Grid
        let floor: Grid?
        let coarseBase: Grid
        let coarseFloor: Grid?

        @MainActor init(selection: MapTileSelection, map: MapState, camera: MapCamera) {
            source = selection.source
            region = selection.region
            layer = selection.layer
            let zoom = max(0, Int(Foundation.floor(log2(camera.factor))))
            let levels = map.catalog.regions[region]?.maxZoom[source]
            base = Grid(suffix: "", level: min(zoom, levels?[""] ?? 0), camera: camera)
            coarseBase = Grid(suffix: "", level: 0, camera: camera)
            floor = layer.isEmpty ? nil : Grid(suffix: layer, level: min(zoom, levels?[layer] ?? 0), camera: camera)
            coarseFloor = layer.isEmpty ? nil : Grid(suffix: layer, level: 0, camera: camera)
        }
    }
    let signature: Signature
    let key: String
    let region: String
    let scene: String
    let dim: Bool
    let tiles: [Tile]
    let atlas: [Tile]

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.signature == rhs.signature }
    func hash(into hasher: inout Hasher) { hasher.combine(signature) }

    init(signature: Signature) {
        self.signature = signature
        region = signature.region
        scene = "\(signature.source)/\(region)/\(signature.layer)"
        key = scene + "/" + String(signature.base.level) + (signature.floor.map { "," + String($0.level) } ?? "")
        dim = !signature.layer.isEmpty
        let coverage = MapCoverage.levels(region: region, source: signature.source)
        func entries(_ grid: Grid) -> [Tile] {
            let rows = coverage[String(grid.level)]?[grid.suffix] ?? [:]
            var result: [Tile] = []
            // Look up only viewport rows, including a one-tile safety margin.
            // Manifest holes and negative satellite indices remain authoritative.
            for y in grid.y0...grid.y1 {
                let ranges = rows[String(y)] ?? []
                for i in stride(from: 0, to: ranges.count - ranges.count % 2, by: 2) {
                    let lower = max(grid.x0, ranges[i])
                    let upper = min(grid.x1, ranges[i + 1])
                    guard lower <= upper else { continue }
                    for x in lower...upper {
                        result.append(Tile(x: x, y: y,
                            path: "\(signature.source)/\(signature.region)/\(grid.level)/\(x)_\(y)\(grid.suffix).webp",
                            side: 200 / pow(2, Double(grid.level)), isBase: grid.suffix.isEmpty))
                    }
                }
            }
            return result
        }
        tiles = entries(signature.base) + (signature.floor.map(entries) ?? [])
        atlas = entries(signature.coarseBase) + (signature.coarseFloor.map(entries) ?? [])
    }
}

/// The same four lanes service every request. Cancelled subscribers leave the
/// queue immediately; in-flight artwork stays shareable until its decode ends.
@MainActor private final class TileDecodePool {
    static let shared = TileDecodePool()

    struct Key: Hashable, Sendable {
        let path: String
        let dim: Bool
    }

    private struct Job {
        var waiters: [UUID: CheckedContinuation<UIImage?, Never>] = [:]
        var visible: Bool
        let epoch: Int
        let original: UIImage?
    }

    private var pending: [Key] = []
    private var jobs: [Key: Job] = [:]
    private var running = Set<Key>()
    private var epoch = 0

    func image(_ key: Key, visible: Bool, original: UIImage? = nil) async -> UIImage? {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: nil); return }
                if let image = TileImages.cached(path: key.path, dim: key.dim) {
                    continuation.resume(returning: image)
                    return
                }
                if jobs[key] == nil {
                    jobs[key] = Job(visible: visible, epoch: epoch, original: original)
                    pending.append(key)
                }
                if visible { jobs[key]?.visible = true }
                jobs[key]?.waiters[id] = continuation
                startJobs()
            }
        } onCancel: {
            Task { @MainActor in self.cancel(key, id: id) }
        }
    }

    private func cancel(_ key: Key, id: UUID) {
        jobs[key]?.waiters.removeValue(forKey: id)?.resume(returning: nil)
        if jobs[key]?.waiters.isEmpty == true, !running.contains(key) {
            jobs[key] = nil
            pending.removeAll { $0 == key }
        }
    }

    private func startJobs() {
        while running.count < 4, !pending.isEmpty {
            let index = pending.firstIndex { jobs[$0]?.visible == true } ?? pending.startIndex
            let key = pending.remove(at: index)
            let priority: TaskPriority = jobs[key]?.visible == true ? .userInitiated : .utility
            running.insert(key)
            let original = jobs[key]?.original
            Task.detached(priority: priority) {
                let image = original.map { TileImages.prepare($0, path: key.path, dim: key.dim, cacheResult: false) }
                    ?? TileImages.load(path: key.path, dim: key.dim, cacheResult: false)
                await self.complete(key, image: image)
            }
        }
    }

    private func complete(_ key: Key, image: UIImage?) {
        running.remove(key)
        if let job = jobs.removeValue(forKey: key) {
            if job.epoch == epoch, job.visible, !job.waiters.isEmpty, let image {
                TileImages.cache.setObject(image, forKey: TileImages.key(key.path, dim: key.dim), cost: TileImages.byteCost(image))
            }
            for waiter in job.waiters.values { waiter.resume(returning: image) }
        }
        startJobs()
    }

    func trim() {
        epoch += 1
        TileImages.cache.removeAllObjects()
    }
}

@MainActor private final class TileImagery: UIView, MapCameraSink {
    private struct Batch {
        let request: TileRequest
        var images: [String: UIImage]
        var dimmed: [String: UIImage] = [:]
        var camera: MapCamera
        var owner: Int

        var displayImages: [String: UIImage] { images.merging(dimmed) { _, dimmed in dimmed } }
    }

    @MainActor private final class Transition {
        var old: Batch?
        let outgoingRegion: String
        var new: Batch
        let duration: Double
        let freezesOutgoing: Bool
        var snapshot: MTLTexture?
        var targets: TileDissolve.Targets?
        var textures: [String: MTLTexture] = [:]
        var renderedOld: MapCamera?
        var renderedNew: MapCamera?
        var lastFrameTime: CFTimeInterval?
        var elapsed: CFTimeInterval = 0
        var inFlight = false
        var upload: Task<TileDissolve.Uploaded?, Never>?
        #if DEBUG
        var frames: [(CFTimeInterval, Float)] = []
        let began = CACurrentMediaTime()
        let requestedAt: CFTimeInterval
        #endif

        init(old: Batch, new: Batch, requestedAt: CFTimeInterval) {
            #if DEBUG
            self.requestedAt = requestedAt
            #endif
            self.old = old
            outgoingRegion = old.request.region
            self.new = new
            freezesOutgoing = old.request.region != new.request.region || old.owner != new.owner
            duration = freezesOutgoing ? 0.16 : old.request.scene == new.request.scene ? 0.08 : 0.20
        }
    }

    private let coarse = TilePlane.Plane()
    private let plane = TilePlane.Plane()
    private let renderer = TileDissolve.make()
    private var displayScale: CGFloat = 1
    private weak var map: MapState?
    private weak var presentation: MapPresentation?
    private var selection: MapTileSelection?
    private var owner = 0
    private var admitted = false
    private var signature: TileRequest.Signature?
    private var camera: MapCamera?
    private var generation = 0
    private var work: Task<Void, Never>?
    private var ready: Batch?
    private var current: Batch?
    private var coarseIsVisible = false
    private var transition: Transition?
    private var link: CADisplayLink?
    private var displayTime: CFTimeInterval = 0
    private var skipDissolve = false
    private var omitPrefetch: TileRequest.Signature?
    private var requestedAt = CACurrentMediaTime()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isOpaque = false
        clipsToBounds = true
        addSubview(coarse)
        addSubview(plane)
        if let renderer { layer.addSublayer(renderer.surface) }
        NotificationCenter.default.addObserver(self, selector: #selector(releaseMemory),
            name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(reduceMotionChanged),
            name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("Tile imagery is created programmatically") }

    func connect(map: MapState, presentation: MapPresentation, displayScale: CGFloat) {
        let scaleChanged = displayScale != self.displayScale
        self.displayScale = displayScale
        self.map = map
        if self.presentation !== presentation {
            self.presentation?.remove(self)
            self.presentation = presentation
            presentation.add(self)
        }
        if scaleChanged, let current { bind(current) }
    }

    func disconnect() {
        presentation?.remove(self)
        presentation = nil
        invalidateWork()
        finishTransition(commit: false)
        current = nil
        NotificationCenter.default.removeObserver(self)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { stopLink() }
        else if transition != nil { startLink() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        coarse.frame = bounds
        plane.frame = bounds
    }

    func prepareTiles(_ selection: MapTileSelection, camera: MapCamera) {
        request(selection, camera: camera, admitted: false)
    }

    func present(_ camera: MapCamera, region: String) {
        guard let presentation else { return }
        if presentation.stagedTiles != nil {
            if selection?.region == region { updateDisplayedCameras(camera) }
            return
        }
        guard let selection = presentation.tileSelection else { return }
        request(selection, camera: camera, admitted: true)
    }

    private func updateDisplayedCameras(_ camera: MapCamera) {
        if current?.owner == owner {
            current?.camera = camera
            coarse.present(camera)
            plane.present(camera)
        }
        if let transition {
            if transition.new.owner == owner { transition.new.camera = camera }
            if !transition.freezesOutgoing, transition.old?.owner == owner { transition.old?.camera = camera }
        }
    }

    private func request(_ selection: MapTileSelection, camera: MapCamera, admitted: Bool) {
        guard let map, camera.size.width > 0, camera.size.height > 0 else { return }
        if self.selection?.region != selection.region { owner += 1 }
        if self.selection != selection {
            requestedAt = CACurrentMediaTime()
            if let transition, transition.lastFrameTime == nil, !transition.inFlight {
                finishTransition(commit: false)
            }
        }
        self.selection = selection
        self.camera = camera
        if admitted { updateDisplayedCameras(camera) }
        let signature = TileRequest.Signature(selection: selection, map: map, camera: camera)
        guard signature != self.signature || self.admitted != admitted else { return }
        if let previous = self.signature, previous.base.level != signature.base.level, previous.region == signature.region {
            requestedAt = CACurrentMediaTime()
        }
        let staged = !self.admitted && self.signature == signature ? ready : nil
        invalidateWork()
        self.signature = signature
        self.admitted = admitted
        let request = TileRequest(signature: signature)
        let ticket = generation
        let owner = owner
        let viewport = CGRect(origin: .zero, size: camera.size).insetBy(dx: -1, dy: -1)
        let visible = request.tiles.filter { $0.frame(camera: camera, displayScale: 1).intersects(viewport) }
        let retained = staged ?? transition?.new ?? current
        if admitted, let current, current.owner == owner, current.request.scene == request.scene,
           current.request.key == request.key, current.request.signature != signature {
            coarseIsVisible = true
            coarse.update(entries: current.request.atlas, images: current.displayImages,
                          camera: camera, displayScale: displayScale)
        }
        work = Task { [weak self] in
            guard let self else { return }
            var batch = Batch(request: request, images: [:], camera: camera, owner: owner)
            // Reuse ready neighbors in the same scene. Other scenes first load
            // just the viewport, so warming work never delays a selection.
            let entries = retained?.request.key == request.key ? request.tiles : visible
            for tile in entries {
                batch.images[tile.path] = retained?.images[tile.path]
                if request.dim { batch.dimmed[tile.path] = retained?.dimmed[tile.path] }
            }
            guard let batch = await decode(visible, into: batch, visible: true), generation == ticket, !Task.isCancelled else { return }
            ready = batch
            promoteReady()
        }
    }

    private func invalidateWork() {
        generation += 1
        work?.cancel()
        work = nil
        ready = nil
    }

    private func decode(_ tiles: [TileRequest.Tile], into initial: Batch, visible: Bool) async -> Batch? {
        var batch = initial
        let dim = initial.request.dim
        return await withTaskGroup(of: (String, UIImage?, UIImage?, Bool).self) { group in
            for tile in tiles {
                let image = batch.images[tile.path]
                let dimmed = batch.dimmed[tile.path]
                let needsDim = dim && tile.isBase
                guard image == nil || (needsDim && dimmed == nil) else { continue }
                group.addTask {
                    let key = TileDecodePool.Key(path: tile.path, dim: false)
                    let normal: UIImage?
                    if let image { normal = image }
                    else { normal = await TileDecodePool.shared.image(key, visible: visible) }
                    guard let normal, !Task.isCancelled else { return (tile.path, nil, nil, needsDim) }
                    let shadow: UIImage?
                    if needsDim {
                        if let dimmed { shadow = dimmed }
                        else { shadow = await TileDecodePool.shared.image(.init(path: tile.path, dim: true), visible: visible, original: normal) }
                    } else { shadow = nil }
                    return (tile.path, normal, shadow, needsDim)
                }
            }
            for await (path, image, dimmed, needsDim) in group {
                guard !visible || (image != nil && (!needsDim || dimmed != nil)) else {
                    group.cancelAll()
                    return nil
                }
                batch.images[path] = image
                batch.dimmed[path] = dimmed
            }
            return Task.isCancelled ? nil : batch
        }
    }

    private func promoteReady() {
        guard admitted, transition == nil, var batch = ready, batch.request.signature == signature,
              map?.region == selection?.region, map?.tileSource == selection?.source, map?.layer == selection?.layer else { return }
        ready = nil
        if let camera { batch.camera = camera }
        let animate = !skipDissolve && !UIAccessibility.isReduceMotionEnabled
        skipDissolve = false
        if animate, let renderer, let current, current.request.key != batch.request.key {
            let transition = Transition(old: current, new: batch, requestedAt: requestedAt)
            self.transition = transition
            // Upload each source at most once, including identical base tiles in
            // both floor generations. Dimming happens in the scene shader.
            let snapshot = transition.freezesOutgoing ? snapshot(of: current) : nil
            var artwork: [String: CGImage] = transition.freezesOutgoing ? [:] : current.images.compactMapValues(\.cgImage)
            artwork.merge(batch.images.compactMapValues(\.cgImage)) { _, new in new }
            let upload = renderer.upload(artwork.map { .init(path: $0.key, bitmap: $0.value) }, capturing: snapshot)
            transition.upload = upload
            Task { [weak self, weak transition] in
                let result = await upload.value
                guard let self, let transition, self.transition === transition else { return }
                transition.upload = nil
                guard let result else { finishTransition(commit: true); return }
                transition.textures = result.tiles
                transition.snapshot = result.snapshot
                startLink()
            }
        } else {
            show(batch)
            prefetch(batch)
        }
    }

    private func bind(_ batch: Batch) {
        plane.update(entries: batch.request.tiles, images: batch.displayImages,
                     camera: batch.camera, displayScale: displayScale)
    }

    private func show(_ batch: Batch) {
        current = batch
        coarseIsVisible = false
        coarse.update(entries: [], images: [:], camera: batch.camera, displayScale: displayScale)
        bind(batch)
        if let presentation, presentation.displayedTileRegion != batch.request.region {
            // SwiftUI publishes annotation ownership outside UIKit layout.
            DispatchQueue.main.async { [weak self, weak presentation] in
                guard self?.current?.request.region == batch.request.region else { return }
                presentation?.didDisplayTiles(in: batch.request.region)
            }
        }
    }

    private func prefetch(_ batch: Batch) {
        guard admitted, batch.request.signature == signature, batch.request.signature != omitPrefetch else { return }
        var paths = Set(batch.images.keys)
        let missing = (batch.request.tiles + batch.request.atlas).filter { paths.insert($0.path).inserted }
        guard !missing.isEmpty else { return }
        let ticket = generation
        work = Task { [weak self] in
            guard let self, var expanded = await decode(missing, into: batch, visible: false),
                  generation == ticket, transition == nil else { return }
            if let camera { expanded.camera = camera }
            show(expanded)
        }
    }

    private func startLink() {
        guard link == nil, window != nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(drawDissolve(_:)))
        OEMDisplayRefresh.configure(link, for: self)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    private func stopLink() {
        link?.invalidate()
        link = nil
    }

    private func snapshot(of batch: Batch) -> TileDissolve.Snapshot {
        let viewport = CGRect(origin: .zero, size: batch.camera.size)
        func capture(_ entries: [TileRequest.Tile]) -> [TileDissolve.Snapshot.Tile] {
            entries.compactMap { tile in
                let frame = tile.frame(camera: batch.camera, displayScale: displayScale)
                guard frame.intersects(viewport), let bitmap = (batch.dimmed[tile.path] ?? batch.images[tile.path])?.cgImage else { return nil }
                return .init(frame: frame, bitmap: bitmap)
            }
        }
        let fallback = coarseIsVisible ? capture(batch.request.atlas) : []
        return .init(size: batch.camera.size, scale: displayScale, tiles: fallback + capture(batch.request.tiles))
    }

    private func visibleTiles(_ batch: Batch, textures: [String: MTLTexture]) -> [TileDissolve.Tile] {
        let viewport = CGRect(origin: .zero, size: batch.camera.size)
        return batch.request.tiles.compactMap { tile in
            let frame = tile.frame(camera: batch.camera, displayScale: displayScale)
            guard frame.intersects(viewport), let texture = textures[tile.path] else { return nil }
            return TileDissolve.Tile(frame: frame, texture: texture, dim: batch.request.dim && tile.isBase)
        }
    }

    @objc private func drawDissolve(_ link: CADisplayLink) {
        displayTime = link.targetTimestamp
        guard let transition, transition.upload == nil, !transition.inFlight, let renderer,
              bounds.width > 0, bounds.height > 0, UIApplication.shared.applicationState == .active else { return }
        let size = CGSize(width: (bounds.width * displayScale).rounded(), height: (bounds.height * displayScale).rounded())
        if transition.targets?.size != size {
            guard let targets = renderer.makeTargets(size: size, snapshot: transition.snapshot) else { return }
            transition.targets = targets
            transition.renderedOld = nil
            transition.renderedNew = nil
        }
        let surface = renderer.surface
        if surface.frame != bounds || surface.drawableSize != size {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            surface.frame = bounds
            surface.drawableSize = size
            surface.contentsScale = displayScale
            CATransaction.commit()
        }
        transition.inFlight = renderer.requestDrawable { [weak self, weak transition] drawable in
            guard let self, let transition, self.transition === transition else { return }
            guard let drawable, let targets = transition.targets,
                  Int(targets.size.width) == drawable.texture.width,
                  Int(targets.size.height) == drawable.texture.height,
                  self.window != nil, renderer.surface.frame == self.bounds else {
                transition.inFlight = false
                return
            }
            self.drawDissolveFrame(transition, renderer: renderer, targets: targets, drawable: drawable, time: self.displayTime)
        }
    }

    private func drawDissolveFrame(_ transition: Transition, renderer: TileDissolve, targets: TileDissolve.Targets,
                                   drawable: CAMetalDrawable, time: CFTimeInterval) {
        guard let command = renderer.commandBuffer() else { transition.inFlight = false; return }
        let size = targets.size
        // A delayed frame must not consume the full duration in one jump.
        let delta = transition.lastFrameTime.map { min(max(time - $0, 0), 1.0 / 30) } ?? 0
        let elapsed = transition.elapsed + delta
        let progress = elapsed == 0 ? 0 : TileDissolve.progress(elapsed + 1e-7, duration: transition.duration)
        if transition.snapshot == nil, let old = transition.old, transition.renderedOld != old.camera {
            renderer.encodeScene(visibleTiles(old, textures: transition.textures), viewport: bounds.size,
                                 target: targets.old, command: command)
            transition.renderedOld = old.camera
        }
        let nextCamera = transition.new.camera
        if transition.renderedNew != nextCamera {
            renderer.encodeScene(visibleTiles(transition.new, textures: transition.textures), viewport: bounds.size,
                                 target: targets.new, command: command)
            transition.renderedNew = nextCamera
        }
        let old = transition.snapshot ?? targets.old
        let oldUV = SIMD2(Float(size.width / CGFloat(old.width)), Float(size.height / CGFloat(old.height)))
        renderer.encodeMix(.init(old: old, new: targets.new), output: drawable.texture, progress: progress,
                           command: command, oldMaxUV: oldUV)
        command.present(drawable)
        command.addCompletedHandler { [weak self, weak transition] command in
            let success = command.status == .completed
            Task { @MainActor in
                guard let self, let transition, self.transition === transition else { return }
                transition.inFlight = false
                if success { self.displayedFrame(transition, progress: progress, time: time, elapsed: elapsed) }
                else { self.finishTransition(commit: true) }
            }
        }
        command.commit()
    }

    private func displayedFrame(_ transition: Transition, progress: Float, time: CFTimeInterval, elapsed: CFTimeInterval) {
        #if DEBUG
        if LaunchOptions.traceMapInteraction { transition.frames.append((time, progress)) }
        #endif
        let first = transition.lastFrameTime == nil
        transition.lastFrameTime = time
        transition.elapsed = elapsed
        if first {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            renderer?.surface.opacity = 1
            coarse.isHidden = true
            plane.isHidden = true
            if transition.freezesOutgoing {
                // Keep just the screen-sized outgoing raster after the opening
                // draw. Its camera and pixel origin remain frozen on resize.
                transition.old = nil
                current = nil
                coarseIsVisible = false
                coarse.update(entries: [], images: [:], camera: transition.new.camera, displayScale: displayScale)
                plane.update(entries: [], images: [:], camera: transition.new.camera, displayScale: displayScale)
            }
            CATransaction.commit()
        }
        if transition.outgoingRegion != transition.new.request.region {
            presentation?.fadeAnnotations(in: transition.outgoingRegion, progress: progress)
        }
        if progress >= 1 { finishTransition(commit: true) }
    }

    private func finishTransition(commit: Bool) {
        guard let transition else { stopLink(); return }
        self.transition = nil
        transition.upload?.cancel()
        stopLink()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if commit { show(transition.new) }
        renderer?.surface.opacity = 0
        coarse.isHidden = false
        plane.isHidden = false
        CATransaction.commit()
        #if DEBUG
        if LaunchOptions.traceMapInteraction, !transition.frames.isEmpty {
            let frames = transition.frames.map { String(format: "%.1f/%.3f", ($0.0 - transition.frames[0].0) * 1000, $0.1) }
            print("[TileDissolve] \(transition.new.request.key) prep=\(Int((transition.began - transition.requestedAt) * 1000))ms first=\(Int((transition.frames[0].0 - transition.began) * 1000))ms frames=\(frames.joined(separator: ","))")
        }
        #endif
        if commit {
            if ready != nil { promoteReady() }
            else { prefetch(transition.new) }
        }
    }

    @objc private func releaseMemory() {
        let active = signature
        omitPrefetch = active
        invalidateWork()
        signature = nil
        skipDissolve = true
        TileDecodePool.shared.trim()
        finishTransition(commit: true)
        if let current {
            let viewport = CGRect(origin: .zero, size: current.camera.size).insetBy(dx: -1, dy: -1)
            let paths = Set(current.request.tiles.filter { $0.frame(camera: current.camera, displayScale: displayScale).intersects(viewport) }.map(\.path))
            var visible = current
            visible.images = current.images.filter { paths.contains($0.key) }
            visible.dimmed = current.dimmed.filter { paths.contains($0.key) }
            show(visible)
        }
        if active != current?.request.signature, let selection, let camera {
            request(selection, camera: camera, admitted: admitted)
        } else {
            signature = active
            skipDissolve = false
        }
    }

    @objc private func reduceMotionChanged() {
        if UIAccessibility.isReduceMotionEnabled { finishTransition(commit: true) }
    }
}

// Retain display-prepared tiles so revisiting a viewport does not repeat WebP preparation.
private enum TileImages {
    static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = (OEMResources.hasLimitedMemory ? 32 : 48) * 1024 * 1024
        return cache
    }()

    fileprivate static func key(_ path: String, dim: Bool) -> NSString {
        (dim ? path + "#dim" : path) as NSString
    }

    static func cached(path: String, dim: Bool) -> UIImage? {
        cache.object(forKey: key(path, dim: dim))
    }

    static func load(path: String, dim: Bool, cacheResult: Bool = true) -> UIImage? {
        if let cached = cached(path: path, dim: dim) { return cached }
        return autoreleasepool {
            let normal = dim ? cached(path: path, dim: false) : nil
            guard let image = normal ?? OEMResources.uncachedImage(path) else { return nil }
            return prepare(image, path: path, dim: dim, cacheResult: cacheResult)
        }
    }

    static func byteCost(_ image: UIImage) -> Int {
        image.cgImage.map { $0.bytesPerRow * $0.height }
            ?? Int(image.size.width * image.size.height * image.scale * image.scale * 4)
    }

    static func prepare(_ image: UIImage, path: String, dim: Bool = false, cacheResult: Bool = true) -> UIImage {
        let key = key(path, dim: dim)
        if let cached = cache.object(forKey: key) { return cached }
        // preparingForDisplay can retain a lazy WebP CGImage provider. Canvas
        // records that image, then RenderBox decodes it on the main thread.
        // Own the rendered pixels before publishing this off-main tile batch.
        let prepared = autoreleasepool {
            let format = UIGraphicsImageRendererFormat()
            format.scale = image.scale
            format.opaque = false
            format.preferredRange = .standard
            return UIGraphicsImageRenderer(size: image.size, format: format).image { context in
                let bounds = CGRect(origin: .zero, size: image.size)
                image.draw(in: bounds)
                if dim {
                    // Source-atop preserves base alpha; floor art is prepared
                    // separately without this darkening and remains unchanged.
                    context.cgContext.setBlendMode(.sourceAtop)
                    context.cgContext.setFillColor(UIColor.black.withAlphaComponent(0.5).cgColor)
                    context.cgContext.fill(bounds)
                }
            }
        }
        // The active batch already owns its margin and coarse atlas. Keeping
        // those in the revisit cache would evict recently displayed scenes.
        if cacheResult && !Task.isCancelled { cache.setObject(prepared, forKey: key, cost: byteCost(prepared)) }
        return prepared
    }
}

struct MapBackground: View {
    @Environment(\.colorScheme) private var scheme
    let overdragged: Bool
    private var patternColor: Color {
        if overdragged {
            return scheme == .dark ? Color(red: 1, green: 196 / 255, blue: 40 / 255)
                : Color(red: 29 / 255, green: 72 / 255, blue: 189 / 255)
        }
        return scheme == .dark ? OEMPalette.charcoal : Color(white: 217 / 255)
    }
    var body: some View {
        ZStack {
            (scheme == .dark ? Color(white: 17 / 255) : Color(red: 242 / 255, green: 242 / 255, blue: 235 / 255))
            Rectangle().fill(patternColor).mask {
                Canvas { context, size in
                    var pattern = context.resolve(Image("Icons/map-pattern").renderingMode(.template))
                    pattern.shading = .color(.white)
                    // mapSurface.scss uses a screen-fixed 100px repeating alpha mask.
                    for y in stride(from: 0.0, to: size.height, by: 100) {
                        for x in stride(from: -1.0, to: size.width, by: 100) {
                            context.draw(pattern, in: CGRect(x: x, y: y, width: 100, height: 100))
                        }
                    }
                }
            }
            .animation(UIAccessibility.isReduceMotionEnabled ? nil : .timingCurve(0.8, 0.2, 0.35, 0.7, duration: 0.3), value: overdragged)
        }.allowsHitTesting(false)
    }
}

private struct MarkerGroup: Sendable {
    var points: [Catalog.Point]
    var x: Double
    var y: Double
    private var sumX: Double
    private var sumY: Double

    init(points: [Catalog.Point], x: Double, y: Double) {
        self.points = points; self.x = x; self.y = y
        sumX = x * Double(points.count); sumY = y * Double(points.count)
    }

    static func ordered(_ groups: [MarkerGroup], collected: Set<String>, collectible: Set<String>) -> [MarkerGroup] {
        var completed: [MarkerGroup] = [], active: [MarkerGroup] = [], clusters: [MarkerGroup] = []
        for group in groups {
            if group.points.count > 1 { clusters.append(group) }
            else if collectible.contains(group.points[0].type) && collected.contains(group.points[0].id) { completed.append(group) }
            else { active.append(group) }
        }
        return completed + active + clusters.sorted { $0.y < $1.y }
    }

    private struct Cell {
        var first: Int
        var last: Int
    }

    private struct Link {
        var previous = -1
        var next = -1
    }

    // Ordered nearest-centroid search. Moving a centroid to a new cell
    // appends it after that cell's existing candidates, preserving tie order.
    static func cluster(_ points: [Catalog.Point], scale: Double) -> [MarkerGroup] {
        var groups: [MarkerGroup] = []
        var cells: [Int64: Cell] = [:]
        var links: [Link] = []
        func cell(_ coordinate: Double) -> Int { Int(floor(coordinate * scale / 60)) }
        func key(_ x: Double, _ y: Double) -> Int64 {
            markerCellKey(cell(x), cell(y))
        }
        func append(_ index: Int, to key: Int64) {
            if let cell = cells[key] {
                links[index].previous = cell.last
                links[cell.last].next = index
                cells[key]?.last = index
            } else { cells[key] = Cell(first: index, last: index) }
        }
        for point in points {
            let cx = cell(point.x), cy = cell(point.y)
            var nearest = -1
            var distance = 3600.0
            for x in (cx - 1)...(cx + 1) {
                for y in (cy - 1)...(cy + 1) {
                    var candidate = cells[markerCellKey(x, y)]?.first ?? -1
                    while candidate >= 0 {
                        let group = groups[candidate]
                        let dx = point.x - group.x, dy = point.y - group.y
                        let squared = (dx * dx + dy * dy) * scale * scale
                        if squared < distance { distance = squared; nearest = candidate }
                        candidate = links[candidate].next
                    }
                }
            }
            guard nearest >= 0 else {
                let index = groups.count
                links.append(Link())
                append(index, to: markerCellKey(cx, cy))
                groups.append(MarkerGroup(points: [point], x: point.x, y: point.y))
                continue
            }
            let oldKey = key(groups[nearest].x, groups[nearest].y)
            groups[nearest].sumX += point.x
            groups[nearest].sumY += point.y
            groups[nearest].points.append(point)
            let count = Double(groups[nearest].points.count)
            groups[nearest].x = groups[nearest].sumX / count
            groups[nearest].y = groups[nearest].sumY / count
            let newKey = key(groups[nearest].x, groups[nearest].y)
            guard newKey != oldKey else { continue }
            let link = links[nearest]
            if link.previous >= 0 { links[link.previous].next = link.next }
            if link.next >= 0 { links[link.next].previous = link.previous }
            if link.previous < 0 && link.next < 0 { cells.removeValue(forKey: oldKey) }
            else {
                if link.previous < 0 { cells[oldKey]?.first = link.next }
                if link.next < 0 { cells[oldKey]?.last = link.previous }
            }
            links[nearest] = Link()
            append(nearest, to: newKey)
        }
        return groups
    }
}

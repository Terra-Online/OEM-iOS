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
        ZStack(alignment: .topLeading) {
            MapTiles(presentation: presentation)
                .allowsHitTesting(false)
            MapOverlayGeometry(presentation: presentation)
                .allowsHitTesting(false)
            MapAnnotations(labels: labels, markers: snapshot, player: player,
                           region: region, zoom: zoom, presentation: presentation) { payload in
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
        let tier: Int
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
            let number = Int(map.layer.dropFirst(2)) ?? 0
            let tier = map.layer.hasPrefix("_b") ? -number : number
            appearance = Appearance(language: map.language, tier: tier, highlighted: map.highlighted)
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
                    offLayer: !clustered && point.tier != request.appearance.tier,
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
private struct MapTiles: View {
    @Environment(MapState.self) private var map
    @Environment(\.displayScale) private var displayScale
    @State private var imagery = TileImagery()
    let presentation: MapPresentation

    var body: some View {
        let request = imagery.requested
        ZStack(alignment: .topLeading) {
            if let request, let current = imagery.current, current.request.scene == request.scene, current.request != request {
                // Cover newly exposed areas while a new viewport is decoding.
                tiles(current.atlas, batch: current)
            }
            if let previous = imagery.previous {
                ZStack(alignment: .topLeading) {
                    layer(previous).opacity(1 - imagery.progress)
                    if let current = imagery.current {
                        layer(current).opacity(imagery.progress).blendMode(.plusLighter)
                    }
                }
                // Isolate additive blending only while two generations overlap.
                .compositingGroup()
            } else if let current = imagery.current {
                layer(current)
            }
        }
        .frame(width: presentation.size.width, height: presentation.size.height, alignment: .topLeading)
        .onAppear { imagery.connect(map: map, presentation: presentation) }
        .onChange(of: map.region + "/" + map.tileSource + "/" + map.layer) { _, _ in
            imagery.connect(map: map, presentation: presentation)
        }
        .onDisappear { imagery.disconnect() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            imagery.releaseMemory()
        }
        .task(id: request) {
            if let request { await imagery.load(request, camera: presentation.camera) }
        }
    }

    private func layer(_ batch: TileImagery.Batch) -> some View {
        // A region has its own coordinate world. Retaining its camera freezes
        // the outgoing raster instead of relocating it through the new world.
        tiles(batch.request.tiles, batch: batch)
    }

    private func tiles(_ entries: [TileRequest.Tile], batch: TileImagery.Batch) -> some View {
        TilePlane(entries: entries, images: batch.images, camera: imagery.camera(for: batch), displayScale: displayScale,
                  region: batch.request.region, presentation: presentation)
            .frame(width: presentation.size.width, height: presentation.size.height, alignment: .topLeading)
    }
}

private struct TilePlane: UIViewRepresentable {
    let entries: [TileRequest.Tile]
    let images: [String: UIImage]
    let camera: MapCamera
    let displayScale: CGFloat
    let region: String
    let presentation: MapPresentation

    func makeUIView(context: Context) -> Plane { Plane() }
    func updateUIView(_ view: Plane, context: Context) {
        let live = presentation.region == region ? presentation.camera : camera
        view.update(entries: entries, images: images, camera: live, displayScale: displayScale)
        view.connect(presentation: presentation, region: region)
    }
    static func dismantleUIView(_ view: Plane, coordinator: ()) { view.disconnect() }

    final class Plane: UIView, MapCameraSink {
        private var tiles: [String: (layer: CALayer, image: CGImage)] = [:]
        private let base = CALayer()
        private let floors = CALayer()
        private var entries: [TileRequest.Tile] = []
        private var displayScale: CGFloat = 1
        private var laidOutCamera: MapCamera?
        private var region = ""
        private weak var presentation: MapPresentation?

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

        func connect(presentation: MapPresentation, region: String) {
            self.region = region
            if self.presentation !== presentation {
                self.presentation?.remove(self)
                self.presentation = presentation
                presentation.add(self)
            }
        }
        func present(_ camera: MapCamera, region: String) {
            guard region == self.region, camera != laidOutCamera else { return }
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
        func disconnect() {
            presentation?.remove(self)
            presentation = nil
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

        @MainActor init(map: MapState, camera: MapCamera) {
            source = map.tileSource
            region = map.region
            layer = map.layer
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

    private struct Manifest: Decodable { let regions: [String: MapCoverage.Levels] }
    private static let manifests: [String: Manifest] = {
        var result: [String: Manifest] = [:]
        for source in ["clips", "satellite"] {
            let name = source == "satellite" ? "satelliteCoverage" : "tileCoverage"
            if let url = Bundle.main.url(forResource: name, withExtension: "json", subdirectory: "Assets"),
               let data = try? Data(contentsOf: url),
               let manifest = try? JSONDecoder().decode(Manifest.self, from: data) { result[source] = manifest }
        }
        return result
    }()

    init(signature: Signature) {
        self.signature = signature
        region = signature.region
        scene = "\(signature.source)/\(region)/\(signature.layer)"
        key = scene + "/" + String(signature.base.level) + (signature.floor.map { "," + String($0.level) } ?? "")
        dim = !signature.layer.isEmpty
        let coverage = Self.manifests[signature.source]?.regions[region] ?? [:]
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

@MainActor @Observable private final class TileImagery: MapCameraSink {
    struct Frame: Equatable {
        let region: String
        let camera: MapCamera
    }
    struct Batch {
        let request: TileRequest
        let images: [String: UIImage]
        let camera: MapCamera
        var atlas: [TileRequest.Tile] { request.atlas }
        var decodedBytes: Int { images.values.reduce(0) { $0 + TileImages.byteCost($1) } }
    }
    var current: Batch?
    var previous: Batch?
    var requested: TileRequest?
    var progress: Double = 1
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var decoding: Task<[String: UIImage], Never>?
    @ObservationIgnored private var transition: Task<Void, Never>?
    @ObservationIgnored private var omitPrefetch: TileRequest.Signature?
    @ObservationIgnored private var skipTransition = false
    @ObservationIgnored private var frame: Frame?
    @ObservationIgnored private var regionCameras: [String: MapCamera] = [:]
    @ObservationIgnored private weak var map: MapState?
    @ObservationIgnored private weak var presentation: MapPresentation?
    @ObservationIgnored private var pendingSignature: TileRequest.Signature?
    @ObservationIgnored private var publishingRequest = false

    func connect(map: MapState, presentation: MapPresentation) {
        self.map = map
        if self.presentation !== presentation {
            self.presentation?.remove(self)
            self.presentation = presentation
            presentation.add(self)
        } else { present(presentation.camera, region: presentation.region) }
    }

    func disconnect() {
        presentation?.remove(self)
        presentation = nil
        map = nil
        pendingSignature = nil
        generation += 1
        decoding?.cancel()
        decoding = nil
        finishTransition()
    }

    func present(_ camera: MapCamera, region: String) {
        record(Frame(region: region, camera: camera))
        guard let map, map.region == region, camera.size.width > 0, camera.size.height > 0 else { return }
        let signature = TileRequest.Signature(map: map, camera: camera)
        guard (pendingSignature ?? requested?.signature) != signature else { return }
        pendingSignature = signature
        guard !publishingRequest else { return }
        publishingRequest = true
        // Viewport callbacks can run inside a hosting layout pass. Publish only
        // the latest changed grid outside that pass, never each fractional zoom.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.publishingRequest = false
            guard let signature = self.pendingSignature else { return }
            self.pendingSignature = nil
            guard self.map?.region == signature.region, self.requested?.signature != signature else { return }
            self.decoding?.cancel()
            self.omitPrefetch = nil
            self.requested = TileRequest(signature: signature)
        }
    }

    func camera(for batch: Batch) -> MapCamera {
        regionCameras[batch.request.region] ?? batch.camera
    }

    func record(_ frame: Frame) {
        self.frame = frame
        // Camera bookkeeping must not invalidate Observable batches on every
        // scroll tick. The final frame stays available when its region departs.
        regionCameras[frame.region] = frame.camera
    }

    func load(_ request: TileRequest, camera: MapCamera) async {
        guard requested == request, !Task.isCancelled else { return }
        generation += 1
        let ticket = generation
        if let decoding {
            decoding.cancel()
            _ = await decoding.value
        }
        guard requested == request, ticket == generation, !Task.isCancelled else { return }

        let live = frame.flatMap { $0.region == request.region ? $0.camera : nil } ?? camera
        let viewport = CGRect(origin: .zero, size: live.size)
        // Shared pixel edges are rounded when displayed. Include a point of
        // overscan so fractional camera positions cannot expose a missing edge.
        let visible = request.tiles.filter {
            $0.frame(camera: live, displayScale: 1).intersects(viewport.insetBy(dx: -1, dy: -1))
        }
        var paths = Set(visible.map(\.path))
        let remaining = (request.tiles + request.atlas).filter { paths.insert($0.path).inserted }

        var images: [String: UIImage] = [:]
        let sameKey = current?.request.key == request.key
        for tile in visible {
            if let image = reusableImage(tile, for: request) { images[tile.path] = image }
        }
        // Retain ready neighbours during a pan. For scene changes keep the
        // overlapping planes small until their dissolve has finished.
        if sameKey && previous == nil {
            for tile in remaining {
                if let image = reusableImage(tile, for: request) { images[tile.path] = image }
            }
        }
        let missing = visible.filter { images[$0.path] == nil }
        if !missing.isEmpty {
            guard let loaded = await decode(missing, request: request, ticket: ticket, cacheResult: true) else { return }
            images.merge(loaded) { _, new in new }
        }
        promote(Batch(request: request, images: images, camera: live))

        if let transition { await transition.value }
        guard requested == request, ticket == generation, !Task.isCancelled else { return }
        guard omitPrefetch != request.signature else { return }
        let before = images.count
        let deferred = remaining.filter { tile in
            if images[tile.path] == nil { images[tile.path] = reusableImage(tile, for: request) }
            return images[tile.path] == nil
        }
        if !deferred.isEmpty {
            guard let loaded = await decode(deferred, request: request, ticket: ticket, cacheResult: false) else { return }
            images.merge(loaded) { _, new in new }
        }
        if images.count != before { current = Batch(request: request, images: images, camera: live) }
    }

    private func reusableImage(_ tile: TileRequest.Tile, for request: TileRequest) -> UIImage? {
        if let current, (!tile.isBase || current.request.dim == request.dim),
           let image = current.images[tile.path] { return image }
        return TileImages.cached(path: tile.path, dim: request.dim && tile.isBase)
    }

    private func decode(_ tiles: [TileRequest.Tile], request: TileRequest, ticket: Int, cacheResult: Bool) async -> [String: UIImage]? {
        let worker = Task.detached(priority: .userInitiated) {
            var images: [String: UIImage] = [:]
            let workers = min(4, tiles.count)
            await withTaskGroup(of: [String: UIImage].self) { group in
                for lane in 0..<workers {
                    group.addTask {
                        var decoded: [String: UIImage] = [:]
                        for index in stride(from: lane, to: tiles.count, by: workers) {
                            guard !Task.isCancelled else { break }
                            let tile = tiles[index]
                            decoded[tile.path] = TileImages.load(path: tile.path, dim: request.dim && tile.isBase, cacheResult: cacheResult)
                        }
                        return decoded
                    }
                }
                for await decoded in group { images.merge(decoded) { first, _ in first } }
            }
            return images
        }
        decoding = worker
        let loaded = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        guard ticket == generation else { return nil }
        decoding = nil
        guard requested == request, !Task.isCancelled, !worker.isCancelled else { return nil }
        return loaded
    }

    func releaseMemory() {
        finishTransition()
        omitPrefetch = requested?.signature
        if requested == current?.request {
            generation += 1
            decoding?.cancel()
            decoding = nil
        }
        skipTransition = requested != current?.request
        TileImages.cache.removeAllObjects()
        if let batch = current {
            let compact = visibleBatch(batch)
            if compact.images.count < batch.images.count { current = compact }
        }
    }

    private func visibleBatch(_ batch: Batch) -> Batch {
        let camera = camera(for: batch)
        let viewport = CGRect(origin: .zero, size: camera.size).insetBy(dx: -1, dy: -1)
        var images: [String: UIImage] = [:]
        for tile in batch.request.tiles where tile.frame(camera: camera, displayScale: 1).intersects(viewport) {
            images[tile.path] = batch.images[tile.path]
        }
        return Batch(request: batch.request, images: images, camera: camera)
    }

    private func finishTransition() {
        transition?.cancel()
        transition = nil
        guard previous != nil else { return }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            previous = nil
            progress = 1
        }
    }

    private func promote(_ batch: Batch) {
        if previous != nil, current?.request.key != batch.request.key { finishTransition() }
        let old = current
        current = batch
        let shouldAnimate = !skipTransition && !UIAccessibility.isReduceMotionEnabled
        skipTransition = false
        guard shouldAnimate, let old, old.request.key != batch.request.key else { return }
        // Only the outgoing visible tiles participate in the dissolve. Its
        // safety margin and coarse fallback need not count against the overlap.
        let outgoing = visibleBatch(old)
        let additionalBytes = outgoing.images.reduce(0) { bytes, entry in
            bytes + (batch.images[entry.key] === entry.value ? 0 : TileImages.byteCost(entry.value))
        }
        guard batch.decodedBytes + additionalBytes <= TileImages.overlapLimit else { return }
        previous = outgoing
        progress = 0
        let duration = old.request.region != batch.request.region ? 0.10
            : old.request.scene == batch.request.scene ? 0.08 : 0.20
        transition = Task { [weak self] in
            // Publish the zero-opacity replacement before starting its animation.
            await Task.yield()
            guard !Task.isCancelled else { return }
            withAnimation(.timingCurve(0.4, 0, 0.2, 1, duration: duration)) { self?.progress = 1 }
            do { try await Task.sleep(for: .seconds(duration)) }
            catch { return }
            guard !Task.isCancelled else { return }
            self?.previous = nil
            self?.transition = nil
        }
    }
}


// Retain display-prepared tiles so revisiting a viewport does not repeat WebP preparation.
private enum TileImages {
    static let overlapLimit = (OEMResources.hasLimitedMemory ? 48 : 64) * 1024 * 1024

    static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = (OEMResources.hasLimitedMemory ? 32 : 48) * 1024 * 1024
        return cache
    }()

    private static func key(_ path: String, dim: Bool) -> NSString {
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

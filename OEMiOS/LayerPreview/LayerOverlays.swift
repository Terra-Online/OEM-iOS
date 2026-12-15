import UIKit
import simd

struct LayerOverlayState: Equatable {
    let language: String
    let selected, collected, highlighted: Set<String>
    let active: String?
    let dark, labels, hideCompleted: Bool
    let tier: Int?
    let slice: Float?

    @MainActor init(map: MapState, input: LayerMetalView, dark: Bool, arrival: Bool = false) {
        language = map.language
        selected = map.selected
        collected = map.collected
        highlighted = map.highlighted
        active = input.focusPointID ?? map.detail?.id
        labels = map.labelsEnabled
        hideCompleted = map.hideCompleted
        self.dark = dark || input.mode == .dial
        tier = arrival ? nil : input.floor
        slice = arrival ? nil : input.elevationSlice
    }
}

struct LayerSprite {
    var world: SIMD4<Float>
    var rect: SIMD4<Float>
    var slot: UInt32
    var opacity: Float
    var padding = SIMD2<Float>.zero
}

final class LayerOverlays: UIView {
    enum Target {
        case region(String, String, String)
        case portal(LayerPortal)
        case label(tier: Int?, floorID: Int, place: SIMD3<Float>?)
        case point(String)
    }
    private struct Caption {
        let id: String
        let world: SIMD3<Float>
        let bearing: SIMD3<Float>?
        let target: Target
        let title: String
        let paintOrder: Int
        var label: LayerCaptionView?
        var arrow: LayerPortalArrow?
        let portal: Bool
        let priority: Float
        var hit = CGRect.null
    }
    private struct Marker {
        let order: Int
        let point: String
        let world: SIMD3<Float>
        let art: MarkerArt
        let selection: UInt32?
        let pinned: Bool
        var hit = CGRect.null
    }

    private struct MarkerArt {
        let rect: CGRect
        let spriteRect: SIMD4<Float>
        let base: UInt32
        let sub: UInt32?
    }

    private struct ArtKey: Hashable {
        let type: String
        let completed: Bool
    }

    private struct AreaIndex {
        let tiers: [Int: Int]
        let points: [Int]
        let indexByID: [String: Int]
        var floorCenters = [Int: SIMD3<Float>]()
    }

    private(set) var sprites = [LayerSprite]()
    private var captions = [Caption]()
    private var markers = [Marker]()
    private var highlightedIndex: Int?
    private var markerGrid = MarkerGrid()
    private var obstacles = [CGRect]()
    private var placement = PortalPlacement()
    private var areas = [AreaIndex]()
    private var itemByID = [String: Catalog.Item]()
    private var levels = [String]()
    private var mode: LayerRenderMode?
    private weak var owner: MapState?
    private var previous: LayerOverlayState?
    private let artwork = LayerCaptionView.ArtworkCache()
    private var projectedMatrix: simd_float4x4?
    private var settleTimer: Timer?
    @MainActor private final class CaptionRefresh {
        private var queued = [LayerOverlays]()
        private var link: CADisplayLink?

        func schedule(_ overlay: LayerOverlays) {
            if !queued.contains(where: { $0 === overlay }) { queued.append(overlay) }
            guard link == nil else { return }
            let link = CADisplayLink(target: self, selector: #selector(advance))
            OEMDisplayRefresh.configure(link, for: overlay)
            link.add(to: .main, forMode: .common)
            self.link = link
        }

        @objc private func advance() {
            var remaining = 2
            let deadline = CACurrentMediaTime() + 0.001
            // Share the allowance between the source, staged destination and detached trees.
            for _ in 0..<queued.count {
                guard remaining > 0, remaining == 2 || CACurrentMediaTime() < deadline else { break }
                let overlay = queued.removeFirst()
                if overlay.advanceCaptions(remaining: &remaining, deadline: deadline) { queued.append(overlay) }
            }
            if queued.isEmpty { stop() }
        }

        func dispose() {
            let pending = queued
            stop()
            for overlay in pending {
                for view in overlay.retired { view.removeFromSuperview() }
                overlay.retired.removeAll()
                if overlay.retiring { overlay.removeFromSuperview() }
            }
        }

        private func stop() {
            link?.invalidate()
            link = nil
            queued.removeAll()
        }
    }

    private var refresh = CaptionRefresh()
    private var retiring = false
    private var parked = false
    private var visibleCaptionsReady = false
    private var readiness: CheckedContinuation<Void, Never>?
    private weak var projectedCamera: LayerCamera?
    private var baseObstacleCount = 0
    private var retired = [UIView]()
    private var needsMarkerBuild = true
    private var artworkScale: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isOpaque = false
        backgroundColor = .clear
        artwork.didRender = { [weak self] in self?.scheduleCaptionWork() }
        NotificationCenter.default.addObserver(self, selector: #selector(trimCaptions),
                                               name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    private func scheduleCaptionWork() {
        refresh.schedule(self)
    }

    private func advanceCaptions(remaining: inout Int, deadline: CFTimeInterval) -> Bool {
        while remaining > 0, remaining == 2 || CACurrentMediaTime() < deadline, let view = retired.popLast() {
            view.removeFromSuperview()
            remaining -= 1
        }
        if retiring && retired.isEmpty { removeFromSuperview() }
        let more = projectedCamera.map {
            projectCaptions(camera: $0, remaining: &remaining, deadline: deadline)
        } ?? false
        return more || !retired.isEmpty
    }

    func arrivalSurface(frame: CGRect) -> LayerOverlays {
        let next = LayerOverlays(frame: frame)
        next.refresh = refresh
        next.isHidden = true
        return next
    }

    // One return surface per canvas. The artwork cache is discarded while parked.
    func parkForReturn() -> Bool {
        guard mode == .region, captions.count <= 48, retired.isEmpty,
              captions.reduce(0, { $0 + ($1.label?.bitmapBytes ?? 0) }) <= 3 * 1024 * 1024 else { return false }
        parked = true
        isHidden = true
        highlight(at: nil)
        projectedCamera = nil
        projectedMatrix = nil
        settleTimer?.invalidate()
        if settleTimer != nil { settled() }
        artwork.clear()
        markers.removeAll()
        sprites.removeAll()
        needsMarkerBuild = true
        return true
    }

    func resumeReturn(to level: String, map: MapState) -> Bool {
        guard parked, owner === map, levels == [level] else { return false }
        parked = false
        alpha = 1
        return true
    }

    func waitForVisibleCaptions() async {
        if !visibleCaptionsReady && !retiring {
            await withCheckedContinuation { readiness = $0 }
        }
    }

    @objc private func trimCaptions() {
        if parked {
            retireFromCanvas()
            return
        }
        artwork.clear()
        for i in captions.indices where captions[i].hit.isNull && captions[i].label != nil {
            retire(captions[i])
            captions[i].label = nil
            captions[i].arrow = nil
        }
        if projectedCamera != nil || !retired.isEmpty { scheduleCaptionWork() }
    }

    func dispose() {
        clear()
        refresh.dispose()
    }

    private func retire(_ caption: Caption) {
        for view in [caption.arrow as UIView?, caption.label as UIView?].compactMap({ $0 }) {
            if !retiring && !view.isHidden { view.isHidden = true }
            retired.append(view)
        }
    }

    func retireFromCanvas() {
        // Hide atomically and detach the root after its blur and text subviews have drained.
        parked = false
        retiring = true
        isHidden = true
        clear()
        if retired.isEmpty { removeFromSuperview() }
    }

    func clear() {
        settleTimer?.invalidate()
        settleTimer = nil
        projectedMatrix = nil
        highlightedIndex = nil
        projectedCamera = nil
        visibleCaptionsReady = false
        readiness?.resume()
        readiness = nil
        for caption in captions { retire(caption) }
        if !retired.isEmpty { scheduleCaptionWork() }
        captions.removeAll()
        markers.removeAll()
        sprites.removeAll()
        markerGrid = MarkerGrid()
        placement = PortalPlacement()
        obstacles.removeAll()
        areas.removeAll()
        itemByID.removeAll()
        levels.removeAll()
        mode = nil
        previous = nil
        owner = nil
        artwork.clear()
        needsMarkerBuild = true
    }

    func prepare(input: LayerMetalView, data: LayerGraphics.Prepared, map: MapState, state: LayerOverlayState,
                 atlas: () -> MarkerAtlas) {
        configure(scenes: input.scenes, mode: input.mode, map: map)
        // A staged surface already has caption hits. Markers first become active at adoption.
        let arrivalCamera = needsMarkerBuild ? projectedCamera : nil
        let scopeChanged = previous == nil || previous?.tier != state.tier || previous?.slice != state.slice
        let appearanceChanged = previous?.language != state.language || previous?.dark != state.dark
        if scopeChanged || appearanceChanged || previous?.labels != state.labels {
            prepareCaptions(scenes: input.scenes, mode: input.mode, data: data, map: map, state: state, reuse: !appearanceChanged)
        }
        if input.mode == .region {
            if let previous, !needsMarkerBuild, !scopeChanged, previous.selected == state.selected,
               previous.hideCompleted == state.hideCompleted {
                var changed = previous.collected.symmetricDifference(state.collected)
                changed.formUnion(previous.highlighted.symmetricDifference(state.highlighted))
                if previous.active != state.active {
                    if let id = previous.active { changed.insert(id) }
                    if let id = state.active { changed.insert(id) }
                }
                if !changed.isEmpty {
                    prepareMarkers(input: input, frame: data.frame, map: map, state: state, atlas: atlas, changed: changed)
                }
            } else {
                prepareMarkers(input: input, frame: data.frame, map: map, state: state, atlas: atlas)
            }
        }
        needsMarkerBuild = false
        previous = state
        if let arrivalCamera, !markers.isEmpty {
            project(camera: arrivalCamera, hud: input.hudObstacles.map { convert($0, from: nil) })
        }
    }

    static func portalTitle(_ portal: LayerPortal, map: MapState) -> String {
        func name(_ values: [String: String]) -> String { values[map.language] ?? values["en-US"] ?? values.values.first ?? "" }
        let explicit = name(portal.names)
        if !explicit.isEmpty { return explicit }
        if let area = map.catalog.regions[portal.regionKey]?.areas?.first(where: { $0.id == portal.subregion }) {
            return map.subregionTitle(area, in: portal.regionKey)
        }
        return LayerSceneStore.bundled?.destinations.first { $0.level == portal.target }.map { name($0.names) } ?? portal.subregion
    }

    private func configure(scenes: [LayerSceneData], mode newMode: LayerRenderMode, map: MapState) {
        if mode != newMode || owner !== map || !levels.elementsEqual(scenes.lazy.map(\.level)) {
            clear()
            levels = scenes.map(\.level)
            mode = newMode
            owner = map
            if newMode == .region {
                itemByID = Dictionary(uniqueKeysWithValues: map.catalog.items.map { ($0.id, $0) })
                areas = scenes.map { area in
                    let points = map.catalog.points[area.regionKey] ?? []
                    let anchored = points.indices.filter { area.points[points[$0].id] != nil }
                    return AreaIndex(tiers: Dictionary(uniqueKeysWithValues: area.floors.map { ($0.id, $0.number) }),
                                     points: anchored,
                                     indexByID: Dictionary(uniqueKeysWithValues: anchored.map { (points[$0].id, $0) }))
                }
            }
        }
    }

    @discardableResult
    func prepareArrival(scene: LayerSceneData, data: LayerGraphics.Prepared, camera: LayerCamera,
                        map: MapState, state: LayerOverlayState, hud: [CGRect]) -> Bool {
        configure(scenes: [scene], mode: .region, map: map)
        let appearanceChanged = previous?.language != state.language || previous?.dark != state.dark
        if appearanceChanged || previous?.labels != state.labels || previous?.tier != state.tier || previous?.slice != state.slice {
            prepareCaptions(scenes: [scene], mode: .region, data: data, map: map, state: state, reuse: !appearanceChanged)
        }
        previous = state
        project(camera: camera, hud: hud)
        return visibleCaptionsReady
    }

    private func prepareCaptions(scenes: [LayerSceneData], mode: LayerRenderMode, data: LayerGraphics.Prepared, map: MapState,
                                 state: LayerOverlayState, reuse: Bool) {
        let frame = data.frame
        let highlighted = highlightedIndex.flatMap { captions[$0].label }
        highlightedIndex = nil
        var remaining = Dictionary(uniqueKeysWithValues: captions.map { ($0.id, $0) })
        captions.removeAll(keepingCapacity: true)
        func add(_ id: String, _ title: String, at position: SIMD3<Float>, portal: Bool,
                 bearing: SIMD3<Float>? = nil, priority: Float, target: Target) {
            guard !title.isEmpty else { return }
            let old = reuse ? remaining.removeValue(forKey: id) : nil
            captions.append(Caption(id: id, world: position, bearing: bearing, target: target,
                title: title, paintOrder: captions.count, label: old?.label, arrow: old?.arrow,
                portal: portal, priority: priority, hit: old?.hit ?? .null))
        }
        func name(_ names: [String:String]) -> String {
            names[state.language] ?? names["en-US"] ?? names["zh-CN"] ?? ""
        }
        for (index, area) in scenes.enumerated() {
            if mode != .region {
                let scope = area.framingBounds(mode: mode)
                var anchor = frame.world((scope.min + scope.max) / 2)
                anchor.y = frame.world(scope.max).y + (mode == .dial ? 0 : 55)
                add("area/\(index)", name(area.names), at: anchor, portal: true, priority: area.boundsMax.x - area.boundsMin.x, target: .region(area.regionKey, area.subregion, area.level))
                continue
            }
            let tiers = areas[index].tiers
            let halfBand = max(8, min(30, (area.elevation.y - area.elevation.x) * 0.06))
            var sliceFloors = Set<Int>()
            if let value = state.slice {
                for batch in data.batches where batch.area == index && batch.track == nil {
                    if let floor = batch.geometry.floor, floor > 0,
                       batch.percentile.x <= value + halfBand, batch.percentile.y >= value - halfBand {
                        sliceFloors.insert(floor)
                    }
                }
            }
            func visible(_ floor: Int, y: Float) -> Bool {
                if let value = state.slice { return floor == 0 ? abs(y - value) <= halfBand : sliceFloors.contains(floor) }
                return (tiers[floor] ?? 0) == (state.tier ?? 0)
            }
            if state.labels {
                let shown = area.labels.filter { visible($0.floor, y: $0.position.y) }
                for label in shown {
                    let world = frame.world(label.position + SIMD3(0,1.4,0))
                    let title = label.site.flatMap { map.layerSiteName($0, region: area.regionKey, subregion: area.subregion) }
                    add("label/\(index)/\(label.id)", title ?? name(label.names), at: world, portal: false, priority: state.tier == nil ? 10 : 40, target: .label(tier: tiers[label.floor], floorID: label.floor, place: frame.world(label.position)))
                }
                for level in area.floors where !level.names.isEmpty && (state.slice != nil || state.tier == nil || level.number == state.tier)
                    && !shown.contains(where: { $0.names == level.names }) {
                    if areas[index].floorCenters[level.id] == nil,
                       let mesh = area.meshes.first(where: { $0.floor == level.id }), !mesh.positions.isEmpty {
                        if let bounds = mesh.bounds {
                            areas[index].floorCenters[level.id] = (bounds.min + bounds.max) / 2
                        } else if let first = mesh.positions.first {
                            var lo = first, hi = first
                            for p in mesh.positions { lo = simd_min(lo, p); hi = simd_max(hi, p) }
                            areas[index].floorCenters[level.id] = (lo + hi) / 2
                        }
                    }
                    guard let center = areas[index].floorCenters[level.id] else { continue }
                    if state.slice != nil, !visible(level.id, y: center.y) { continue }
                    let world = frame.world(center)
                    add("floor/\(index)/\(level.id)", name(level.names), at: world, portal: false, priority: state.tier == level.number ? 60 : 5, target: .label(tier: level.number, floorID: level.id, place: nil))
                }
            }
            for portal in area.portals where visible(portal.floor, y: portal.position.y) {
                let title = Self.portalTitle(portal, map: map)
                add("portal/\(index)/\(portal.id)", title, at: frame.world(portal.position), portal: true,
                    bearing: SIMD3(portal.bearing.y, 0, portal.bearing.x), priority: 1000,
                    target: .portal(portal))
            }
        }
        for stale in remaining.values { retire(stale) }
        if !retired.isEmpty { scheduleCaptionWork() }
        captions.sort { $0.priority > $1.priority }
        if let highlighted { highlightedIndex = captions.firstIndex { $0.label === highlighted } }
    }

    private func prepareMarkers(input: LayerMetalView, frame: LayerWorldFrame, map: MapState,
                                state: LayerOverlayState, atlas: () -> MarkerAtlas, changed: Set<String>? = nil) {
        if let changed { markers.removeAll { changed.contains($0.point) } }
        else { markers.removeAll(keepingCapacity: true) }
        var art = [ArtKey: MarkerArt]()
        var pinned = [Marker]()
        var selection: UInt32?
        var areaOffset = 0
        for (index, area) in input.scenes.enumerated() {
            let points = map.catalog.points[area.regionKey] ?? []
            let halfBand = max(8, min(30, (area.elevation.y - area.elevation.x) * 0.06))
            // Retain the catalog's painting/hit order for a single changed pin as well as a full rebuild.
            let indices = changed.map { ids in ids.compactMap { areas[index].indexByID[$0] }.sorted() } ?? areas[index].points
            for j in indices {
                let point = points[j]
                let active = state.active == point.id
                if !active && (!state.selected.contains(point.type) || state.hideCompleted && state.collected.contains(point.id)) { continue }
                guard let anchor = area.points[point.id] else { continue }
                if let slice = state.slice, abs(anchor.position.y - slice) > halfBand { continue }
                if let tier = state.tier, (areas[index].tiers[anchor.floor] ?? 0) != tier, !active { continue }
                let key = ArtKey(type: point.type, completed: state.collected.contains(point.id))
                let artwork: MarkerArt
                if let cached = art[key] {
                    artwork = cached
                } else {
                    guard let item = itemByID[point.type] else { continue }
                    let image = item.subIcon == nil ? item.icon : point.type
                    let slot: MarkerAtlas.Key = item.noFrame ? .image(image, sub: false, contain: true)
                        : key.completed ? .completedMarker(image: image, offLayer: false) : .staticMarker(image: image)
                    let rect = item.noFrame ? CGRect(x: -25, y: -25, width: 50, height: 50) : MarkerAtlas.pinBounds
                    let atlas = atlas()
                    artwork = MarkerArt(rect: rect, spriteRect: SIMD4(Float(rect.minX), Float(rect.minY), Float(rect.width), Float(rect.height)),
                        base: atlas.register(slot), sub: item.subIcon.map { atlas.register(.image($0, sub: true, contain: true)) })
                    art[key] = artwork
                }
                let selected = active || state.highlighted.contains(point.id)
                if selection == nil, selected { selection = atlas().register(.selection) }
                let marker = Marker(order: areaOffset + j, point: point.id, world: frame.world(anchor.position), art: artwork, selection: selected ? selection : nil, pinned: active)
                if active { pinned.append(marker) } else { markers.append(marker) }
            }
            areaOffset += points.count
        }
        markers.append(contentsOf: pinned)
        if changed != nil {
            markers.sort { lhs, rhs in
                lhs.pinned == rhs.pinned ? lhs.order < rhs.order : !lhs.pinned
            }
        }
    }

    private func updateShadowCaching(matrix: simd_float4x4) {
        defer { projectedMatrix = matrix }
        guard mode == .region, previous?.labels == true, let projectedMatrix,
              !simd_equal(projectedMatrix, matrix) else { return }
        // Keep the foreground glyph on its original layer at every subpixel position.
        // One nonrepeating timer also handles flight, scroll wheels and programmatic moves.
        let deadline = Date(timeIntervalSinceNow: 0.075)
        if let settleTimer { settleTimer.fireDate = deadline; return }
        for entry in captions where !entry.portal { entry.label?.setMoving(true) }
        let timer = Timer(fireAt: deadline, interval: 0, target: self, selector: #selector(settled), userInfo: nil, repeats: false)
        settleTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @objc private func settled() {
        settleTimer = nil
        for entry in captions where !entry.portal { entry.label?.setMoving(false) }
    }

    func project(camera: LayerCamera, hud: [CGRect] = []) {
        updateShadowCaching(matrix: camera.matrix)
        let viewport = bounds.insetBy(dx: -50, dy: -20)
        sprites.removeAll(keepingCapacity: true)
        obstacles.removeAll(keepingCapacity: true)
        obstacles.append(contentsOf: hud)
        if !markers.isEmpty { markerGrid.reset(viewport: viewport) }
        for i in markers.indices {
            let marker = markers[i]
            guard let p = camera.project(marker.world), viewport.contains(p) else { markers[i].hit = .null; continue }
            let rect = marker.art.rect.offsetBy(dx: p.x, dy: p.y)
            let overlap = !marker.pinned && markerGrid.contains(p)
            markerGrid.insert(rect.insetBy(dx: rect.width * 0.25, dy: rect.height * 0.25))
            markers[i].hit = rect
            if marker.pinned { obstacles.append(rect) }
            let world = SIMD4(marker.world, 1)
            let opacity: Float = overlap ? 0.42 : 1
            sprites.append(LayerSprite(world: world, rect: marker.art.spriteRect, slot: marker.art.base, opacity: opacity))
            if let sub = marker.art.sub {
                sprites.append(LayerSprite(world: world, rect: SIMD4(-20, -35, 40, 40), slot: sub, opacity: opacity))
            }
            if let selection = marker.selection {
                sprites.append(LayerSprite(world: world, rect: SIMD4(-15, -30, 30, 30), slot: selection, opacity: opacity))
            }
        }
        projectedCamera = camera
        baseObstacleCount = obstacles.count
        var remaining = 0
        if projectCaptions(camera: camera, remaining: &remaining, deadline: 0) { scheduleCaptionWork() }
    }

    private func install(_ image: LayerCaptionView.Artwork, at index: Int, dark: Bool) -> LayerCaptionView {
        let entry = captions[index]
        let label = LayerCaptionView(artwork: image, portal: entry.portal, dark: dark, dial: mode == .dial)
        let arrow = entry.portal ? LayerPortalArrow(dark: dark) : nil
        // Projection is priority-ordered; UIKit must retain the original scene paint order.
        let next = captions.lazy.filter { $0.paintOrder > entry.paintOrder && $0.label != nil }
            .min { $0.paintOrder < $1.paintOrder }
        let sibling = (next?.arrow as UIView?) ?? next?.label
        if let sibling {
            if let arrow { insertSubview(arrow, belowSubview: sibling) }
            insertSubview(label, belowSubview: sibling)
        } else {
            if let arrow { addSubview(arrow) }
            addSubview(label)
        }
        if !entry.portal && settleTimer != nil { label.setMoving(true) }
        captions[index].label = label
        captions[index].arrow = arrow
        return label
    }

    private func projectCaptions(camera: LayerCamera, remaining: inout Int, deadline: CFTimeInterval) -> Bool {
        guard let state = previous else { return false }
        let viewport = bounds.insetBy(dx: -50, dy: -20)
        let scale = max(1, traitCollection.displayScale)
        if scale != artworkScale {
            if artworkScale > 0 {
                artwork.clear()
                for i in captions.indices {
                    retire(captions[i])
                    captions[i].label = nil
                    captions[i].arrow = nil
                    captions[i].hit = .null
                }
                highlightedIndex = nil
            }
            artworkScale = scale
        }
        obstacles.removeLast(obstacles.count - baseObstacleCount)
        let travel: CGFloat = UIAccessibility.isReduceMotionEnabled ? 0 : 8
        visibleCaptionsReady = true
        var more = false
        for i in captions.indices {
            let entry = captions[i]
            guard let point = camera.project(entry.world), viewport.contains(point) else {
                hideCaption(at: i)
                continue
            }
            let label: LayerCaptionView
            if let existing = entry.label {
                label = existing
            } else {
                guard let image = artwork.image(title: entry.title, portal: entry.portal, language: state.language, scale: scale) else {
                    visibleCaptionsReady = false
                    continue
                }
                guard remaining > 0, remaining == 2 || CACurrentMediaTime() < deadline else {
                    visibleCaptionsReady = false
                    more = true
                    continue
                }
                label = install(image, at: i, dark: state.dark)
                remaining -= 1
            }
            let arrow = captions[i].arrow
            let size = label.bounds.size
            var rect = CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height)
            if entry.portal {
                if let bearing = entry.bearing {
                    let axes = camera.portalAxes(bearing)
                    if let arrow {
                        if arrow.transform != axes { arrow.transform = axes }
                        if arrow.center != point { arrow.center = point }
                    }
                    let height = max(24, 48 * abs(axes.b) + 24 * abs(axes.d))
                    rect.origin.y = point.y + 16 + (height - 24) / 2 + max(0, axes.b) * travel
                } else {
                    // WorldCanvas centers the complete arrow-slot + plate group.
                    rect.origin.y += 14
                }
                if entry.bearing == nil {
                    let collision = obstacles.contains { $0.intersects(rect.insetBy(dx: 1, dy: 1)) }
                    if collision || rect.minX < 8 || rect.maxX > bounds.width - 8 {
                        hideCaption(at: i)
                        continue
                    }
                }
                if entry.bearing != nil {
                    rect = placement.frame(rect, bounds: bounds, obstacles: obstacles)
                }
                obstacles.append(rect)
            }
            // Atlos keeps regional place names at their projected world coordinates.
            if label.isHidden { label.isHidden = false }
            if entry.hit != rect { label.frame = rect }
            if let arrow {
                if entry.bearing == nil {
                    let center = CGPoint(x: rect.midX, y: rect.minY - 16)
                    if arrow.center != center { arrow.center = center }
                }
                if arrow.isHidden { arrow.isHidden = false }
            }
            captions[i].hit = rect
        }
        if visibleCaptionsReady {
            readiness?.resume()
            readiness = nil
        }
        return more || !retired.isEmpty
    }

    private func hideCaption(at index: Int) {
        let entry = captions[index]
        if let label = entry.label, !label.isHidden { label.isHidden = true }
        if let arrow = entry.arrow, !arrow.isHidden { arrow.isHidden = true }
        captions[index].hit = .null
    }

    private func captionIndex(at point: CGPoint, portal: Bool) -> Int? {
        captions.indices.reversed().first { index in
            let entry = captions[index]
            guard entry.portal == portal, !entry.hit.isNull else { return false }
            if entry.hit.contains(point) { return true }
            guard let arrow = entry.arrow else { return false }
            let slot = CGRect(x: arrow.center.x - 24, y: arrow.center.y - 12, width: 48, height: 24)
            return slot.contains(point) || arrow.bounds.contains(arrow.convert(point, from: self))
        }
    }

    func highlight(at point: CGPoint?) {
        let next = point.flatMap { captionIndex(at: $0, portal: true) ?? captionIndex(at: $0, portal: false) }
        guard next != highlightedIndex else { return }
        if let old = highlightedIndex {
            captions[old].label?.highlight(false)
            captions[old].arrow?.highlight(false)
        }
        highlightedIndex = next
        if let next {
            captions[next].label?.highlight(true)
            captions[next].arrow?.highlight(true)
        }
    }

    func directTarget(at point: CGPoint) -> Target? {
        if let index = captionIndex(at: point, portal: true) { return captions[index].target }
        guard !markers.contains(where: { $0.hit.contains(point) }) else { return nil }
        return captionIndex(at: point, portal: false).map { captions[$0].target }
    }

    func target(at point: CGPoint, terrain: SIMD3<Float>?, camera: LayerCamera) -> Target? {
        if let index = captionIndex(at: point, portal: true) { return captions[index].target }
        let terrainDepth = terrain.map { position in
            let clip = camera.matrix * SIMD4(position, 1)
            return clip.z / clip.w
        }
        for marker in markers.reversed() where marker.hit.contains(point) {
            if let terrainDepth {
                let depth = camera.matrix * SIMD4(marker.world, 1)
                if depth.z / depth.w > terrainDepth + 0.0003 { continue }
            }
            return .point(marker.point)
        }
        return captionIndex(at: point, portal: false).map { captions[$0].target }
    }
}

/// Cleared in place for each projection. Each inset marker is smaller than one
/// cell and occupies at most four lists. The narrow test is still CGRect.contains.
private struct MarkerGrid {
    private struct Entry {
        let rect: CGRect
        let next: Int
    }
    private let cell: CGFloat = 32
    private var origin = CGPoint.zero
    private var columns = 0
    private var rows = 0
    private var heads = [Int]()
    private var entries = [Entry]()

    mutating func reset(viewport: CGRect) {
        origin = viewport.origin
        columns = max(1, Int(ceil(viewport.width / cell)))
        rows = max(1, Int(ceil(viewport.height / cell)))
        if heads.count != columns * rows {
            heads = Array(repeating: -1, count: columns * rows)
        } else {
            heads.withUnsafeMutableBufferPointer { $0.update(repeating: -1) }
        }
        entries.removeAll(keepingCapacity: true)
    }

    private func column(_ x: CGFloat) -> Int { min(columns - 1, max(0, Int((x - origin.x) / cell))) }
    private func row(_ y: CGFloat) -> Int { min(rows - 1, max(0, Int((y - origin.y) / cell))) }

    func contains(_ p: CGPoint) -> Bool {
        var index = heads[row(p.y) * columns + column(p.x)]
        while index >= 0 {
            let entry = entries[index]
            if entry.rect.contains(p) { return true }
            index = entry.next
        }
        return false
    }

    mutating func insert(_ rect: CGRect) {
        let left = column(rect.minX), right = column(rect.maxX)
        for y in row(rect.minY)...row(rect.maxY) {
            for x in left...right {
                let bucket = y * columns + x
                entries.append(Entry(rect: rect, next: heads[bucket]))
                heads[bucket] = entries.count - 1
            }
        }
    }
}

private struct PortalPlacement {
    private struct Row {
        let y: CGFloat
        let order: Int
    }
    private var barriers = [CGRect]()
    private var columns = [CGFloat]()
    private var rows = [Row]()

    mutating func frame(_ anchor: CGRect, bounds: CGRect, obstacles: [CGRect]) -> CGRect {
        let visible = bounds.insetBy(dx: 4, dy: 4)
        let width = anchor.width, height = anchor.height
        var original = anchor
        original.origin.x = min(max(visible.minX, anchor.minX), visible.maxX - width)
        original.origin.y = min(max(visible.minY, anchor.minY), visible.maxY - height)
        barriers.removeAll(keepingCapacity: true)
        var covered = false
        for obstacle in obstacles where !obstacle.isNull && obstacle.intersects(bounds) {
            let barrier = obstacle.insetBy(dx: -4, dy: -4)
            barriers.append(barrier)
            if barrier.intersects(original) { covered = true }
        }
        guard covered else { return original }

        columns.removeAll(keepingCapacity: true)
        rows.removeAll(keepingCapacity: true)
        func addColumn(_ x: CGFloat) {
            if x >= visible.minX && x + width <= visible.maxX { columns.append(x) }
        }
        func addRow(_ y: CGFloat) {
            if y >= visible.minY && y + height <= visible.maxY {
                rows.append(Row(y: y, order: rows.count))
            }
        }
        addColumn(original.minX)
        addColumn(visible.minX)
        addColumn(visible.maxX - width)
        addRow(original.minY)
        addRow(visible.minY)
        addRow(visible.maxY - height)
        for barrier in barriers {
            addColumn(barrier.maxX)
            addColumn(barrier.minX - width)
            addRow(barrier.maxY)
            addRow(barrier.minY - height)
        }

        // Sweep ascending Y once per column. A row is blocked iff a barrier
        // in this column starts before its bottom and ends after its top.
        // Preserve original (column, row) order when candidates tie.
        rows.sort { $0.y < $1.y }
        barriers.sort { $0.minY < $1.minY }
        var best = original, cost = CGFloat.infinity
        for x in columns {
            let dx = x - anchor.minX
            let horizontal = 1.35 * dx * dx
            guard horizontal < cost else { continue }
            var cursor = 0, bottom = -CGFloat.infinity
            var rowOrder = Int.max
            let previousCost = cost
            for row in rows {
                let y = row.y
                let dy = y - anchor.minY
                let score = horizontal + dy * dy
                guard score < cost || (score == cost && cost < previousCost && row.order < rowOrder) else { continue }
                while cursor < barriers.count, barriers[cursor].minY < y + height {
                    let barrier = barriers[cursor]
                    if barrier.minX < x + width && barrier.maxX > x { bottom = max(bottom, barrier.maxY) }
                    cursor += 1
                }
                if bottom <= y {
                    best = CGRect(x: x, y: y, width: width, height: height)
                    cost = score
                    rowOrder = row.order
                }
            }
        }
        return best
    }
}

import SwiftUI

struct MapSurface: View {
    @Binding var scale: CGFloat
    let recenterToken: Int

    var body: some View {
        NativeMapViewport(scale: $scale, recenterToken: recenterToken) { camera in
            MapContent(camera: camera)
        }
    }
}

private struct MapContent: View {
    @Environment(MapState.self) private var map
    @State private var expandedClusterIDs = Set<String>()
    @State private var markerLayout = MarkerLayoutCache()
    let camera: MapCamera

    var body: some View {
        let size = camera.size
        let origin = camera.origin
        let factor = camera.factor
        ZStack(alignment: .topLeading) {
            MapBackground(overdragged: camera.overdragged)
            MapTiles(camera: camera)
                .allowsHitTesting(false)
            MapOverlay(origin: origin, factor: factor)
                .allowsHitTesting(false)
            ForEach(visibleMarkers(size: size, origin: origin, factor: factor)) { marker in
                let point = marker.points[0]
                Button {
                    if marker.points.count > 1 {
                        withAnimation(.timingCurve(0.4, 0, 0.2, 1, duration: 0.32)) {
                            expandedClusterIDs.formUnion(marker.points.map(\.id))
                        }
                        return
                    }
                    map.clickMarker(point)
                } label: {
                    MarkerArtwork(
                        item: markerLayout.item(point.type),
                        type: point.type,
                        count: marker.points.count,
                        tier: point.tier,
                        offLayer: marker.points.count == 1 && point.tier != selectedTier,
                        completed: marker.points.count == 1 && map.collected.contains(point.id),
                        highlighted: marker.points.count == 1 && (map.highlighted.contains(point.id) || map.locatorNearbyIDs.contains(point.id))
                    )
                }
                .buttonStyle(MarkerTapStyle())
                .accessibilityLabel(markerLayout.item(point.type).map { map.title($0) } ?? point.type)
                .position(x: origin.x + marker.x * factor, y: origin.y + marker.y * factor)
            }
            if let player = map.playerPosition, player.region == map.region {
                Circle().fill(OEMPalette.accent).frame(width: 16, height: 16)
                    .overlay(Circle().stroke(.white, lineWidth: 3))
                    .shadow(color: .black.opacity(0.35), radius: 3)
                    .position(x: origin.x + player.x * factor, y: origin.y + player.y * factor)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: size.width, height: size.height)
        .clipped()
        .contentShape(Rectangle())
        .onChange(of: Int(round(log2(camera.factor)))) { _, _ in expandedClusterIDs.removeAll() }
        .onChange(of: map.region) { _, _ in expandedClusterIDs.removeAll() }
    }


    private var selectedTier: Int {
        let number = Int(map.layer.dropFirst(2)) ?? 0
        return map.layer.hasPrefix("_b") ? -number : number
    }
    private func visibleMarkers(size: CGSize, origin: CGPoint, factor: Double) -> [MarkerGroup] {
        markerLayout.groups(map: map, expanded: expandedClusterIDs, zoom: Int(round(log2(factor)))).filter {
            let x = origin.x + $0.x * factor, y = origin.y + $0.y * factor
            return x > -64 && y > -64 && x < size.width + 64 && y < size.height + 64
        }
    }

}

// Catalog and region points are immutable for a MapState's lifetime. Keep one
// world layout; panning and fractional zoom only cull and project its groups.
@MainActor private final class MarkerLayoutCache {
    private struct Key: Equatable {
        let owner: ObjectIdentifier
        let region: String
        let selected: Set<String>
        let collected: Set<String>
        let nearby: Set<String>
        let expanded: Set<String>
        let hideCompleted: Bool
        let clustered: Bool
        let zoom: Int
    }
    private var key: Key?
    private var ordered: [MarkerGroup] = []
    private var items: [String: Catalog.Item] = [:]
    private var eligible = Set<String>()
    private(set) var revision = 0

    func item(_ type: String) -> Catalog.Item? { items[type] }

    func groups(map: MapState, expanded: Set<String>, zoom: Int) -> [MarkerGroup] {
        // Set equality can reuse unchanged COW storage. Do not hash entire
        // completion/selection sets on each camera tick.
        let next = Key(owner: ObjectIdentifier(map), region: map.region,
            selected: map.selected, collected: map.collected, nearby: map.locatorNearbyIDs,
            expanded: expanded, hideCompleted: map.hideCompleted, clustered: map.clusterEnabled, zoom: zoom)
        if key == next { return ordered }
        if key?.owner != next.owner {
            items = Dictionary(map.catalog.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            eligible = Set(map.catalog.items.filter {
                ["boss", "collection", "mob", "natural", "valuable", "exploration"].contains($0.category)
            }.map(\.id))
        }
        key = next
        let points = map.points.filter {
            (next.selected.contains($0.type) || next.nearby.contains($0.id))
                && (!next.hideCompleted || !next.collected.contains($0.id))
        }
        let byType = Dictionary(grouping: points, by: \.type)
        let groups = byType.keys.sorted().flatMap { type -> [MarkerGroup] in
            let members = byType[type]!
            if next.clustered && next.zoom < 2 && eligible.contains(type) {
                return MarkerGroup.cluster(members.filter { !next.expanded.contains($0.id) }, scale: pow(2, Double(next.zoom)))
                    + members.filter { next.expanded.contains($0.id) }.map { MarkerGroup(points: [$0], x: $0.x, y: $0.y) }
            }
            return members.map { MarkerGroup(points: [$0], x: $0.x, y: $0.y) }
        }
        ordered = groups.enumerated().sorted { lhs, rhs in
            func band(_ group: MarkerGroup) -> Int { group.points.count > 1 ? 2 : next.collected.contains(group.points[0].id) ? 0 : 1 }
            let left = band(lhs.element), right = band(rhs.element)
            if left != right { return left < right }
            if left == 2 && lhs.element.y != rhs.element.y { return lhs.element.y < rhs.element.y }
            return lhs.offset < rhs.offset
        }.map(\.element)
        revision += 1
        return ordered
    }
}

private struct MarkerTapStyle: PrimitiveButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        // A discrete tap leaves a two-finger start available to UIKit's pinch
        // recognizer instead of claiming it as an immediate button press.
        configuration.label.onTapGesture { configuration.trigger() }
    }
}

// Map art has its own semantic lookup: _spot assets and sub-icons must not
// fall back to an item with a coincidentally identical name.
private extension OEMResources {
    static func mapArtwork(_ key: String, subIcon: Bool = false) -> UIImage? {
        let folder = subIcon ? "marker/sub" : key.hasSuffix("_spot") ? "marker" : "item"
        return image("Source/images/\(folder)/\(key).webp")
    }
}

private struct MarkerImage: View {
    let key: String
    var subIcon = false
    @State private var image: UIImage?
    var body: some View {
        Group {
            if let image { Image(uiImage: image).resizable() }
            else { Color.clear }
        }.task(id: key + (subIcon ? ":sub" : "")) {
            image = nil
            let key = key, subIcon = subIcon
            let loaded = await Task.detached(priority: .userInitiated) {
                OEMResources.mapArtwork(key, subIcon: subIcon)
            }.value
            if !Task.isCancelled { image = loaded }
        }
    }
}

/// Coordinates are relative to the map point, matching canvasMarkerPaint.
/// Normal art is anchored at its bottom; no-frame art is centered on the point.
private struct MarkerArtwork: View {
    let item: Catalog.Item?
    let type: String
    let count: Int
    let tier: Int
    let offLayer: Bool
    let completed: Bool
    let highlighted: Bool
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var clustered: Bool { count > 1 }
    private var noFrame: Bool { item?.noFrame == true && (clustered || item?.subIcon == nil) }
    private var subIcon: String? { clustered && noFrame ? nil : item?.subIcon }
    private var imageKey: String { clustered || subIcon != nil ? type : item?.icon ?? type }
    private var size: CGFloat { noFrame ? 50 : 32 }
    private var white: Color { Color(white: 248 / 255) }
    private var tierColor: Color {
        switch tier {
        case 1: return Color(red: 253 / 255, green: 1, blue: 149 / 255)
        case 2: return Color(red: 1, green: 229 / 255, blue: 36 / 255)
        case 3: return OEMPalette.accentWarm
        case -1: return Color(red: 50 / 255, green: 98 / 255, blue: 201 / 255)
        case -2: return Color(red: 29 / 255, green: 72 / 255, blue: 189 / 255)
        case -3: return Color(red: 52 / 255, green: 39 / 255, blue: 188 / 255)
        case -4: return Color(red: 67 / 255, green: 29 / 255, blue: 190 / 255)
        default: return .clear
        }
    }
    var body: some View {
        ZStack {
            if !noFrame {
                Circle().fill(white).frame(width: 28, height: 28)
                    .shadow(color: .black, radius: 5)
                Circle().fill(completed ? OEMPalette.accent : white).frame(width: 28, height: 28)
                    .animation(motion(0.15, .moderato), value: completed)
                    .shadow(color: .black, radius: 5)
                Circle().stroke(highlighted ? OEMPalette.accent : white, lineWidth: 2).frame(width: 34, height: 34)
                    .animation(motion(0.15, .moderato), value: highlighted)
                Circle().stroke(white.opacity(highlighted ? 1 : hovered ? clustered ? 0.6 : 0.4 : 0), lineWidth: 2)
                    .frame(width: highlighted ? 42 : hovered ? clustered ? 50 : 46 : 54, height: highlighted ? 42 : hovered ? clustered ? 50 : 46 : 54)
                    .animation(motion(highlighted ? 0.125 : hovered ? 0.25 : 0.35, highlighted ? .adagio : hovered ? .easeIn : .presto), value: highlighted)
                    .animation(motion(hovered ? 0.25 : 0.35, hovered ? .easeIn : .presto), value: hovered)
            }
            if noFrame {
                MarkerImage(key: imageKey).scaledToFit().frame(width: size, height: size)
                    .grayscale(offLayer && !highlighted ? 1 : 0)
                    .overlay { MarkerImage(key: imageKey).scaledToFit().colorInvert().opacity(highlighted ? 1 : 0) }
                    .compositingGroup()
                    .opacity(completed ? 0.5 : 1)
                    .animation(motion(0.3, .moderato), value: completed)
                    .animation(motion(0.3, highlighted ? .standard : .moderato), value: highlighted)
            } else {
                MarkerImage(key: imageKey).scaledToFill().frame(width: size, height: size).clipped()
                    .grayscale(offLayer ? 1 : 0)
                MarkerPointer().fill(highlighted ? OEMPalette.accent : white).frame(width: 10, height: 7)
                    .offset(y: 21.5 + (highlighted && subIcon == nil ? 2 : 0))
                    .rotationEffect(.degrees(highlighted && subIcon != nil ? -90 : 0))
                    .animation(motion(0.3, .presto), value: highlighted)
                    .shadow(color: .black.opacity(0.7), radius: 2)
            }
            if let subIcon {
                ZStack {
                    MarkerDecoration(name: "marker-select").frame(width: 25, height: 25)
                        .scaleEffect(highlighted ? 1.05 : 1.2).opacity(highlighted ? 1 : 0)
                        .animation(motion(0.35, .presto), value: highlighted)
                    MarkerDecoration(name: "marker-hover").frame(width: 30, height: 30)
                        .scaleEffect(hovered || highlighted ? 1 : 1.2).opacity(hovered && !highlighted ? 1 : 0)
                        .animation(motion(hovered || highlighted ? 0.35 : 0.5, .presto), value: hovered)
                        .animation(motion(0.35, .presto), value: highlighted)
                    MarkerImage(key: subIcon, subIcon: true).scaledToFit().frame(width: 40, height: 40)
                        .scaleEffect(hovered ? 1.05 : 1).grayscale(offLayer ? 1 : 0)
                        .animation(motion(0.35, .presto), value: hovered)
                }.opacity(completed ? 0.5 : 1).offset(x: 36)
                    .animation(motion(0.15, .easeIn), value: completed)
            }
            if clustered {
                BadgeText(value: String(count))
                    .padding(.horizontal, 4).frame(minWidth: 18, minHeight: 18)
                    .background {
                        Capsule().fill(OEMPalette.accent.opacity(noFrame ? 0.9 : 1))
                            .shadow(color: .black.opacity(0.8), radius: 1, x: -1, y: 1)
                    }
                    .fixedSize().frame(width: 0, alignment: .trailing)
                    .offset(x: noFrame ? 23 : 24, y: noFrame ? -14 : -15)
            }
        }
        .frame(width: size, height: size)
        .overlay(alignment: noFrame ? .top : .topTrailing) {
            if !clustered && tier != 0 {
                BadgeText(value: "\(tier < 0 ? "B" : "L")\(abs(tier))", size: 10.5,
                          color: UIColor(tier < 0 ? white : OEMPalette.charcoal))
                    .padding(.horizontal, 3).frame(minWidth: 16, minHeight: 16)
                    .background {
                        Capsule().fill(tierColor)
                            .shadow(color: .black.opacity(0.6), radius: 2, y: 1)
                    }
                    .fixedSize()
                    // Anchor to the main icon, without a zero-width UIKit text container.
                    .offset(x: noFrame ? 0 : 7.2, y: noFrame ? 0 : -7.2)
            }
        }
        .opacity(completed && !noFrame ? 0.3 : 1)
        .animation(motion(0.15, .easeIn), value: completed)
        .offset(y: noFrame ? hovered ? clustered ? -2.5 : -5 : 0 : -16)
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .animation(motion(hovered ? 0.35 : 0.3, .moderato), value: hovered)
    }
    private enum Curve { case presto, adagio, moderato, standard, easeIn }
    private func motion(_ duration: Double, _ curve: Curve) -> Animation? {
        guard !reduceMotion else { return nil }
        switch curve {
        case .presto: return .timingCurve(0.6, 0, 0, 1, duration: duration)
        case .adagio: return .timingCurve(0.6, 0, 0.6, 1, duration: duration)
        case .moderato: return .timingCurve(0.8, 0.2, 0.35, 0.7, duration: duration)
        case .standard: return .timingCurve(0.4, 0, 0.2, 1, duration: duration)
        case .easeIn: return .timingCurve(0.42, 0, 1, 1, duration: duration)
        }
    }

}

private struct MarkerDecoration: View {
    let name: String
    var body: some View {
        if let image = OEMResources.image("Source/images/UI/\(name).webp") {
            Image(uiImage: image).resizable().scaledToFit()
        }
    }
}

private struct MarkerPointer: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.minX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
            path.closeSubpath()
        }
    }
}

private struct BadgeText: UIViewRepresentable {
    let value: String
    var size: CGFloat = 11.5
    var color = UIColor(white: 51 / 255, alpha: 1)

    func makeUIView(context: Context) -> UILabel {
        let view = UILabel()
        view.backgroundColor = .clear
        view.isOpaque = false
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        view.textAlignment = .center
        view.setContentHuggingPriority(.required, for: .horizontal)
        return view
    }

    func updateUIView(_ view: UILabel, context: Context) {
        // Web synthesizes 700 from this Medium face. Stroke-and-fill scales
        // with each badge's font size while preserving the original advances.
        view.attributedText = NSAttributedString(string: value, attributes: [
            .font: OEMType.countFont(size), .foregroundColor: color,
            .strokeColor: color, .strokeWidth: -4.07
        ])
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UILabel, context: Context) -> CGSize? {
        uiView.intrinsicContentSize
    }
}

// A batch owns decoded imagery independently of view identity. Same-region
// generations follow the live camera; departing regions retain their last frame.
private struct MapTiles: View {
    @Environment(MapState.self) private var map
    @Environment(\.displayScale) private var displayScale
    @State private var imagery = TileImagery()
    let camera: MapCamera

    var body: some View {
        let request = imagery.request(map: map, camera: camera)
        ZStack(alignment: .topLeading) {
            if let current = imagery.current, current.request.region == request.region, current.request != request {
                // Cover newly exposed areas while a new viewport is decoding.
                tiles(current.atlas, images: current.images, dim: current.request.dim, camera: camera)
            }
            ZStack(alignment: .topLeading) {
                if let previous = imagery.previous {
                    layer(previous, region: request.region).opacity(1 - imagery.progress)
                }
                if let current = imagery.current {
                    layer(current, region: request.region).opacity(imagery.progress).blendMode(.plusLighter)
                }
            }
            // Add the two premultiplied generations inside an isolated group.
            // Ordinary source-over opacity would expose the background halfway
            // through even when both generations have fully opaque imagery.
            .compositingGroup()
        }
        .frame(width: camera.size.width, height: camera.size.height, alignment: .topLeading)
        .onChange(of: TileImagery.Frame(region: request.region, camera: camera), initial: true) { _, frame in
            imagery.record(frame)
        }
        .task(id: request) { await imagery.load(request, camera: camera) }
    }

    private func layer(_ batch: TileImagery.Batch, region: String) -> some View {
        // A region has its own coordinate world. Retaining its camera freezes
        // the outgoing raster instead of relocating it through the new world.
        tiles(batch.request.tiles, images: batch.images, dim: batch.request.dim,
              camera: batch.request.region == region ? camera : imagery.camera(for: batch))
    }

    private func tiles(_ entries: [TileRequest.Tile], images: [String: UIImage], dim: Bool, camera: MapCamera) -> some View {
        Canvas { context, size in
            context.withCGContext { raster in
                raster.setShouldAntialias(false)
                raster.interpolationQuality = .high
                // Canvas supplies top-left view coordinates. UIKit preserves
                // UIImage orientation in that space; a raw CGImage draw would
                // require an additional vertical flip.
                UIGraphicsPushContext(raster)
                defer { UIGraphicsPopContext() }
                for base in [true, false] {
                    raster.saveGState()
                    if base && dim { raster.beginTransparencyLayer(auxiliaryInfo: nil) }
                    for tile in entries where tile.isBase == base {
                        guard let image = images[tile.path] else { continue }
                        let rect = tile.frame(camera: camera, displayScale: displayScale)
                        guard rect.intersects(CGRect(origin: .zero, size: size)) else { continue }
                        image.draw(in: rect)
                    }
                    if base && dim {
                        // Source-atop darkens only existing base pixels while
                        // preserving their alpha, leaving floor art unchanged.
                        raster.setBlendMode(.sourceAtop)
                        raster.setFillColor(UIColor.black.withAlphaComponent(0.5).cgColor)
                        raster.fill(CGRect(origin: .zero, size: size))
                        raster.endTransparencyLayer()
                    }
                    raster.restoreGState()
                }
            }
        }.frame(width: camera.size.width, height: camera.size.height, alignment: .topLeading)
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
            x1 = Int(ceil((camera.size.width - camera.origin.x) / side)) + 1
            y1 = Int(ceil((camera.size.height - camera.origin.y) / side)) + 1
        }
    }
    struct Signature: Hashable {
        let source: String
        let region: String
        let layer: String
        let detail: [Grid]
        let coarse: [Grid]

        @MainActor init(map: MapState, camera: MapCamera) {
            let source = map.tileSource
            self.source = source
            region = map.region
            layer = map.layer
            let zoom = max(0, Int(floor(log2(camera.factor))))
            let suffixes = [""] + (layer.isEmpty ? [] : [layer])
            detail = suffixes.map { suffix in
                Grid(suffix: suffix, level: min(zoom, map.catalog.regions[map.region]?.maxZoom[source]?[suffix] ?? 0), camera: camera)
            }
            coarse = suffixes.map { Grid(suffix: $0, level: 0, camera: camera) }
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
        key = scene + "/" + signature.detail.map { String($0.level) }.joined(separator: ",")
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
        tiles = signature.detail.flatMap(entries)
        atlas = signature.coarse.flatMap(entries)
    }
}

@MainActor @Observable private final class TileImagery {
    struct Frame: Equatable {
        let region: String
        let camera: MapCamera
    }
    struct Batch {
        let request: TileRequest
        let images: [String: UIImage]
        let camera: MapCamera
        var atlas: [TileRequest.Tile] { request.atlas }
    }
    var current: Batch?
    var previous: Batch?
    var progress: Double = 1
    private var generation = 0
    private var transition: Task<Void, Never>?
    private var ready: Batch?
    @ObservationIgnored private var frame: Frame?
    @ObservationIgnored private var regionCameras: [String: MapCamera] = [:]
    @ObservationIgnored private var cachedRequest: TileRequest?

    func request(map: MapState, camera: MapCamera) -> TileRequest {
        let signature = TileRequest.Signature(map: map, camera: camera)
        if let cachedRequest, cachedRequest.signature == signature { return cachedRequest }
        let request = TileRequest(signature: signature)
        cachedRequest = request
        return request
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
        generation += 1
        let ticket = generation
        ready = nil
        let existing = current?.images ?? [:]
        let decoding = Task.detached(priority: .userInitiated) {
            var images = existing
            for tile in request.tiles + request.atlas {
                guard !Task.isCancelled else { break }
                if images[tile.path] == nil, let image = OEMResources.image(tile.path) {
                    // Decode before committing: merely opening a UIImage can
                    // defer expensive WebP work until its first displayed frame.
                    images[tile.path] = TileImages.prepare(image, path: tile.path)
                }
            }
            let needed = Set((request.tiles + request.atlas).map(\.path))
            return images.filter { needed.contains($0.key) }
        }
        let loaded = await withTaskCancellationHandler {
            await decoding.value
        } onCancel: {
            decoding.cancel()
        }
        guard !Task.isCancelled, ticket == generation else { return }
        let latestCamera = frame.flatMap { $0.region == request.region ? $0.camera : nil } ?? camera
        ready = Batch(request: request, images: loaded, camera: latestCamera)
        promote()
    }

    private func promote() {
        // Finish the current dissolve before accepting the latest ready batch;
        // interrupting it would abruptly restore one of its two source layers.
        guard transition == nil, let batch = ready else { return }
        ready = nil
        guard let old = current, old.request.key != batch.request.key else {
            current = batch
            return
        }
        previous = old
        current = batch
        progress = 0
        let duration = UIAccessibility.isReduceMotionEnabled ? 0.0
            : old.request.region != batch.request.region ? 0.16
            : old.request.scene == batch.request.scene ? 0.08 : 0.20
        transition = Task { [weak self] in
            // Publish the zero-opacity replacement before starting its animation.
            await Task.yield()
            guard let self else { return }
            withAnimation(.timingCurve(0.4, 0, 0.2, 1, duration: duration)) { self.progress = 1 }
            try? await Task.sleep(for: .seconds(duration))
            self.previous = nil
            self.transition = nil
            self.promote()
        }
    }
}


// Retain display-prepared tiles so revisiting a viewport does not repeat WebP
// preparation. The resource cache also serves the same decoded image to callers.
private enum TileImages {
    static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()

    static func prepare(_ image: UIImage, path: String) -> UIImage {
        if let cached = cache.object(forKey: path as NSString) { return cached }
        let prepared = image.preparingForDisplay() ?? image
        let cost = prepared.cgImage.map { $0.bytesPerRow * $0.height }
            ?? Int(prepared.size.width * prepared.size.height * 4)
        cache.setObject(prepared, forKey: path as NSString, cost: cost)
        OEMResources.cache.setObject(prepared, forKey: path as NSString, cost: cost)
        return prepared
    }
}

private struct MapBackground: View {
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
                    guard let artwork = OEMResources.image("Rendered/map-pattern.png") else { return }
                    var pattern = context.resolve(Image(uiImage: artwork).renderingMode(.template))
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

private struct MarkerGroup: Identifiable {
    var points: [Catalog.Point]
    var x: Double
    var y: Double
    var id: String { points[0].id }
    private var sumX: Double
    private var sumY: Double
    init(points: [Catalog.Point], x: Double, y: Double) {
        self.points = points; self.x = x; self.y = y
        sumX = x * Double(points.count); sumY = y * Double(points.count)
    }

    // Same ordered nearest-centroid and nine-cell search as spatialClusters.ts.
    static func cluster(_ points: [Catalog.Point], scale: Double) -> [MarkerGroup] {
        var groups: [MarkerGroup] = []
        var cells: [String: [Int]] = [:]
        func key(_ x: Double, _ y: Double) -> String { "\(Int(floor(x * scale / 60))):\(Int(floor(y * scale / 60)))" }
        for point in points {
            let cx = Int(floor(point.x * scale / 60)), cy = Int(floor(point.y * scale / 60))
            var nearest: Int?
            var distance = 3600.0
            for x in (cx - 1)...(cx + 1) {
                for y in (cy - 1)...(cy + 1) {
                    for index in cells["\(x):\(y)"] ?? [] {
                        let group = groups[index]
                        let squared = (pow(point.x - group.x, 2) + pow(point.y - group.y, 2)) * scale * scale
                        if squared < distance { distance = squared; nearest = index }
                    }
                }
            }
            guard let index = nearest else {
                cells[key(point.x, point.y), default: []].append(groups.count)
                groups.append(MarkerGroup(points: [point], x: point.x, y: point.y))
                continue
            }
            let oldKey = key(groups[index].x, groups[index].y)
            let count = Double(groups[index].points.count)
            groups[index].sumX += point.x
            groups[index].sumY += point.y
            groups[index].x = groups[index].sumX / (count + 1)
            groups[index].y = groups[index].sumY / (count + 1)
            groups[index].points.append(point)
            let newKey = key(groups[index].x, groups[index].y)
            if newKey != oldKey {
                cells[oldKey]?.removeAll { $0 == index }
                cells[newKey, default: []].append(index)
            }
        }
        return groups
    }
}

private struct MapOverlay: View {
    struct Region: Decodable {
        struct Label: Decodable, Identifiable {
            let id: String
            let type: String
            let region: String
            let sub: String
            let site: String?
            let point: [Double]
        }
        struct Boundary: Decodable { let id: String; let rings: [[[Double]]] }
        let labels: [Label]
        let boundaries: [Boundary]
    }
    private static let regions: [String: Region] = {
        guard let url = Bundle.main.url(forResource: "map-overlays", withExtension: "json", subdirectory: "Assets"),
              let data = try? Data(contentsOf: url), let regions = try? JSONDecoder().decode([String: Region].self, from: data) else { return [:] }
        return regions
    }()
    @Environment(MapState.self) private var map
    @Environment(\.colorScheme) private var scheme
    let origin: CGPoint
    let factor: Double
    var body: some View {
        if let region = Self.regions[map.region] {
            Canvas { context, _ in
                if map.boundaryEnabled {
                    for boundary in region.boundaries {
                        var path = Path()
                        for ring in boundary.rings {
                            for (index, point) in ring.enumerated() {
                                let pixel = CGPoint(x: origin.x + point[0] * factor, y: origin.y + point[1] * factor)
                                if index == 0 { path.move(to: pixel) } else { path.addLine(to: pixel) }
                            }
                            path.closeSubpath()
                        }
                        context.fill(path, with: .color(OEMPalette.accent.opacity(0.12)), style: FillStyle(eoFill: true))
                        context.stroke(path, with: .color(OEMPalette.accent.opacity(0.8)), style: StrokeStyle(lineWidth: 2, dash: [5, 3]))
                    }
                }
            }
            if let highlight = map.subregionHighlight, highlight.region == map.region,
               let boundary = region.boundaries.first(where: { $0.id == highlight.id }) {
                TimelineView(.animation) { timeline in
                    let elapsed = timeline.date.timeIntervalSince(highlight.startedAt)
                    Canvas { context, _ in
                        var path = Path()
                        for ring in boundary.rings {
                            for (index, point) in ring.enumerated() {
                                let pixel = CGPoint(x: origin.x + point[0] * factor, y: origin.y + point[1] * factor)
                                if index == 0 { path.move(to: pixel) } else { path.addLine(to: pixel) }
                            }
                            path.closeSubpath()
                        }
                        let fillProgress = min(1, max(0, elapsed / 1.5))
                        let bounds = path.boundingRect
                        var fillContext = context
                        let leading = max(0, fillProgress * 2 - 1) * 1.25
                        let trailing = min(1, fillProgress * 2) * 1.25
                        var mask = Path()
                        mask.move(to: CGPoint(x: bounds.minX + bounds.width * leading, y: bounds.minY))
                        mask.addLine(to: CGPoint(x: bounds.minX + bounds.width * trailing, y: bounds.minY))
                        mask.addLine(to: CGPoint(x: bounds.minX + bounds.width * (trailing - 0.25), y: bounds.maxY))
                        mask.addLine(to: CGPoint(x: bounds.minX + bounds.width * (leading - 0.25), y: bounds.maxY))
                        mask.closeSubpath()
                        fillContext.clip(to: mask)
                        fillContext.fill(path, with: .color(Color(red: 253 / 255, green: 1, blue: 149 / 255).opacity(0.3 * sin(fillProgress * .pi))))
                        let retract = min(1, max(0, (elapsed - 1.5) / 0.4))
                        let opacity = min(1, elapsed) * (1 - retract)
                        context.addFilter(.shadow(color: OEMPalette.accent.opacity(0.6 * opacity), radius: 8))
                        context.stroke(path, with: .color(OEMPalette.accent.opacity(opacity)), style: StrokeStyle(lineWidth: 4, dash: retract > 0 ? [20, 10] : [], dashPhase: 90 * retract))
                    }
                }
                .task(id: highlight.startedAt) {
                    do { try await Task.sleep(for: .seconds(2.5)) } catch { return }
                    if map.subregionHighlight?.startedAt == highlight.startedAt { map.subregionHighlight = nil }
                }
                .allowsHitTesting(false)
            }
            if map.labelsEnabled {
                ForEach(region.labels.filter { label in
                    let flat = map.messages.region[label.region + ".sub.name"] != nil
                    return label.type == (flat || log2(factor) > 0.25 ? "site" : "sub")
                }) { label in
                    placeLabel(label)
                        .position(x: origin.x + label.point[0] * factor, y: origin.y + label.point[1] * factor)
                }
            }
        }
    }
    private func placeLabel(_ label: Region.Label) -> some View {
        let isSub = label.type == "sub"
        let value = isSub ? title(label) : title(label).uppercased(with: Locale(identifier: map.language))
        let content = isSub
            ? OEMType.text(value, size: 18, emphasis: true, locale: map.language)
            : OEMType.mapSiteText(value, size: 15, locale: map.language)
        let text = Text(content).tracking(isSub ? -0.2 : -0.5)
            .multilineTextAlignment(.center)
            .frame(width: isSub ? 153.6 : 140.8)
        let color = scheme == .dark
            ? Color(red: 245 / 255, green: 240 / 255, blue: 235 / 255)
            : Color(red: 242 / 255, green: 242 / 255, blue: 235 / 255)
        return text.foregroundStyle(color)
            .background {
                // Every shadow uses the same text layout as the foreground.
                ZStack {
                    text.foregroundStyle(OEMPalette.charcoal).blur(radius: 2).offset(x: -0.5, y: -0.5)
                    text.foregroundStyle(OEMPalette.charcoal).blur(radius: 1)
                    text.foregroundStyle(.black.opacity(scheme == .dark ? 1 : 0.8)).blur(radius: 1).offset(x: 1, y: 1)
                }.accessibilityHidden(true)
            }
    }
    private func title(_ label: Region.Label) -> String {
        let prefix = label.region + ".sub." + (map.messages.region[label.region + ".sub.name"] == nil ? label.sub + "." : "")
        return map.messages.region[prefix + (label.type == "sub" ? "name" : "site." + (label.site ?? ""))] ?? label.site ?? label.sub
    }
}

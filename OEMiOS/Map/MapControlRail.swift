import SwiftUI

struct MapControlRail: View {
    @Binding var scale: CGFloat
    let onRecenter: () -> Void
    @Environment(MapState.self) private var map
    @Environment(LayerPreviewState.self) private var preview

    var body: some View {
        let atMaximum = !preview.active && scale >= map.maximumMapScale
        let atMinimum = !preview.active && scale <= 0.25
        VStack(spacing: 6) {
            ScaleButton(glyph: "+", label: map.ui("settings.shortcuts.zoomIn")) {
                if preview.active { preview.zoomStep += 1 }
                else { withAnimation { scale = min(map.maximumMapScale, scale * 1.25) } }
            }.disabled(atMaximum).opacity(atMaximum ? 0.5 : 1)
            if !preview.active {
                ZoomSlider(scale: $scale, height: 144, maximum: map.maximumMapScale)
            }
            ScaleButton(glyph: "−", label: map.ui("settings.shortcuts.zoomOut")) {
                if preview.active { preview.zoomStep -= 1 }
                else { withAnimation { scale = max(0.25, scale / 1.25) } }
            }.disabled(atMinimum).opacity(atMinimum ? 0.5 : 1)
            AssetScaleButton(asset: "locateopen", label: map.ui("app.map.center")) {
                if preview.active { preview.reset() }
                else { onRecenter() }
            }
            .padding(.top, 3)
        }
        .padding(.trailing, 16)
    }
}

private struct ZoomSlider: View {
    @Environment(MapState.self) private var map
    @Binding var scale: CGFloat
    @GestureState private var dragging = false
    let height: CGFloat
    let maximum: CGFloat

    private var progress: CGFloat { min(1, max(0, (scale - 0.25) / (maximum - 0.25))) }

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(OEMPalette.accent)
                    .frame(height: max(0, (proxy.size.height - 8) * progress))
                    .shadow(color: .black.opacity(0.4), radius: 3)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .padding(4)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(OEMPalette.charcoal, lineWidth: 2))
            .shadow(color: .white.opacity(0.6), radius: 2.5)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).updating($dragging) { _, active, _ in
                active = true
            }.onChanged { value in
                if !map.adjustingZoomSlider { map.adjustingZoomSlider = true }
                let ratio = 1 - min(max(value.location.y / proxy.size.height, 0), 1)
                scale = 0.25 + ratio * (maximum - 0.25)
            })
        }
        .frame(width: 24, height: height)
        .onChange(of: dragging) { _, active in if !active { map.adjustingZoomSlider = false } }
        .onDisappear { map.adjustingZoomSlider = false }
        .accessibilityLabel(map.ui("app.map.zoom"))
        .accessibilityValue("\(Int(progress * 100))%")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: scale = min(maximum, scale * 1.25)
            case .decrement: scale = max(0.25, scale / 1.25)
            @unknown default: break
            }
        }
    }
}

private struct ScaleButton: View {
    @State private var hovered = false
    let glyph: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(glyph)
                .font(OEMType.number(18))
                .foregroundStyle(hovered ? OEMPalette.charcoal : OEMPalette.paper)
                .frame(width: 17, height: 17)
                .background(hovered ? OEMPalette.accent : OEMPalette.charcoal, in: RoundedRectangle(cornerRadius: 1))
                .shadow(color: .black.opacity(0.4), radius: 2)
                .frame(width: 24, height: 24)
        }
        .buttonStyle(.plain)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(OEMPalette.paper, lineWidth: 1.5))
        .shadow(color: OEMPalette.panelShadow, radius: 3, y: 1)
        .accessibilityLabel(label)
        .onHover { hovered = $0 }
    }
}

private struct AssetScaleButton: View {
    let asset: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            OEMAssetImage(name: asset, template: true)
                .foregroundStyle(.primary)
                .scaledToFit()
                .frame(width: 15, height: 15)
                .frame(width: 24, height: 24)
        }
        .buttonStyle(.plain)
        .oemGlass(in: RoundedRectangle(cornerRadius: 5), interactive: true)
        .shadow(color: OEMPalette.panelShadow, radius: 3, y: 1)
        .accessibilityLabel(label)
    }
}

struct LayerRailBounds: PreferenceKey {
    static let defaultValue: [CGRect] = []
    static func reduce(value: inout [CGRect], nextValue: () -> [CGRect]) { value += nextValue() }
}

enum RailMetrics {
    static let width: CGFloat = 44
    static let endPadding: CGFloat = 2
    static let locatorFadeDuration = 0.18
    static let selectedInk = UIColor { traits in
        UIColor(traits.userInterfaceStyle == .dark ? OEMPalette.accentYellow : OEMPalette.accentBlue)
    }
    static let normalInk = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 221 / 255, alpha: 1)
            : UIColor(white: 34 / 255, alpha: 1)
    }
}

struct MapModeControls: View {
    let edge: HorizontalEdge
    let viewport: CGRect
    let preferredTop: CGFloat
    var bottomClearance: CGFloat = 0
    var onLocate: (() -> Void)?
    var onLocatorConfig: (() -> Void)?
    var locatorExpanded = false
    var onDismissLocator: (() -> Void)?
    var enabled = true
    @Environment(MapState.self) private var map
    @Environment(LocatorState.self) private var locator
    @Environment(LayerPreviewState.self) private var preview
    @State private var railOrigin: CGPoint?
    @State private var scrub: Scrub?
    @State private var selectionFeedback = UIImpactFeedbackGenerator(style: .medium)
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let regions = ["Valley_4", "Wuling", "Dijiang", "Weekraid_1"]
    private var width: CGFloat { RailMetrics.width }
    private var hasLayers: Bool { preview.active || preview.supports(region: map.region) || map.supportsSatellite || availableLayers.count > 1 }
    private var selectedView: String {
        if preview.active { return "layers" }
        return map.tileSource == "satellite" ? "satellite" : "map"
    }
    private var selectedFloor: String { preview.active ? String(preview.floor ?? 0) : map.layer }
    private var controlHeight: CGFloat {
        capsuleHeight(regions.count) + (hasLayers ? 12 + capsuleHeight(layerItems.count) : 0)
            + (onLocate != nil ? 12 + width : 0)
    }
    private func capsuleHeight(_ count: Int) -> CGFloat {
        count == 1 ? width : rowHeight * CGFloat(count) + 2 * RailMetrics.endPadding
    }
    private let rowHeight: CGFloat = 40
    private var visibleBottom: CGFloat { viewport.maxY - bottomClearance }
    private var opensLeft: Bool { (edge == .trailing) == (layoutDirection == .leftToRight) }
    private var holdContext: MapSegments.HoldContext? {
        guard enabled, map.interfaceVisible else { return nil }
        return .init(viewport: viewport, region: map.region, layoutDirection: layoutDirection, opensLeft: opensLeft)
    }
    private var availableLayers: [String] {
        let layers = map.catalog.regions[map.region]?.layers["clips"] ?? []
        return ["_l6", "_l5", "_l4", "_l3", "_l2", "_l1", "", "_b1", "_b2", "_b3", "_b4"].filter { $0.isEmpty || layers.contains($0) }
    }
    private var regionItems: [MapSegment] {
        regions.map { region in
            MapSegment(id: region, title: regionTitle(region), asset: "_" + region,
                       choices: orderedAreas(in: region).map { area in
                MapSegment(id: area.id, title: subregionTitle(area, region: region, short: false),
                           glyph: subregionTitle(area, region: region, short: true))
            })
        }
    }
    private var layerItems: [MapSegment] {
        var items: [MapSegment] = []
        if map.supportsSatellite {
            items.append(MapSegment(id: "satellite", title: map.ui("mapControls.satellite"), asset: "_Satellite"))
        }
        if preview.active || preview.supports(region: map.region) {
            var floors: [MapSegment] = []
            if preview.active && preview.mode == .region {
                let tiers = Set(preview.scenes.flatMap { $0.floors.map(\.number) })
                floors = stride(from: 6, through: -4, by: -1).compactMap { tier in
                    guard tier == 0 || tiers.contains(tier) else { return nil }
                    let title = tier == 0 ? "M" : (tier < 0 ? "B" : "L") + String(abs(tier))
                    return MapSegment(id: String(tier), title: title, glyph: title)
                }
            }
            items.append(MapSegment(id: "layers", title: map.ui("mapControls.layerPreview"), asset: "_Hakoniwa", choices: floors))
        }
        let floors: [MapSegment] = preview.active ? [] : availableLayers.map { layer in
            let title = layer.isEmpty ? "M" : String(layer.dropFirst()).uppercased()
            return MapSegment(id: layer, title: title, glyph: title)
        }
        items.append(MapSegment(id: "map", title: map.ui("mapControls.mainMap"), asset: "layer", choices: floors))
        return items
    }

    private func selectView(_ view: String) {
        if view == "layers" {
            if preview.active { preview.reset() }
            else { preview.open(map: map) }
        } else {
            if preview.active { preview.close(returningTo: map) }
            map.selectMapLayer("", satellite: view == "satellite")
        }
    }

    private func selectFloor(_ id: String) {
        if preview.active {
            guard let tier = Int(id) else { return }
            preview.selectFloor(tier == 0 ? nil : tier)
        } else {
            map.selectMapLayer(id, satellite: false)
        }
    }

    var body: some View {
        let showsLocator = onLocate != nil
        let showsConfig = showsLocator && (locatorExpanded || onDismissLocator == nil)
        let fade: Animation? = reduceMotion ? nil : .easeInOut(duration: RailMetrics.locatorFadeDuration)
        return VStack(alignment: .leading, spacing: 12) {
            MapSegments(items: regionItems, selected: regions.firstIndex(of: map.region), rowHeight: rowHeight, locale: map.language,
                        holdContext: holdContext,
                        onPress: { MapCoverage.warm(region: $0, source: "clips") },
                        onSelect: { index in
                map.selectRegion(regions[index])
            },
                        onChoice: { index, choice in
                let id = regionItems[index].choices[choice].id
                if map.region != regions[index] || map.currentSubregion != id { selectionChanged() }
                map.selectSubregion(id, in: regions[index])
            }, onHold: { event in handleHold(event, items: regionItems, region: true) })
            .frame(width: width, height: capsuleHeight(regions.count))
            .background { GeometryReader { proxy in Color.clear.preference(key: LayerRailBounds.self, value: [proxy.frame(in: .global)]) } }
            .onGeometryChange(for: CGPoint.self) { $0.frame(in: .global).origin } action: { railOrigin = $0 }

            if hasLayers {
                MapSegments(items: layerItems,
                            selected: layerItems.firstIndex { $0.id == selectedView },
                            rowHeight: rowHeight, locale: map.language,
                            holdContext: holdContext,
                            locatorContent: onLocate.map { action in
                                MapSegments.LocatorContent(map: map, state: locator, action: action)
                            }, onPress: { view in
                    if !preview.active && (view == "map" || view == "satellite") {
                        MapCoverage.warm(region: map.region, source: view == "satellite" ? "satellite" : "clips")
                    }
                }, onSelect: { index in
                    selectView(layerItems[index].id)
                }, onChoice: { index, choice in
                    let layer = layerItems[index].choices[choice].id
                    if selectedView == "satellite" || selectedFloor != layer { selectionChanged() }
                    selectFloor(layer)
                }, onHold: { event in handleHold(event, items: layerItems, region: false) })
                .frame(width: width, height: capsuleHeight(layerItems.count) + (showsLocator ? 12 + width : 0))
                .overlay(alignment: opensLeft ? .topLeading : .topTrailing) {
                    if let onLocatorConfig {
                        Button(action: onLocatorConfig) {
                            OEMAssetImage(name: "config", template: true).scaledToFit()
                                .frame(width: 22, height: 22)
                                .foregroundStyle(Color(uiColor: RailMetrics.normalInk))
                                .frame(width: 44, height: 44).contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .oemGlass(in: Circle(), interactive: true)
                        .accessibilityLabel(map.ui("locator.config.title"))
                        .animation(fade) { $0.opacity(showsConfig ? 1 : 0) }
                        .accessibilityHidden(!showsConfig)
                        .background {
                            if showsConfig, let onDismissLocator {
                                LocatorOutsideTouch(dismiss: onDismissLocator, locatorOnRight: opensLeft)
                            }
                        }
                        .background {
                            if showsConfig {
                                GeometryReader { proxy in
                                    Color.clear.preference(key: LayerRailBounds.self, value: [proxy.frame(in: .global)])
                                }
                            }
                        }
                        .allowsHitTesting(showsConfig)
                        .offset(x: opensLeft ? -48 : 48, y: capsuleHeight(layerItems.count) + 12)
                    }
                }
                .background { GeometryReader { proxy in Color.clear.preference(key: LayerRailBounds.self, value: [proxy.frame(in: .global)]) } }
            }
            Group {
                if let onLocate, !hasLayers {
                    RailLocatorButton(action: onLocate)
                        .frame(width: width, height: width)
                        .transition(.opacity)
                }
            }
            .animation(fade, value: showsLocator && !hasLayers)
        }
        .padding(.top, min(preferredTop, max(0, viewport.height - controlHeight - bottomClearance)))
        // The submenu can extend above and beside the rail. Its layout ancestors
        // must contain those rows for a second finger to reach the native view.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: edge == .trailing ? .topTrailing : .topLeading)
        .overlay(alignment: .topLeading) {
            GeometryReader { proxy in
                if let scrub {
                    let origin = proxy.frame(in: .global).origin
                    MapSegments(items: scrub.items, selected: scrub.preview, rowHeight: scrub.rowHeight, locale: map.language, presentsMenu: true,
                                onPress: { id in
                                    if scrub.region == nil, !preview.active {
                                        MapCoverage.warm(region: map.region, source: "clips", layer: id)
                                    }
                                }, onSelect: { index in previewChoice(index, from: scrub) })
                        // Keep UIKit's first item layout outside the popup transition.
                        .transaction { $0.animation = nil }
                        .frame(width: width, height: scrub.frame.height)
                        .position(x: scrub.frame.midX - origin.x, y: scrub.frame.midY - origin.y)
                        .transition(.asymmetric(insertion: .identity,
                                                removal: .opacity))
                        .id(scrub.id)
                }
            }
        }
        .onChange(of: map.interfaceVisible) { _, visible in if !visible { dismissScrub() } }
        .onChange(of: map.region) { _, region in
            if let owner = scrub?.ownerRegion, owner != region { dismissScrub() }
        }
        .onChange(of: viewport) { _, _ in dismissScrub() }
        .onChange(of: enabled) { _, enabled in if !enabled { dismissScrub() } }
        .onAppear { selectionFeedback.prepare() }
        .onDisappear { scrub = nil }
    }

    private func selectionChanged() {
        selectionFeedback.impactOccurred(intensity: 0.85)
        selectionFeedback.prepare()
    }

    private func dismissScrub() {
        withAnimation(.easeOut(duration: reduceMotion ? 0.12 : 0.2)) { scrub = nil }
    }

    private func previewChoice(_ index: Int, from menu: Scrub) {
        guard var active = scrub, active.id == menu.id, active.ownerRegion == map.region,
              active.items.indices.contains(index) else { return }
        if active.preview != index {
            selectionChanged()
            if active.region == nil, !preview.active {
                MapCoverage.warm(region: map.region, source: "clips", layer: active.items[index].id)
            }
        }
        active.choose(index, viewport: viewport, visibleBottom: visibleBottom)
        scrub = active
    }

    private func commitChoice(_ index: Int, from active: Scrub) {
        guard scrub?.id == active.id, active.ownerRegion == map.region,
              active.items.indices.contains(index) else { return }
        // Dismiss before mutating the map, including same-region/floor selections.
        // The still-held primary finger can then neither preview nor commit again.
        // Preview transitions already emit selection feedback. Release commits
        // that same selection without a second pulse; cancellation is silent.
        dismissScrub()
        if let region = active.region {
            map.selectSubregion(active.items[index].id, in: region)
        } else {
            selectFloor(active.items[index].id)
        }
    }

    private struct Scrub {
        let id = UUID()
        let region: String?
        let ownerRegion: String
        let mainIndex: Int
        let items: [MapSegment]
        let frame: CGRect
        let rowHeight: CGFloat
        var start: CGPoint
        var initialIndex: CGFloat
        var upStep: CGFloat
        var downStep: CGFloat
        var preview: Int?
        var moved = false
        var primaryPoint: CGPoint?
        var rebased = false
        var commitIndex: Int? { moved ? preview : nil }

        mutating func move(to point: CGPoint) -> Bool {
            primaryPoint = point
            guard moved || abs(point.y - start.y) > 4 || frame.contains(point) else { return false }
            moved = true
            let index = index(at: point)
            let changed = preview != index
            preview = index
            return changed
        }

        mutating func choose(_ index: Int, viewport: CGRect, visibleBottom: CGFloat) {
            preview = index
            moved = true
            rebased = true
            // The primary finger keeps ownership. Rebase its relative travel at
            // its current position so continuing a drag starts at this preview.
            start = primaryPoint ?? start
            initialIndex = CGFloat(index)
            let halfTravel = max(1, CGFloat(items.count - 1) * rowHeight / 2)
            upStep = min(rowHeight, min(halfTravel, max(1, start.y - viewport.minY - 8)) / max(1, initialIndex))
            downStep = min(rowHeight, min(halfTravel, max(1, visibleBottom - 8 - start.y)) / max(1, CGFloat(items.count - 1) - initialIndex))
        }

        func index(at point: CGPoint) -> Int {
            // Inside the submenu, follow the touched row instead of the shorter
            // relative travel used while scrubbing beside the main rail.
            if !rebased && frame.contains(point) {
                let row = Int(floor((point.y - frame.minY - RailMetrics.endPadding) / rowHeight))
                return min(items.count - 1, max(0, row))
            }
            let delta = point.y - start.y
            let step = delta < 0 ? upStep : downStep
            return min(items.count - 1, max(0, Int((initialIndex + delta / step).rounded())))
        }
    }

    private func handleHold(_ event: MapSegmentHold, items: [MapSegment], region: Bool) {
        if event.phase != .opened {
            guard let active = scrub, (active.region != nil) == region,
                  active.mainIndex == event.index else { return }
        }
        switch event.phase {
        case .opened:
            guard holdContext != nil, items.indices.contains(event.index) else { return }
            let item = items[event.index]
            guard item.choices.count > 1 else { return }
            let current: Int?
            if region {
                current = map.region == item.id ? item.choices.firstIndex { $0.id == map.currentSubregion } : nil
            } else {
                current = item.choices.firstIndex { $0.id == selectedFloor }
            }
            // Center the submenu on the held icon, then keep it above the drawer and inside the viewport.
            let menuRowHeight = rowHeight
            let height = CGFloat(item.choices.count) * menuRowHeight + 2 * RailMetrics.endPadding
            let initialIndex = current.map { CGFloat($0) } ?? CGFloat(item.choices.count - 1) / 2
            let anchor = items.count == 1 ? event.frame.midY : event.frame.minY + RailMetrics.endPadding + (CGFloat(event.index) + 0.5) * rowHeight
            let idealTop = anchor - height / 2
            let top = min(max(idealTop, viewport.minY + 8), max(viewport.minY + 8, visibleBottom - height - 8))
            // Bound each direction to half the menu's content span. A previously selected end item stays
            // stable on opening, and all choices remain reachable with a short relative scrub.
            let halfTravel = max(1, CGFloat(item.choices.count - 1) * menuRowHeight / 2)
            let upTravel = min(halfTravel, max(1, event.point.y - viewport.minY - 8))
            let downTravel = min(halfTravel, max(1, visibleBottom - 8 - event.point.y))
            let upStep = min(menuRowHeight, upTravel / max(1, initialIndex))
            let downStep = min(menuRowHeight, downTravel / max(1, CGFloat(item.choices.count - 1) - initialIndex))
            // Anchor to the layout rail, independently of the main lens's
            // expanded tracking geometry while the primary finger is held.
            let railX = railOrigin?.x ?? event.frame.minX
            let x = opensLeft ? railX - width - 10 : railX + width + 10
            withAnimation(.easeOut(duration: reduceMotion ? 0.12 : 0.2)) {
                scrub = Scrub(region: region ? item.id : nil, ownerRegion: map.region, mainIndex: event.index, items: item.choices,
                          frame: CGRect(x: x, y: top, width: width, height: height),
                          rowHeight: menuRowHeight, start: event.point, initialIndex: initialIndex,
                          upStep: upStep, downStep: downStep, preview: current)
            }
        case .moved:
            guard var active = scrub else { return }
            if active.move(to: event.point) {
                selectionChanged()
                if active.region == nil, !preview.active, let index = active.preview {
                    MapCoverage.warm(region: map.region, source: "clips", layer: active.items[index].id)
                }
            }
            scrub = active
        case .released:
            guard let active = scrub else { return }
            guard let preview = active.commitIndex else { dismissScrub(); return }
            // Release commits the displayed value, including a second-finger
            // preview that the primary finger has never subsequently moved.
            commitChoice(preview, from: active)
        case .dismissed:
            dismissScrub()
        }
    }

    private func orderedAreas(in region: String) -> [Catalog.Region.Area] {
        let areas = map.catalog.regions[region]?.areas ?? []
        return (map.catalog.regions[region]?.subregions ?? areas.map(\.id)).compactMap { id in areas.first { $0.id == id } }
    }

    private func subregionTitle(_ area: Catalog.Region.Area, region: String, short: Bool) -> String {
        let code = ["Valley_4": "VL", "Wuling": "WL", "Dijiang": "DJ", "Weekraid_1": "ES"][region] ?? region
        return map.messages.region[code + ".sub." + area.name + (short ? ".short" : ".name")] ?? area.name
    }

    private func regionTitle(_ key: String) -> String {
        map.messages.region[(["Valley_4": "VL", "Wuling": "WL", "Dijiang": "DJ", "Weekraid_1": "ES"][key] ?? key) + ".main"] ?? key
    }
}

private struct RailLocatorButton: View {
    let action: () -> Void
    @Environment(MapState.self) private var map
    @Environment(LocatorState.self) private var locator
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var asset: String {
        switch locator.viewMode {
        case .off: "locateclose"
        case .tracking: "locateopen"
        case .detached: "locatecurrent"
        }
    }
    private var following: Bool { locator.viewMode == .tracking }

    var body: some View {
        Button(action: action) {
            ZStack {
                OEMAssetImage(name: asset, template: true)
                    .scaledToFit()
                    .frame(width: 22, height: 22)
                    // Center the ink in the asymmetric locateclose SVG canvas.
                    .offset(x: asset == "locateclose" ? -1.435 : 0, y: asset == "locateclose" ? 1.410 : 0)
                    .foregroundStyle(Color(uiColor: following ? RailMetrics.selectedInk : RailMetrics.normalInk))
                    .transition(.opacity)
                    .id(asset)
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: RailMetrics.locatorFadeDuration), value: asset)
            .frame(width: 44, height: 44)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .oemGlass(in: Circle(), interactive: true)
        .accessibilityLabel(map.ui("mapControls.locationTracking"))
        .accessibilityAddTraits(following ? .isSelected : [])
    }
}

private struct LocatorOutsideTouch: UIViewRepresentable {
    let dismiss: () -> Void
    let locatorOnRight: Bool

    func makeUIView(context: Context) -> Probe { Probe() }
    func updateUIView(_ view: Probe, context: Context) {
        view.dismiss = dismiss
        view.locatorOnRight = locatorOnRight
    }

    final class Probe: UIView, UIGestureRecognizerDelegate {
        var dismiss: (() -> Void)?
        var locatorOnRight = false
        private lazy var witness: UITapGestureRecognizer = {
            let gesture = UITapGestureRecognizer(target: nil, action: nil)
            gesture.delegate = self
            gesture.cancelsTouchesInView = false
            gesture.delaysTouchesBegan = false
            gesture.delaysTouchesEnded = false
            return gesture
        }()

        override func willMove(toWindow newWindow: UIWindow?) {
            window?.removeGestureRecognizer(witness)
            newWindow?.addGestureRecognizer(witness)
            super.willMove(toWindow: newWindow)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            let hit = bounds.union(bounds.offsetBy(dx: locatorOnRight ? 48 : -48, dy: 0))
            if !hit.contains(touch.location(in: self)) { dismiss?() }
            return false
        }
    }
}

private struct MapSegment: Equatable {
    let id: String
    let title: String
    var asset: String?
    var glyph: String?
    var choices: [MapSegment] = []
}

struct RailShift {
    enum Phase: Equatable {
        case main(Int)
        case subswitch(Int)

        var index: Int {
            switch self {
            case .main(let index), .subswitch(let index): index
            }
        }
    }

    private(set) var phase: Phase
    private(set) var reference: CGPoint
    private var previousPoint: CGPoint
    private(set) var exitedParent: Int?
    let direction: CGFloat

    init(parent: Int, point: CGPoint, direction: CGFloat) {
        phase = .subswitch(parent)
        reference = point
        previousPoint = point
        self.direction = direction
    }

    mutating func move(to point: CGPoint, in frame: CGRect, row: Int, hasChoices: Bool) {
        let movingVertically = abs(point.y - previousPoint.y) > abs(point.x - previousPoint.x)
        let previousOffset = direction * (previousPoint.x - frame.midX)
        previousPoint = point
        let offset = direction * (point.x - frame.midX)
        let outward = direction * (point.x - reference.x)
        switch phase {
        case .subswitch(let parent):
            if outward > 0 { reference = point }
            let leadingEdge = direction > 0 ? frame.minX : frame.maxX
            let nearLeadingEdge = direction * (point.x - leadingEdge) <= 4
            if (-outward >= 16 && offset <= 12) || (-outward >= 12 && nearLeadingEdge) {
                phase = .main(row)
                exitedParent = row == parent ? parent : nil
                reference = point
            }
        case .main(let previousRow):
            phase = .main(row)
            if row != exitedParent { exitedParent = nil }
            // Near-rail vertical movement starts a new drag reference. Preserve
            // it as the finger begins an outward drag, including below 10pt.
            if offset < 10 && (movingVertically || previousRow != row || previousOffset >= 10) {
                reference = point
                return
            }
            if hasChoices && outward >= 20 && offset >= 18 && outward >= abs(point.y - reference.y) {
                openSubswitch(at: point)
            }
        }
    }

    func canDwell(at point: CGPoint, in frame: CGRect) -> Bool {
        guard case .main(let row) = phase, row != exitedParent else { return false }
        let offset = direction * (point.x - frame.midX)
        return offset >= -frame.width / 2 - 4 && offset < 10
    }

    func isSettled(at point: CGPoint, from anchor: CGPoint) -> Bool {
        hypot(point.x - anchor.x, point.y - anchor.y) <= 5
    }

    mutating func openSubswitch(at point: CGPoint) {
        phase = .subswitch(phase.index)
        reference = point
        previousPoint = point
    }

    func acceptsRelease(at point: CGPoint, in frame: CGRect) -> Bool {
        (frame.minY - 24...frame.maxY + 24).contains(point.y)
            && direction * (point.x - frame.midX) <= frame.width / 2 + 24
    }
}

private struct MapSegmentHold {
    enum Phase { case opened, moved, released, dismissed }

    let phase: Phase
    let index: Int
    let point: CGPoint
    let frame: CGRect
}

private struct MapSegments: UIViewRepresentable {
    struct HoldContext: Equatable {
        let viewport: CGRect
        let region: String
        let layoutDirection: LayoutDirection
        let opensLeft: Bool
    }

    struct LocatorContent {
        let map: MapState
        let state: LocatorState
        let action: () -> Void
    }

    let items: [MapSegment]
    let selected: Int?
    let rowHeight: CGFloat
    let locale: String
    var presentsMenu = false
    var holdContext: HoldContext?
    var locatorContent: LocatorContent?
    var onPress: ((String) -> Void)?
    let onSelect: (Int) -> Void
    var onChoice: ((Int, Int) -> Void)?
    var onHold: ((MapSegmentHold) -> Void)?
    @Environment(\.mapChromeForcesDark) private var forcesDark
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeUIView(context: Context) -> SegmentRail { SegmentRail() }

    func updateUIView(_ view: SegmentRail, context: Context) {
        let hasStyleOverride = view.traitOverrides.contains(UITraitUserInterfaceStyle.self)
        if forcesDark && !hasStyleOverride {
            view.traitOverrides.userInterfaceStyle = .dark
        } else if !forcesDark && hasStyleOverride {
            view.traitOverrides.remove(UITraitUserInterfaceStyle.self)
        }
        view.onPress = onPress
        view.onSelect = onSelect
        view.onChoice = onChoice
        view.onHold = onHold
        view.rowHeight = rowHeight
        view.locale = locale
        view.presentsMenu = presentsMenu
        view.holdContext = holdContext
        view.setLocator(locatorContent, animated: !reduceMotion)
        view.update(items: items, selected: selected)
    }

    static func dismantleUIView(_ view: SegmentRail, coordinator: ()) {
        view.cancelHold()
        view.stopPresentation()
        view.setLocator(nil, animated: false)
    }

    final class SegmentRail: UIView, UIGestureRecognizerDelegate, UITabBarDelegate {
        private let control = UITabBar()
        private var items: [MapSegment] = []
        private var tabs: [UITabBarItem] = []
        private var hasLaidOut = false
        private var presentedMenu = false
        private var locatorContent: LocatorContent?
        private var locatorView: (UIView & UIContentView)?
        private var locatorAnimator: UIViewPropertyAnimator?
        private var presentationCover: UIView?
        private var menuContainer: UIView?
        private var menuViewport: UIView?
        private var menuRevealHeight: CGFloat?
        private var presentationBlur: UIVisualEffectView?
        private var presentationFocus: UIViewPropertyAnimator?
        private var presentationGeneration = 0
        private var presentationAnimators: [UIViewPropertyAnimator] = []
        private var presentationLink: CADisplayLink?
        private var presentationFrames = 0
        private var presentationReadyAfter: CFTimeInterval = 0
        var presentsMenu = false {
            didSet {
                if presentsMenu && !presentedMenu {
                    alpha = 0
                    if menuContainer == nil {
                        let viewport = UIView()
                        viewport.clipsToBounds = true
                        viewport.layer.cornerRadius = 22
                        viewport.layer.cornerCurve = .continuous
                        addSubview(viewport)
                        let container = UIView()
                        viewport.addSubview(container)
                        container.addSubview(control)
                        menuViewport = viewport
                        menuContainer = container
                    }
                }
            }
        }
        private var renderedRowHeight: CGFloat = 0
        private var renderedLocale = ""
        private var normalInk = UIColor.label
        private var renderedNormalInk: UIColor?
        private struct ArtworkKey: Hashable {
            let asset: String?
            let glyph: String?
            let locale: String
            let scale: CGFloat
            let color: UIColor
        }

        private static let artworkCache: NSCache<ArtworkCacheKey, UIImage> = {
            let cache = NSCache<ArtworkCacheKey, UIImage>()
            cache.totalCostLimit = 12 * 1024 * 1024
            return cache
        }()

        private final class ArtworkCacheKey: NSObject {
            let value: ArtworkKey
            init(_ value: ArtworkKey) { self.value = value }
            override var hash: Int { value.hashValue }
            override func isEqual(_ object: Any?) -> Bool { (object as? ArtworkCacheKey)?.value == value }
        }

        private var normalImageAssets: [String: UIImageAsset] = [:]
        private var accessibleSegments: [String: SegmentElement] = [:]
        private var shift: RailShift?
        private var heldIndex: Int? { shift?.phase.index }
        private var dwellTask: Task<Void, Never>?
        private var dwellAnchor: CGPoint?
        private var suppressSelection = false
        private var committedSelection: Int?
        private var pendingSelection: Int?
        private var touchGeneration = 0
        private let railFeedback = UISelectionFeedbackGenerator()
        private let shiftFeedback = UIImpactFeedbackGenerator(style: .medium)
        private var feedbackIndex: Int?
        private lazy var tracking = TouchObserver(update: { [weak self] point, began in
            self?.trackFeedback(at: point, began: began)
        }, finish: { [weak self] ended in self?.finishTouch(commit: ended) })
        private lazy var hold = HoldGesture(target: self, action: #selector(didHold))
        var rowHeight: CGFloat = 44
        var locale = "en-US"
        var onPress: ((String) -> Void)?
        var onSelect: ((Int) -> Void)?
        var onChoice: ((Int, Int) -> Void)?
        var onHold: ((MapSegmentHold) -> Void)?
        var holdContext: HoldContext? {
            didSet {
                guard oldValue != holdContext else { return }
                cancelHold()
                semanticContentAttribute = holdContext?.layoutDirection == .rightToLeft ? .forceRightToLeft : .forceLeftToRight
                hold.isEnabled = holdContext != nil
            }
        }

        override init(frame: CGRect) {
            super.init(frame: frame)
            control.transform = CGAffineTransform(rotationAngle: .pi / 2)
            control.semanticContentAttribute = .forceLeftToRight
            control.itemPositioning = .fill
            control.traitOverrides.horizontalSizeClass = .regular
            setInk(normal: RailMetrics.normalInk, selected: RailMetrics.selectedInk)
            control.delegate = self
            addSubview(control)
            hold.minimumPressDuration = 0.17
            hold.allowableMovement = 12
            hold.cancelsTouchesInView = true
            hold.delaysTouchesBegan = true
            hold.isEnabled = false
            hold.delegate = self
            addGestureRecognizer(hold)
            tracking.cancelsTouchesInView = false
            tracking.delaysTouchesEnded = false
            tracking.delegate = self
            addGestureRecognizer(tracking)
            control.accessibilityElementsHidden = true
            isAccessibilityElement = false
            registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (rail: SegmentRail, _) in
                rail.refreshNormalImages()
            }
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func setInk(normal: UIColor, selected: UIColor) {
            normalInk = normal
            control.tintColor = selected
            control.unselectedItemTintColor = normal
            let appearance = UITabBarAppearance(barAppearance: control.standardAppearance)
            for layout in [appearance.stackedLayoutAppearance, appearance.inlineLayoutAppearance, appearance.compactInlineLayoutAppearance] {
                layout.normal.iconColor = normal
                layout.selected.iconColor = selected
            }
            control.standardAppearance = appearance
            control.scrollEdgeAppearance = appearance
        }

        func setLocator(_ content: LocatorContent?, animated: Bool) {
            let previous = locatorContent
            locatorContent = content
            if let content, previous?.map !== content.map || previous?.state !== content.state {
                // Keep the hosted glass button when only the callbacks or rail selection change.
                let configuration = UIHostingConfiguration {
                    RailLocatorButton { [weak self] in self?.locatorContent?.action() }
                        .environment(content.map)
                        .environment(content.state)
                }.margins(.all, 0)
                if let locatorView {
                    locatorView.configuration = configuration
                } else {
                    let view = configuration.makeContentView()
                    view.backgroundColor = .clear
                    view.alpha = 0
                    addSubview(view)
                    locatorView = view
                }
            }
            let shouldAnimate = animated && hasLaidOut && window != nil && !UIAccessibility.isReduceMotionEnabled
            if (previous == nil) != (content == nil) || (!shouldAnimate && locatorAnimator != nil) {
                updateLocatorVisibility(animated: shouldAnimate)
            }
        }

        private func updateLocatorVisibility(animated: Bool) {
            guard let view = locatorView else { return }
            let visible = locatorContent != nil
            if let animator = locatorAnimator {
                let alpha = view.layer.presentation().map { CGFloat($0.opacity) } ?? view.alpha
                animator.stopAnimation(true)
                locatorAnimator = nil
                view.alpha = alpha
            }
            view.isUserInteractionEnabled = visible
            view.accessibilityElementsHidden = !visible
            setNeedsLayout()

            let changes = { view.alpha = visible ? 1 : 0 }
            let finish: () -> Void = { [weak self, weak view] in
                guard let self else { return }
                if !visible {
                    view?.removeFromSuperview()
                    self.locatorView = nil
                }
                self.locatorAnimator = nil
            }
            guard animated else {
                UIView.performWithoutAnimation(changes)
                finish()
                return
            }
            let animator = UIViewPropertyAnimator(duration: RailMetrics.locatorFadeDuration, curve: .easeInOut,
                                                  animations: changes)
            animator.isUserInteractionEnabled = true
            animator.addCompletion { _ in finish() }
            locatorAnimator = animator
            animator.startAnimation()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            let height = CGFloat(items.count) * rowHeight + 2 * RailMetrics.endPadding + (locatorContent != nil ? 56 : 0)
            // Initial glyph geometry must be settled before presentation. During
            // item changes UIKit owns both capsule and locator geometry so they
            // start together, independent of SwiftUI's host-frame transaction.
            guard bounds.width > 0, hasLaidOut || abs(bounds.height - height) < 0.5 else { return }

            let changingItems = hasPendingItems
            if !hasLaidOut {
                UIView.performWithoutAnimation {
                    layoutControl()
                    control.setItems(tabs, animated: false)
                    applySelection(animated: false)
                    control.layoutIfNeeded()
                }
                hasLaidOut = true
                presentMenuIfNeeded()
            } else if changingItems {
                // Retain a surviving selection before UIKit moves its existing
                // items and fades inserted/removed items along the rotated rail.
                let target = selection
                UIView.performWithoutAnimation {
                    if let target, control.items?.contains(where: { $0 === target }) == true {
                        control.selectedItem = target
                    }
                    control.layoutIfNeeded()
                }
                if window != nil && !UIAccessibility.isReduceMotionEnabled {
                    UIView.animate(withDuration: 0.3, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseInOut]) {
                        self.layoutControl()
                    }
                } else {
                    layoutControl()
                }
                control.setItems(tabs, animated: window != nil && !UIAccessibility.isReduceMotionEnabled)
                applySelection(animated: false)
            } else {
                layoutControl()
            }
            updateAccessibility()

        }

        private func layoutControl() {
            // The regular-width native layout reserves 40pt at each horizontal
            // end. A 40pt pitch gives a 36pt circular lens inside a 44pt shell;
            // rotation preserves the original mask scale and native refraction.
            control.bounds = CGRect(x: 0, y: 0, width: CGFloat(items.count) * rowHeight + 80, height: 83)
            let height = CGFloat(items.count) * rowHeight + 2 * RailMetrics.endPadding
            if let menuContainer {
                layoutMenuViewport()
                control.center = CGPoint(x: menuContainer.bounds.midX - 0.5, y: height / 2)
            } else {
                control.center = CGPoint(x: bounds.midX - 0.5, y: height / 2)
            }
            locatorView?.frame = CGRect(x: 0, y: height + 12, width: 44, height: 44)
        }

        private func layoutMenuViewport() {
            guard let menuViewport, let menuContainer else { return }
            let height = CGFloat(items.count) * rowHeight + 2 * RailMetrics.endPadding
            menuViewport.bounds = CGRect(x: 0, y: 0, width: bounds.width, height: menuRevealHeight ?? height)
            menuViewport.center = CGPoint(x: bounds.midX, y: height / 2)
            // Keep the row layout full-sized as the clipping viewport grows.
            // The pop transforms that whole viewport uniformly, without squeezing rows.
            menuContainer.bounds = CGRect(x: 0, y: 0, width: bounds.width, height: height)
            menuContainer.center = CGPoint(x: menuViewport.bounds.midX, y: menuViewport.bounds.midY)
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil {
                cancelHold()
                stopPresentation()
                if locatorAnimator != nil { updateLocatorVisibility(animated: false) }
                if presentsMenu {
                    presentedMenu = false
                    alpha = 0
                }
            } else if hasLaidOut {
                presentMenuIfNeeded()
            }
        }

        private func presentMenuIfNeeded() {
            guard presentsMenu, !presentedMenu, let window else { return }
            presentedMenu = true
            presentationGeneration += 1
            let generation = presentationGeneration
            // Capture only this app's pre-popup backdrop while the capsule is
            // invisible. Its non-interactive cover lets the real native material
            // complete two displayed frames before revealing glass and glyphs
            // together; changing the material's alpha during setup delays it.
            let rect = convert(bounds, to: window).intersection(window.bounds)
            if let cover = window.resizableSnapshotView(from: rect, afterScreenUpdates: false, withCapInsets: .zero) {
                cover.frame = convert(rect, from: window)
                cover.isUserInteractionEnabled = false
                cover.accessibilityElementsHidden = true
                addSubview(cover)
                presentationCover = cover
            }
            if !UIAccessibility.isReduceMotionEnabled, let menuContainer {
                // Reveal a cropped, full-size native capsule from the center;
                // the stationary backdrop cover never moves with its viewport.
                menuRevealHeight = menuContainer.bounds.height * 0.55
                layoutMenuViewport()
                menuViewport?.transform = CGAffineTransform(translationX: 0, y: 6).scaledBy(x: 0.72, y: 0.72)
                let blur = UIVisualEffectView(effect: nil)
                blur.frame = menuContainer.bounds
                blur.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                blur.layer.cornerRadius = menuContainer.bounds.width / 2
                blur.layer.cornerCurve = .continuous
                blur.clipsToBounds = true
                blur.isUserInteractionEnabled = false
                blur.accessibilityElementsHidden = true
                menuContainer.addSubview(blur)
                presentationBlur = blur
                // Scrub only a small portion of the effect's full range so the
                // initial glyph blur is gentle, independent of reveal duration.
                let focus = UIViewPropertyAnimator(duration: 1, curve: .linear) {
                    blur.effect = UIBlurEffect(style: .systemUltraThinMaterial)
                }
                focus.scrubsLinearly = true
                focus.pauseAnimation()
                focus.fractionComplete = 0.20
                focus.addCompletion { [weak self] _ in
                    guard let self, self.presentationGeneration == generation else { return }
                    self.presentationBlur?.removeFromSuperview()
                    self.presentationBlur = nil
                    self.presentationFocus = nil
                }
                presentationFocus = focus
            }
            alpha = presentationCover == nil ? 0 : 1
            presentationFrames = 3
            presentationReadyAfter = CACurrentMediaTime() + 1.0 / 30.0
            let link = CADisplayLink(target: self, selector: #selector(advancePresentation))
            OEMDisplayRefresh.configure(link, for: self)
            presentationLink = link
            link.add(to: .main, forMode: .common)
        }

        @objc private func advancePresentation() {
            presentationFrames -= 1
            guard presentationFrames <= 0, CACurrentMediaTime() >= presentationReadyAfter else { return }
            presentationLink?.invalidate()
            presentationLink = nil
            guard window != nil else { return }
            let reduceMotion = UIAccessibility.isReduceMotionEnabled
            let generation = presentationGeneration
            if reduceMotion {
                if let presentationFocus, presentationFocus.state == .active { presentationFocus.stopAnimation(true) }
                presentationFocus = nil
                presentationBlur?.removeFromSuperview()
                presentationBlur = nil
                menuRevealHeight = nil
                menuViewport?.transform = .identity
                layoutMenuViewport()
            }
            let reveal = UIViewPropertyAnimator(duration: reduceMotion ? 0.12 : 0.07, curve: .easeOut) { [weak self] in
                self?.presentationCover?.alpha = 0
                self?.alpha = 1
            }
            reveal.addCompletion { [weak self] _ in
                guard let self, self.presentationGeneration == generation else { return }
                self.presentationCover?.removeFromSuperview()
                self.presentationCover = nil
                if reduceMotion {
                    self.presentationAnimators.removeAll()
                } else if let focus = self.presentationFocus {
                    // Sharpen only after the cover has revealed the material,
                    // so a short focus animation remains visible to the user.
                    focus.isReversed = true
                    focus.continueAnimation(withTimingParameters: UICubicTimingParameters(animationCurve: .easeOut),
                                            durationFactor: 0.12)
                }
            }
            presentationAnimators = [reveal]
            if !reduceMotion {
                let pop = UIViewPropertyAnimator(duration: 0.38, dampingRatio: 0.56) { [weak self] in
                    self?.menuRevealHeight = nil
                    self?.menuViewport?.transform = .identity
                    self?.layoutMenuViewport()
                }
                pop.addCompletion { [weak self] _ in
                    guard let self, self.presentationGeneration == generation else { return }
                    self.presentationAnimators.removeAll()
                }
                presentationAnimators.append(pop)
            }
            presentationAnimators.forEach { $0.startAnimation() }
        }

        func update(items: [MapSegment], selected: Int?) {
            committedSelection = selected
            if self.items != items { cancelHold() }
            let refreshImages = renderedRowHeight != rowHeight || renderedLocale != locale || renderedNormalInk?.isEqual(normalInk) != true
            var changedImages = false
            if self.items != items || refreshImages {
                let previous = Dictionary(uniqueKeysWithValues: zip(self.items, tabs).map {
                    ($0.0.id, (segment: $0.0, tab: $0.1))
                })
                if self.items.map(\.id) != items.map(\.id) {
                    normalImageAssets = normalImageAssets.filter { id, _ in items.contains { $0.id == id } }
                    touchGeneration += 1
                    pendingSelection = nil
                }
                self.items = items
                renderedRowHeight = rowHeight
                renderedLocale = locale
                renderedNormalInk = normalInk
                UIView.performWithoutAnimation {
                    tabs = items.enumerated().map { index, item in
                        let existing = previous[item.id]
                        let tab = existing?.tab ?? UITabBarItem()
                        if refreshImages || existing?.segment.asset != item.asset || existing?.segment.glyph != item.glyph || existing == nil {
                            let scale = max(traitCollection.displayScale, UIScreen.main.scale, 3) * 2
                            let mask = renderedImage(for: item, color: .white, scale: scale)
                            // UIKit owns the lens clipping; selection changes retain
                            // the same image objects and their identical geometry.
                            tab.image = normalImage(for: item, scale: mask.scale)
                            tab.selectedImage = mask.withRenderingMode(.alwaysTemplate)
                            changedImages = true
                        }
                        tab.tag = index
                        tab.accessibilityLabel = item.title
                        return tab
                    }
                }
            }
            if !hasLaidOut || hasPendingItems {
                setNeedsLayout()
            } else {
                applySelection(animated: !changedImages && window != nil)
            }
            updateAccessibility()
        }

        private var hasPendingItems: Bool {
            !(control.items ?? []).elementsEqual(tabs, by: { $0 === $1 })
        }

        private var selection: UITabBarItem? {
            (heldIndex ?? committedSelection).flatMap { index in tabs.first { $0.tag == index } }
        }

        private func applySelection(animated: Bool) {
            let target = selection
            if control.selectedItem !== target {
                let changes = {
                    self.control.selectedItem = target
                    self.control.layoutIfNeeded()
                }
                if animated && !UIAccessibility.isReduceMotionEnabled {
                    UIView.animate(withDuration: 0.16, delay: 0,
                                   options: [.beginFromCurrentState, .allowUserInteraction], animations: changes)
                } else {
                    UIView.performWithoutAnimation(changes)
                }
            }
        }

        func tabBar(_ tabBar: UITabBar, didSelect item: UITabBarItem) {
            guard !suppressSelection, heldIndex == nil, items.indices.contains(item.tag) else {
                control.selectedItem = control.items?.first { $0.tag == (heldIndex ?? committedSelection) }
                return
            }
            pendingSelection = item.tag
            updateAccessibility()

        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            // The locator shares this native animation container, but retains its
            // own button interaction instead of entering layer hold tracking.
            if locatorContent != nil, touch.location(in: self).y >= CGFloat(items.count) * rowHeight + 2 * RailMetrics.endPadding {
                return false
            }
            if gestureRecognizer === tracking && heldIndex == nil {
                touchGeneration += 1
                suppressSelection = false
                pendingSelection = nil
            }
            return heldIndex == nil
        }

        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === tracking { return true }
            guard !items.isEmpty else { return false }
            let index = segment(at: gestureRecognizer.location(in: self))
            return onHold != nil && items.indices.contains(index) && items[index].choices.count > 1
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            (gestureRecognizer === tracking || gestureRecognizer === hold || otherGestureRecognizer === tracking) &&
                (otherGestureRecognizer === hold || otherGestureRecognizer === tracking ||
                 otherGestureRecognizer.view === control || otherGestureRecognizer.view?.isDescendant(of: control) == true)
        }

        private func trackFeedback(at point: CGPoint, began: Bool) {
            guard !presentsMenu, !suppressSelection, heldIndex == nil, !items.isEmpty else { return }
            if began {
                feedbackIndex = committedSelection
                railFeedback.prepare()
            }
            let index = segment(at: point)
            guard feedbackIndex != index else { return }
            feedbackIndex = index
            if began { onPress?(items[index].id) }
            railFeedback.selectionChanged()
            railFeedback.prepare()
        }

        private func finishTouch(commit: Bool) {
            // UITabBar may notify on touch-down. Settle its final callback before
            // committing once at release; a held submenu owns its own commit.
            let generation = touchGeneration
            let commit = commit && !suppressSelection
            DispatchQueue.main.async { [weak self] in
                guard let self, generation == self.touchGeneration else { return }
                let choice = self.pendingSelection
                self.pendingSelection = nil
                if commit, !self.suppressSelection, let choice {
                    self.onSelect?(choice)
                } else {
                    self.control.selectedItem = self.control.items?.first { $0.tag == (self.heldIndex ?? self.committedSelection) }
                }

            }
        }

        private final class TouchObserver: UIGestureRecognizer {
            private let update: (CGPoint, Bool) -> Void
            private let finish: (Bool) -> Void
            private var primary: UITouch?
            init(update: @escaping (CGPoint, Bool) -> Void, finish: @escaping (Bool) -> Void) {
                self.update = update
                self.finish = finish
                super.init(target: nil, action: nil)
            }
            override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
            override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
            override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
                if primary == nil, let touch = touches.first {
                    primary = touch
                    update(touch.location(in: view), true)
                }
                for touch in touches where touch !== primary { ignore(touch, for: event) }
            }
            override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
                if let primary, touches.contains(primary) { update(primary.location(in: view), false) }
            }
            override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
                guard let primary, touches.contains(primary) else { return }
                finish(true)
                state = .failed
            }
            override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
                guard let primary, touches.contains(primary) else { return }
                finish(false)
                state = .failed
            }
            override func reset() {
                super.reset()
                primary = nil
            }
        }

        private final class HoldGesture: UILongPressGestureRecognizer {
            private var primaryTouch: UITouch?

            override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
                if primaryTouch == nil { primaryTouch = touches.first }
                let primary = touches.filter { $0 === primaryTouch }
                // Track only the initiating finger. Submenu touches belong to a
                // sibling rail; extra touches on this rail must not end the hold.
                for touch in touches where touch !== primaryTouch { ignore(touch, for: event) }
                if !primary.isEmpty { super.touchesBegan(Set(primary), with: event) }
            }

            func primaryLocation(in view: UIView) -> CGPoint? {
                primaryTouch?.location(in: view)
            }

            override func reset() {
                super.reset()
                primaryTouch = nil
            }

            override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
        }

        private func cancelControlTracking(in view: UIView) {
            // Stop UIKit's active lens without cancelling the ancestor hold.
            // Disabling the view itself would cancel the submenu touch sequence.
            for recognizer in view.gestureRecognizers ?? [] where recognizer.isEnabled {
                recognizer.isEnabled = false
                recognizer.isEnabled = true
            }
            for child in view.subviews { cancelControlTracking(in: child) }
        }

        @objc private func didHold(_ gesture: HoldGesture) {
            if gesture.state == .cancelled || gesture.state == .failed {
                cancelHold()
                return
            }
            guard let (point, frame) = holdGeometry() else {
                cancelHold()
                return
            }
            let row = segment(at: CGPoint(x: 0, y: point.y - frame.minY))
            switch gesture.state {
            case .began:
                let direction: CGFloat = holdContext?.opensLeft == true ? -1 : 1
                shift = RailShift(parent: row, point: point, direction: direction)
                suppressSelection = true
                pendingSelection = nil
                cancelControlTracking(in: control)
                showHeldSelection()
                openSubswitch(row, at: point, in: frame)
            case .changed:
                moveHold(to: point, in: frame, row: row)
            case .ended:
                finishHold(at: point, in: frame)
            default:
                break
            }
        }

        private func holdGeometry() -> (CGPoint, CGRect)? {
            guard !items.isEmpty, let coordinateView = window?.rootViewController?.view,
                  let point = hold.primaryLocation(in: coordinateView) else { return nil }
            // SwiftUI's global layout follows the hosting view's orientation. Window-base coordinates can
            // retain portrait axes while the controller rotates, so use the same oriented view for both.
            let capsule = CGRect(x: 0, y: 0, width: bounds.width,
                                 height: CGFloat(items.count) * rowHeight + 2 * RailMetrics.endPadding)
            return (point, convert(capsule, to: coordinateView))
        }

        private func moveHold(to point: CGPoint, in frame: CGRect, row: Int) {
            guard var next = shift else { return }
            let previous = next.phase
            let hasChoices = items[row].choices.count > 1
            next.move(to: point, in: frame, row: row, hasChoices: hasChoices)
            shift = next

            switch (previous, next.phase) {
            case (.subswitch(let parent), .main):
                onHold?(.init(phase: .dismissed, index: parent, point: point, frame: frame))
                playShiftFeedback()
                showHeldSelection()
            case (.main, .subswitch(let parent)):
                showHeldSelection()
                openSubswitch(parent, at: point, in: frame)
            case (.subswitch(let parent), .subswitch):
                onHold?(.init(phase: .moved, index: parent, point: point, frame: frame))
            case (.main(let oldRow), .main(let row)):
                if oldRow != row {
                    cancelDwell()
                    showHeldSelection()
                    railFeedback.selectionChanged()
                    railFeedback.prepare()
                }
            }
            if hasChoices && next.canDwell(at: point, in: frame) {
                armDwell(at: point, row: row)
            } else {
                cancelDwell()
            }
        }

        private func armDwell(at point: CGPoint, row: Int) {
            if let dwellAnchor, shift?.isSettled(at: point, from: dwellAnchor) == true { return }
            cancelDwell()
            dwellAnchor = point
            dwellTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(280))
                guard !Task.isCancelled, let self else { return }
                self.dwellTask = nil
                self.dwellAnchor = nil
                guard var shift = self.shift, shift.phase == .main(row),
                      let (location, frame) = self.holdGeometry(),
                      shift.canDwell(at: location, in: frame),
                      shift.isSettled(at: location, from: point) else { return }
                shift.openSubswitch(at: location)
                self.shift = shift
                self.openSubswitch(row, at: location, in: frame)
            }
        }

        private func cancelDwell() {
            dwellTask?.cancel()
            dwellTask = nil
            dwellAnchor = nil
        }

        private func openSubswitch(_ index: Int, at point: CGPoint, in frame: CGRect) {
            cancelDwell()
            playShiftFeedback()
            onHold?(.init(phase: .opened, index: index, point: point, frame: frame))
        }

        private func playShiftFeedback() {
            shiftFeedback.impactOccurred(intensity: 0.85)
            shiftFeedback.prepare()
        }

        private func showHeldSelection() {
            applySelection(animated: true)
            updateAccessibility()
        }

        private func finishHold(at point: CGPoint, in frame: CGRect) {
            cancelDwell()
            guard let shift else { return }
            self.shift = nil
            switch shift.phase {
            case .subswitch(let parent):
                onHold?(.init(phase: .released, index: parent, point: point, frame: frame))
            case .main(let row):
                if shift.acceptsRelease(at: point, in: frame), let onSelect {
                    committedSelection = row
                    onSelect(row)
                }
            }
            showHeldSelection()
        }

        func cancelHold() {
            cancelDwell()
            guard let shift else { return }
            self.shift = nil
            if hold.isEnabled {
                hold.isEnabled = false
                hold.isEnabled = true
            }
            showHeldSelection()
            if case .subswitch(let parent) = shift.phase {
                // Item and context changes can arrive inside updateUIView.
                // Dismiss the SwiftUI popup after that update has returned.
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.shift == nil else { return }
                    self.onHold?(.init(phase: .dismissed, index: parent, point: .zero, frame: .zero))
                }
            }
        }

        private func segment(at point: CGPoint) -> Int {
            return min(items.count - 1, max(0, Int(floor((point.y - RailMetrics.endPadding) / max(1, rowHeight)))))
        }

        private func normalImage(for item: MapSegment, scale: CGFloat) -> UIImage {
            let asset = UIImageAsset()
            for style in [UIUserInterfaceStyle.light, .dark] {
                let traits = UITraitCollection {
                    $0.displayScale = scale
                    $0.userInterfaceStyle = style
                }
                let image = renderedImage(for: item, color: normalInk.resolvedColor(with: traits), scale: scale)
                    .withRenderingMode(.alwaysOriginal)
                asset.register(image, with: traits)
            }
            // UIImage holds its asset weakly. Keep both appearances available
            // for the lifetime of the corresponding tab.
            normalImageAssets[item.id] = asset
            return normalImage(from: asset, scale: scale)
        }

        private func normalImage(from asset: UIImageAsset, scale: CGFloat) -> UIImage {
            let traits = traitCollection.modifyingTraits { $0.displayScale = scale }
            return asset.image(with: traits).withRenderingMode(.alwaysOriginal)
        }

        private func refreshNormalImages() {
            // Resolve at the backing scale when UIKit's display traits change.
            for (item, tab) in zip(items, tabs) {
                guard let asset = normalImageAssets[item.id], let scale = tab.image?.scale else { continue }
                tab.image = normalImage(from: asset, scale: scale)
            }
        }

        private func renderedImage(for item: MapSegment, color: UIColor, scale: CGFloat) -> UIImage {
            let key = ArtworkCacheKey(.init(asset: item.asset, glyph: item.glyph,
                                           locale: item.glyph == nil ? "" : locale, scale: scale, color: color))
            if let cached = Self.artworkCache.object(forKey: key) { return cached }
            let side: CGFloat = 34
            let iconSize: CGFloat = 22
            let canvas = CGSize(width: side, height: side)
            let format = UIGraphicsImageRendererFormat()
            format.scale = scale
            let image = UIGraphicsImageRenderer(size: canvas, format: format).image { context in
                let cg = context.cgContext
                cg.saveGState()
                // The inline layout offsets the image 3pt toward the empty
                // title. Rotation turns the compensation into a 3pt lift.
                cg.translateBy(x: side / 2 - 3, y: side / 2)
                cg.rotate(by: -.pi / 2)
                if let asset = item.asset,
                   let source = OEMResources.icon(asset) ?? OEMResources.image("Rendered/" + asset + ".png") {
                    let fit = min(iconSize / source.size.width, iconSize / source.size.height)
                    let size = CGSize(width: source.size.width * fit, height: source.size.height * fit)
                    source.draw(in: CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height))
                } else if let glyph = item.glyph {
                    let text = OEMType.subregionText(glyph, size: 18, locale: locale, color: .white)
                    let size = text.size()
                    let fit = min(1, 26 / size.width, 26 / size.height)
                    cg.translateBy(x: 0, y: -1)
                    cg.scaleBy(x: fit, y: fit)
                    text.draw(at: CGPoint(x: -size.width / 2, y: -size.height / 2))
                }
                cg.restoreGState()
                cg.setBlendMode(.sourceIn)
                cg.setFillColor(color.cgColor)
                cg.fill(CGRect(origin: .zero, size: canvas))
            }
            Self.artworkCache.setObject(image, forKey: key, cost: Int(side * side * scale * scale * 4))
            return image
        }

        func stopPresentation() {
            presentationGeneration += 1
            if let presentationFocus, presentationFocus.state == .active { presentationFocus.stopAnimation(true) }
            presentationFocus = nil
            for animator in presentationAnimators where animator.state == .active { animator.stopAnimation(true) }
            presentationAnimators.removeAll()
            presentationBlur?.effect = nil
            presentationBlur?.removeFromSuperview()
            presentationBlur = nil
            menuRevealHeight = nil
            UIView.performWithoutAnimation {
                menuViewport?.transform = .identity
                layoutMenuViewport()
            }
            presentationLink?.invalidate()
            presentationLink = nil
            presentationCover?.removeFromSuperview()
            presentationCover = nil
        }

        private func updateAccessibility() {
            // The rotated control's public container describes each item in top-to-bottom order, including
            // full localized subregion names as actions so choosing a subregion does not require a drag.
            accessibilityElements = items.enumerated().map { index, item in
                let element = accessibleSegments[item.id] ?? SegmentElement(accessibilityContainer: self)
                accessibleSegments[item.id] = element
                element.accessibilityIdentifier = "rail." + item.id
                element.accessibilityLabel = item.title
                element.accessibilityTraits = index == control.selectedItem?.tag ? [.button, .selected] : [.button]
                element.accessibilityFrameInContainerSpace = items.count == 1 ? CGRect(x: 0, y: 0, width: bounds.width, height: rowHeight + 2 * RailMetrics.endPadding) : CGRect(x: 0, y: RailMetrics.endPadding + CGFloat(index) * rowHeight,
                                                                    width: bounds.width, height: rowHeight)
                element.activate = { [weak self] in
                    guard let self else { return }
                    if !self.presentsMenu, self.committedSelection != index {
                        self.railFeedback.prepare()
                        self.railFeedback.selectionChanged()
                    }
                    self.onSelect?(index)
                }
                if element.choices != item.choices {
                    element.choices = item.choices
                    let id = item.id
                    element.accessibilityCustomActions = item.choices.enumerated().map { choice, child in
                        UIAccessibilityCustomAction(name: child.title) { [weak self] _ in
                            guard let self, let index = self.items.firstIndex(where: { $0.id == id }) else { return false }
                            self.onChoice?(index, choice)
                            return true
                        }
                    }
                }
                return element
            }
            if locatorContent != nil, let locatorView { accessibilityElements?.append(locatorView) }
        }
    }

    private final class SegmentElement: UIAccessibilityElement {
        var choices: [MapSegment] = []
        var activate: (() -> Void)?
        override func accessibilityActivate() -> Bool {
            activate?()
            return true
        }
    }
}

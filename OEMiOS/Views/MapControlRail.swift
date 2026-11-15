import SwiftUI

struct MapControlRail: View {
    @Binding var scale: CGFloat
    let onRecenter: () -> Void
    @Environment(MapState.self) private var map

    var body: some View {
        VStack(spacing: 6) {
            ScaleButton(glyph: "+", label: "Zoom in") {
                withAnimation { scale = min(map.maximumMapScale, scale * 1.25) }
            }.disabled(scale >= map.maximumMapScale).opacity(scale >= map.maximumMapScale ? 0.5 : 1)
            ZoomSlider(scale: $scale, height: 144, maximum: map.maximumMapScale)
            ScaleButton(glyph: "−", label: "Zoom out") {
                withAnimation { scale = max(0.25, scale / 1.25) }
            }.disabled(scale <= 0.25).opacity(scale <= 0.25 ? 0.5 : 1)
            AssetScaleButton(asset: "locateopen", label: "Center map", action: onRecenter)
                .padding(.top, 3)
        }
        .padding(.trailing, 16)
    }
}

private struct ZoomSlider: View {
    @Binding var scale: CGFloat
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
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                let ratio = 1 - min(max(value.location.y / proxy.size.height, 0), 1)
                scale = 0.25 + ratio * (maximum - 0.25)
            })
        }
        .frame(width: 24, height: height)
        .accessibilityLabel("Map zoom")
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

enum RailMetrics {
    static let width: CGFloat = 44
    static let endPadding: CGFloat = 2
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
    let compact: Bool
    let viewport: CGRect
    let preferredTop: CGFloat
    var bottomClearance: CGFloat = 0
    var onLocate: (() -> Void)?
    var enabled = true
    @Environment(MapState.self) private var map
    @Environment(LocatorState.self) private var locator
    @State private var railOrigin: CGPoint?
    @State private var scrub: Scrub?
    @State private var selectionFeedback = UIImpactFeedbackGenerator(style: .medium)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let regions = ["Valley_4", "Wuling", "Dijiang", "Weekraid_1"]
    private var width: CGFloat { RailMetrics.width }
    private var hasLayers: Bool { map.supportsSatellite || availableLayers.count > 1 }
    private var controlHeight: CGFloat {
        capsuleHeight(regions.count) + (hasLayers ? 12 + capsuleHeight(layerItems.count) : 0)
            + (onLocate != nil ? 12 + width : 0)
    }
    private func capsuleHeight(_ count: Int) -> CGFloat {
        count == 1 ? width : rowHeight * CGFloat(count) + 2 * RailMetrics.endPadding
    }
    private let rowHeight: CGFloat = 40
    private var visibleBottom: CGFloat { viewport.maxY - bottomClearance }
    private var availableLayers: [String] {
        let layers = map.catalog.regions[map.region]?.layers["clips"] ?? []
        return ["_l4", "_l3", "_l2", "_l1", "", "_b1", "_b2", "_b3", "_b4"].filter { $0.isEmpty || layers.contains($0) }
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
        let floors = availableLayers.map { layer in
            MapSegment(id: layer, title: layer.isEmpty ? "M" : String(layer.dropFirst()).uppercased(),
                       glyph: layer.isEmpty ? "M" : String(layer.dropFirst()).uppercased())
        }
        let normal = MapSegment(id: "map", title: map.ui("mapControls.layerSelect"), asset: "layer", choices: floors)
        if map.supportsSatellite {
            return [MapSegment(id: "satellite", title: map.ui("mapControls.satellite"), asset: "_Satellite"), normal]
        }
        return [normal]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            NativeMapSegments(items: regionItems, selected: regions.firstIndex(of: scrub?.region ?? map.region), rowHeight: rowHeight, locale: map.language,
                              onSelect: { index in
                map.selectRegion(regions[index])
            },
                              onChoice: { index, choice in
                let id = regionItems[index].choices[choice].id
                if map.region != regions[index] || map.currentSubregion != id { selectionChanged() }
                map.selectSubregion(id, in: regions[index])
            }, onHold: { event in handleHold(event, items: regionItems, region: true) })
            .frame(width: width, height: capsuleHeight(regions.count))

            if hasLayers {
                NativeMapSegments(items: layerItems,
                                  selected: layerItems.firstIndex { $0.id == (map.tileSource == "satellite" ? "satellite" : "map") },
                                  rowHeight: rowHeight, locale: map.language,
                                  locatorContent: onLocate.map { action in
                                      AnyView(RailLocatorButton(action: action).environment(map).environment(locator))
                                  }, onSelect: { index in
                    let satellite = layerItems[index].id == "satellite"
                    map.satellite = satellite
                    map.layer = ""
                }, onChoice: { index, choice in
                    let layer = layerItems[index].choices[choice].id
                    if map.satellite || map.layer != layer { selectionChanged() }
                    map.satellite = false
                    map.layer = layer
                }, onHold: { event in handleHold(event, items: layerItems, region: false) })
                .frame(width: width, height: capsuleHeight(layerItems.count) + (onLocate != nil ? 12 + width : 0))
            }
            if let onLocate, !hasLayers {
                RailLocatorButton(action: onLocate)
                    .frame(width: width, height: width)
            }
        }
        .padding(.top, min(preferredTop, max(0, viewport.height - controlHeight - bottomClearance)))
        // The submenu can extend above and beside the rail. Its layout ancestors
        // must contain those rows for a second finger to reach the native view.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onGeometryChange(for: CGPoint.self) { $0.frame(in: .global).origin } action: { railOrigin = $0 }
        .overlay(alignment: .topLeading) {
            GeometryReader { proxy in
                if let scrub {
                    let origin = proxy.frame(in: .global).origin
                    NativeMapSegments(items: scrub.items, selected: scrub.preview, rowHeight: scrub.rowHeight, locale: map.language, presentsMenu: true,
                                      onSelect: { index in previewChoice(index, from: scrub) })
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
        if active.preview != index { selectionChanged() }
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
            map.satellite = false
            map.layer = active.items[index].id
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
        if event.phase != .began {
            guard let active = scrub, (active.region != nil) == region,
                  active.mainIndex == event.index else { return }
        }
        switch event.phase {
        case .began:
            guard scrub == nil, items.indices.contains(event.index) else { return }
            let item = items[event.index]
            guard item.choices.count > 1 else { return }
            let current: Int?
            if region {
                current = map.region == item.id ? item.choices.firstIndex { $0.id == map.currentSubregion } : nil
            } else {
                current = item.choices.firstIndex { $0.id == map.layer }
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
            let x = (railOrigin?.x ?? event.frame.minX) + width + 10
            selectionFeedback.prepare()
            selectionChanged()
            withAnimation(.easeOut(duration: reduceMotion ? 0.12 : 0.2)) {
                scrub = Scrub(region: region ? item.id : nil, ownerRegion: map.region, mainIndex: event.index, items: item.choices,
                          frame: CGRect(x: x, y: top, width: width, height: height),
                          rowHeight: menuRowHeight, start: event.point, initialIndex: initialIndex,
                          upStep: upStep, downStep: downStep, preview: current)
            }
        case .changed:
            guard var active = scrub else { return }
            if active.move(to: event.point) {
                selectionChanged()
            }
            scrub = active
        case .ended:
            guard let active = scrub else { return }
            guard let preview = active.commitIndex else { dismissScrub(); return }
            // Release commits the displayed value, including a second-finger
            // preview that the primary finger has never subsequently moved.
            commitChoice(preview, from: active)
        case .cancelled, .failed:
            dismissScrub()
        default:
            break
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

    private var following: Bool { locator.active && locator.following && !map.locatorDetached }

    var body: some View {
        Button(action: action) {
            OEMAssetImage(name: "locateclose", template: true)
                .scaledToFit()
                .frame(width: 22, height: 22)
                // The 295px mask's alpha centroid is (166.739, 128.594).
                // Center its ink instead of its asymmetric SVG canvas.
                .offset(x: -1.435, y: 1.410)
                .foregroundStyle(Color(uiColor: following ? RailMetrics.selectedInk : RailMetrics.normalInk))
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .oemGlass(in: Circle(), interactive: true)
        .accessibilityLabel(map.ui("mapControls.locationTracking"))
        .accessibilityAddTraits(following ? .isSelected : [])
    }
}

private struct MapSegment: Equatable {
    let id: String
    let title: String
    var asset: String?
    var glyph: String?
    var choices: [MapSegment] = []
}

private struct MapSegmentHold {
    let phase: UIGestureRecognizer.State
    let index: Int
    let point: CGPoint
    let frame: CGRect
}

private struct NativeMapSegments: UIViewRepresentable {
    let items: [MapSegment]
    let selected: Int?
    let rowHeight: CGFloat
    let locale: String
    var presentsMenu = false
    var locatorContent: AnyView?
    let onSelect: (Int) -> Void
    var onChoice: ((Int, Int) -> Void)?
    var onHold: ((MapSegmentHold) -> Void)?

    func makeUIView(context: Context) -> SegmentRail { SegmentRail() }

    func updateUIView(_ view: SegmentRail, context: Context) {
        view.onSelect = onSelect
        view.onChoice = onChoice
        view.onHold = onHold
        view.rowHeight = rowHeight
        view.locale = locale
        view.presentsMenu = presentsMenu
        view.setLocator(locatorContent)
        view.update(items: items, selected: selected)
    }

    static func dismantleUIView(_ view: SegmentRail, coordinator: ()) {
        view.stopPresentation()
    }

    final class SegmentRail: UIView, UIGestureRecognizerDelegate, UITabBarDelegate {
        private let control = UITabBar()
        private var items: [MapSegment] = []
        private var tabs: [UITabBarItem] = []
        private var hasLaidOut = false
        private var presentedMenu = false
        private var locatorView: (UIView & UIContentView)?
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
        private var heldIndex: Int?
        private var suppressSelection = false
        private var committedSelection: Int?
        private var pendingSelection: Int?
        private var touchGeneration = 0
        private let railFeedback = UISelectionFeedbackGenerator()
        private var feedbackIndex: Int?
        private lazy var tracking = TouchObserver(update: { [weak self] point, began in
            self?.trackFeedback(at: point, began: began)
        }, finish: { [weak self] ended in self?.finishTouch(commit: ended) })
        private lazy var hold = HoldGesture(target: self, action: #selector(didHold))
        var rowHeight: CGFloat = 44
        var locale = "en-US"
        var onSelect: ((Int) -> Void)?
        var onChoice: ((Int, Int) -> Void)?
        var onHold: ((MapSegmentHold) -> Void)?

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
            hold.delegate = self
            addGestureRecognizer(hold)
            tracking.cancelsTouchesInView = false
            tracking.delaysTouchesEnded = false
            tracking.delegate = self
            addGestureRecognizer(tracking)
            control.accessibilityElementsHidden = true
            isAccessibilityElement = false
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

        func setLocator(_ content: AnyView?) {
            guard let content else {
                if let locatorView {
                    locatorView.removeFromSuperview()
                    self.locatorView = nil
                    setNeedsLayout()
                }
                return
            }
            let configuration = UIHostingConfiguration {
                content.transaction { $0.animation = nil }
            }.margins(.all, 0)
            if let locatorView {
                locatorView.configuration = configuration
            } else {
                let view = configuration.makeContentView()
                view.backgroundColor = .clear
                addSubview(view)
                locatorView = view
                setNeedsLayout()
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            let height = CGFloat(items.count) * rowHeight + 2 * RailMetrics.endPadding + (locatorView != nil ? 56 : 0)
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
                stopPresentation()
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
            let refreshImages = renderedRowHeight != rowHeight || renderedLocale != locale || renderedNormalInk?.isEqual(normalInk) != true
            var changedImages = false
            if self.items != items || refreshImages {
                let previous = Dictionary(uniqueKeysWithValues: zip(self.items, tabs).map {
                    ($0.0.id, (segment: $0.0, tab: $0.1))
                })
                if self.items.map(\.id) != items.map(\.id) {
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
                            let mask = renderedImage(for: item, color: .white)
                            // UIKit owns the lens clipping; selection changes retain
                            // the same image objects and their identical geometry.
                            tab.image = normalImage(for: mask)
                            tab.selectedImage = mask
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
            if locatorView != nil, touch.location(in: self).y >= CGFloat(items.count) * rowHeight + 2 * RailMetrics.endPadding {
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

        private func cancelNativeTracking(in view: UIView) {
            // Stop UIKit's active lens without cancelling the ancestor hold.
            // Disabling the view itself would cancel the submenu touch sequence.
            for recognizer in view.gestureRecognizers ?? [] where recognizer.isEnabled {
                recognizer.isEnabled = false
                recognizer.isEnabled = true
            }
            for child in view.subviews { cancelNativeTracking(in: child) }
        }

        @objc private func didHold(_ gesture: HoldGesture) {
            let terminal = gesture.state == .ended || gesture.state == .cancelled || gesture.state == .failed
            defer {
                if terminal {
                    heldIndex = nil
                    control.selectedItem = control.items?.first { $0.tag == committedSelection }
                }
            }
            if gesture.state == .began {
                guard let point = gesture.primaryLocation(in: self) else { return }
                heldIndex = segment(at: point)
                suppressSelection = true
                cancelNativeTracking(in: control)
                control.selectedItem = control.items?.first { $0.tag == heldIndex }
            }
            guard let index = heldIndex else { return }
            guard let coordinateView = window?.rootViewController?.view,
                  let point = gesture.primaryLocation(in: coordinateView) else { return }
            // SwiftUI's global layout follows the hosting view's orientation. Window-base coordinates can
            // retain portrait axes while the controller rotates, so use the same oriented view for both.
            let capsule = CGRect(x: 0, y: 0, width: bounds.width,
                                 height: CGFloat(items.count) * rowHeight + 2 * RailMetrics.endPadding)
            onHold?(MapSegmentHold(phase: gesture.state, index: index,
                                  point: point, frame: convert(capsule, to: coordinateView)))
        }

        private func segment(at point: CGPoint) -> Int {
            return min(items.count - 1, max(0, Int(floor((point.y - RailMetrics.endPadding) / max(1, rowHeight)))))
        }

        private func normalImage(for mask: UIImage) -> UIImage {
            let asset = UIImageAsset()
            for style in [UIUserInterfaceStyle.light, .dark] {
                // Register the pixel density as well as style so asset lookup keeps
                // the mask's point size instead of interpreting its pixels at 1x.
                let traits = UITraitCollection(traitsFrom: [UITraitCollection(userInterfaceStyle: style),
                                                           UITraitCollection(displayScale: mask.scale)])
                let format = UIGraphicsImageRendererFormat()
                format.scale = mask.scale
                // Asset lookup discards withTintColor's rendering configuration;
                // bake its color into the same canvas before registering a variant.
                let image = UIGraphicsImageRenderer(size: mask.size, format: format).image { _ in
                    mask.withTintColor(normalInk.resolvedColor(with: traits), renderingMode: .alwaysOriginal)
                        .draw(in: CGRect(origin: .zero, size: mask.size))
                }.withRenderingMode(.alwaysOriginal)
                asset.register(image, with: traits)
            }
            return asset.image(with: control.traitCollection).withRenderingMode(.alwaysOriginal)
        }

        private func renderedImage(for item: MapSegment, color: UIColor) -> UIImage {
            let side: CGFloat = 34
            let iconSize: CGFloat = 22
            let image = UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { context in
                if let asset = item.asset, let source = OEMResources.image("Rendered/" + asset + ".png") {
                    let scale = min(iconSize / source.size.width, iconSize / source.size.height)
                    let size = CGSize(width: source.size.width * scale, height: source.size.height * scale)
                    source.withTintColor(color, renderingMode: .alwaysOriginal)
                        .draw(in: CGRect(x: (side - size.width) / 2, y: (side - size.height) / 2, width: size.width, height: size.height))
                } else if let glyph = item.glyph {
                    let text = OEMType.subregionText(glyph, size: 18, locale: locale, color: color)
                    let size = text.size()
                    let scale = min(1, 26 / size.width, 26 / size.height)
                    context.cgContext.translateBy(x: side / 2, y: side / 2 - 1)
                    context.cgContext.scaleBy(x: scale, y: scale)
                    text.draw(at: CGPoint(x: -size.width / 2, y: -size.height / 2))
                }
            }
            return UIGraphicsImageRenderer(size: image.size).image { context in
                // The native inline layout offsets image frames 3pt toward its
                // empty title. Compensate inside the shared mask; imageInsets is
                // ignored by this layout. Rotation turns this into a 3pt lift.
                context.cgContext.translateBy(x: side / 2 - 3, y: side / 2)
                context.cgContext.rotate(by: -.pi / 2)
                image.draw(in: CGRect(x: -side / 2, y: -side / 2, width: side, height: side))
            }.withRenderingMode(.alwaysTemplate)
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
                let element = SegmentElement(accessibilityContainer: self)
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
                element.accessibilityCustomActions = item.choices.enumerated().map { choice, child in
                    UIAccessibilityCustomAction(name: child.title) { [weak self] _ in
                        self?.onChoice?(index, choice)
                        return true
                    }
                }
                return element
            }
            if let locatorView { accessibilityElements?.append(locatorView) }
        }
    }

    private final class SegmentElement: UIAccessibilityElement {
        var activate: (() -> Void)?
        override func accessibilityActivate() -> Bool {
            activate?()
            return true
        }
    }
}

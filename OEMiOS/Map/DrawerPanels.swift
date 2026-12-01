import SwiftUI
import UIKit

enum SearchMetrics {
    static let rowHeight: CGFloat = 44
    static let inset: CGFloat = 12
    static let barInset: CGFloat = 8
    static var collapsedHeight: CGFloat { rowHeight + inset * 2 }
}

struct MobileDrawer: View {
    let bottomInset: CGFloat
    let viewportHeight: CGFloat
    @Environment(MapState.self) private var map
    @State private var searching = false
    private var ownedScrollTarget: String? {
        guard let target = map.navigationTarget, target.pointID == map.detail?.id else { return nil }
        return target.content.map { $0.kind == .comment ? "point-comments" : "point-images" }
    }
    var body: some View {
        MapBottomContainer(bottomInset: bottomInset, viewportHeight: viewportHeight,
                           revision: map.detailNavigationRevision, hasDetail: map.detail != nil,
                           expand: searching || !map.query.isEmpty, scrollTarget: ownedScrollTarget, onCollapse: { searching = false }) { compact in
            if map.detail != nil { PointDetailHeader(compact: compact) }
            else { SearchRow(searching: $searching) }
        } content: {
            if let point = map.detail {
                PointDetail(showsHeader: false).id(point.id)
            } else if !map.query.isEmpty {
                PointSearchResults()
            } else {
                RegionProgressOverview()
            }
        }
        .onChange(of: map.detailNavigationRevision) { searching = false }
    }
}

/// Embedded in the map page so horizontal navigation and app-level sheets retain ownership.
/// Header and content lifetimes are independent of the container's presentation height.
struct MapBottomContainer<Header: View, Content: View>: View {
    @Environment(MapState.self) private var map
    let bottomInset: CGFloat
    let viewportHeight: CGFloat
    let revision: Int
    let hasDetail: Bool
    let expand: Bool
    let scrollTarget: String?
    let onCollapse: () -> Void
    @ViewBuilder let header: (Bool) -> Header
    @ViewBuilder let content: Content
    private struct ScrollRequest: Hashable {
        let revision: Int
        let section: String?
        let ready: String?
    }
    @State private var revealedTarget: String?
    private var snap: Int {
        get { map.drawerSnap }
        nonmutating set { map.drawerSnap = newValue }
    }
    @State private var dragStartHeight: CGFloat?
    @State private var draggedHeight: CGFloat?
    private enum DragOwner { case header, body }
    @State private var dragOwner: DragOwner?
    @State private var dragGeneration = 0
    @GestureState private var headerDragging = false
    private let settling = Animation.spring(response: 0.42, dampingFraction: 0.86)
    var body: some View {
        GeometryReader { geometry in
            let maximumHeight = max(SearchMetrics.collapsedHeight, geometry.size.height)
            let heights = [SearchMetrics.collapsedHeight,
                           min(maximumHeight, max(100, viewportHeight * 0.44)),
                           maximumHeight]
            let index = min(max(snap, 0), 2)
            let height = min(max(draggedHeight ?? heights[index], heights[0]), heights[2])
            let opening = min(1, max(0, (height - heights[0]) / max(1, heights[1] - heights[0])))
            let expanding = min(1, max(0, (height - heights[1]) / max(1, heights[2] - heights[1])))
            // The middle detent remains a floating card; only the transition to
            // the top detent joins its lower edge to the screen.
            let sideInset = (28 - 20 * opening) * (1 - expanding)
            let collapsedInset = min(bottomInset + 8, 28)
            let lowerInset = (collapsedInset + (8 - collapsedInset) * opening) * (1 - expanding)
            let shape = UnevenRoundedRectangle(topLeadingRadius: 34,
                                              bottomLeadingRadius: (34 + 16 * opening) * (1 - expanding),
                                              bottomTrailingRadius: (34 + 16 * opening) * (1 - expanding),
                                              topTrailingRadius: 34)
            let updateHeader: (UIGestureRecognizer.State, CGFloat, CGFloat) -> Void = { phase, distance, projected in
                switch phase {
                case .began, .changed:
                    guard dragOwner != .body else { return }
                    if dragOwner == nil {
                        dragGeneration += 1
                        dragOwner = .header
                        dragStartHeight = height
                    }
                    draggedHeight = min(max((dragStartHeight ?? height) - distance, heights[0]), heights[2])
                case .ended:
                    guard dragOwner == .header, let start = dragStartHeight else { return }
                    let target = start - projected
                    let destination = heights.indices.min(by: { abs(heights[$0] - target) < abs(heights[$1] - target) }) ?? index
                    withAnimation(settling) {
                        snap = destination
                        draggedHeight = nil
                        dragStartHeight = nil
                        dragOwner = nil
                    }
                case .cancelled, .failed:
                    guard dragOwner == .header else { return }
                    withAnimation(settling) { draggedHeight = nil; dragStartHeight = nil; dragOwner = nil }
                default: break
                }
            }
            let drag = DragGesture(minimumDistance: 8, coordinateSpace: .global)
                .updating($headerDragging) { _, active, _ in active = true }
                .onChanged { value in
                    guard dragOwner == .header || abs(value.translation.height) > abs(value.translation.width) else { return }
                    updateHeader(.changed, value.translation.height, 0)
                }
                .onEnded { value in
                    updateHeader(.ended, value.translation.height, value.predictedEndTranslation.height)
                }
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                ScrollViewReader { proxy in
                    let sheet = ScrollView {
                        VStack(spacing: 0) {
                            Color.clear.frame(height: 0).id("bottom-content-top")
                                .background(DrawerScrollPan(detent: index, expansionTravel: max(0, heights[2] - height)) { phase, distance, velocity in
                                    switch phase {
                                    case .began:
                                        guard dragOwner == nil else { return }
                                        dragGeneration += 1
                                        dragOwner = .body
                                        dragStartHeight = height
                                    case .changed:
                                        guard dragOwner == .body else { return }
                                        draggedHeight = min(max((dragStartHeight ?? height) - distance, heights[0]), heights[2])
                                    case .ended:
                                        guard dragOwner == .body else { return }
                                        let projected = (draggedHeight ?? height) - velocity * 0.18
                                        let destination = heights.indices.min(by: { abs(heights[$0] - projected) < abs(heights[$1] - projected) }) ?? index
                                        withAnimation(settling) {
                                            snap = destination
                                            draggedHeight = nil
                                            dragStartHeight = nil
                                            dragOwner = nil
                                        }
                                    default:
                                        guard dragOwner == .body else { return }
                                        withAnimation(settling) { draggedHeight = nil; dragStartHeight = nil; dragOwner = nil }
                                    }
                                })
                            content.padding(.horizontal, 16).padding(.top, 4).padding(.bottom, 24)
                                .opacity(Double(opening))
                                .allowsHitTesting(index > 0)
                                .accessibilityHidden(index == 0)
                        }
                    }
                    .scrollClipDisabled()
                    .scrollDismissesKeyboard(.interactively)
                    .scrollDisabled(index == 0)
                    .scrollBar(edge: .top) {
                        let bar = VStack(spacing: 0) {
                            Button {
                                withAnimation(settling) { snap = index == 0 ? 1 : 0 }
                                if snap == 0 { onCollapse() }
                            } label: {
                                Capsule().fill(.secondary.opacity(0.4)).frame(width: 56, height: 4)
                                    .frame(maxWidth: .infinity).frame(height: 12 + 4 * opening).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(map.ui("app.map.panel"))
                            .accessibilityValue(map.ui(["app.map.collapsed", "app.map.half", "app.map.full"][index]))
                            header(index == 0)
                                .padding(.horizontal, SearchMetrics.inset).padding(.bottom, SearchMetrics.inset)
                        }
                        .contentShape(Rectangle())
                        // Fail horizontal input before it can take the pager's pan.
                        if #available(iOS 18.0, *) {
                            bar.gesture(DrawerHeaderPan(update: updateHeader))
                        } else {
                            bar.simultaneousGesture(drag)
                        }
                    }
                    .softScrollEdges()
                    .frame(height: height, alignment: .top)
                    .frame(maxWidth: .infinity)
                    .oemGlass(in: shape)
                    .clipShape(shape)
                    Group {
                        if #available(iOS 26.0, *) {
                            sheet.containerShape(.rect(cornerRadius: 34))
                        } else {
                            sheet
                        }
                    }
                    .padding(.horizontal, sideInset)
                    .padding(.bottom, lowerInset)
                    .onPreferenceChange(BottomScrollTarget.self) { revealedTarget = $0 }
                    .task(id: ScrollRequest(revision: revision, section: scrollTarget, ready: scrollTarget == nil ? nil : revealedTarget)) {
                        await Task.yield()
                        guard !Task.isCancelled else { return }
                        let ready = scrollTarget == nil ? nil : revealedTarget
                        proxy.scrollTo(ready ?? scrollTarget ?? "bottom-content-top", anchor: ready == nil ? .top : .center)
                    }
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
            .onChange(of: headerDragging) { _, active in
                if !active {
                    // onEnded settles synchronously; cancellation only resets the
                    // gesture state, leaving this cleanup to the next main turn.
                    let generation = dragGeneration
                    Task { @MainActor in
                        await Task.yield()
                        if !headerDragging, dragOwner == .header, dragGeneration == generation {
                            withAnimation(settling) { draggedHeight = nil; dragStartHeight = nil; dragOwner = nil }
                        }
                    }
                }
            }
            .onChange(of: snap) { _, value in
                if value == 0 {
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    onCollapse()
                }
            }
            .onChange(of: expand) { _, value in
                if value { withAnimation(settling) { snap = max(1, snap) } }
            }
            .onChange(of: hasDetail) { _, value in
                withAnimation(settling) { snap = value ? 1 : 0 }
            }
            .onChange(of: revision) {
                withAnimation(settling) { snap = 1 }
            }
            .onAppear { if snap == 0 && (hasDetail || expand) { snap = 1 } }
        }
    }
}

@available(iOS 18.0, *)
private struct DrawerHeaderPan: UIGestureRecognizerRepresentable {
    let update: (UIGestureRecognizer.State, CGFloat, CGFloat) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        pan.delegate = context.coordinator
        return pan
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        let distance = recognizer.translation(in: recognizer.view?.window).y
        let velocity = recognizer.velocity(in: recognizer.view?.window).y
        update(recognizer.state, distance, distance + velocity * 0.18)
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
            let velocity = pan.velocity(in: pan.view?.window)
            return abs(velocity.y) > abs(velocity.x)
        }
    }
}

/// Observes only the outer vertical scroll view. Its pan keeps UIKit's normal
/// touch arbitration for controls and nested horizontal galleries.
private struct DrawerScrollPan: UIViewRepresentable {
    let detent: Int
    let expansionTravel: CGFloat
    let update: (UIGestureRecognizer.State, CGFloat, CGFloat) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        DispatchQueue.main.async { context.coordinator.attach(from: view) }
        return view
    }
    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.parent = self
        DispatchQueue.main.async { context.coordinator.attach(from: view) }
    }
    static func dismantleUIView(_ view: UIView, coordinator: Coordinator) { coordinator.invalidate() }

    final class Coordinator: NSObject {
        var parent: DrawerScrollPan
        weak var scroll: UIScrollView?
        private var invalidated = false
        private var travel: CGFloat = 0
        private var finalOffset: CGFloat = 0
        private var originalBounce = false
        private var ownsPan = false
        private var baseline: CGFloat = 0
        private var pinnedOffset: CGFloat = 0
        init(_ parent: DrawerScrollPan) { self.parent = parent }
        func attach(from view: UIView) {
            guard !invalidated else { return }
            var ancestor = view.superview
            while let current = ancestor {
                if let found = current as? UIScrollView {
                    guard scroll !== found else { return }
                    detach()
                    scroll = found
                    originalBounce = found.alwaysBounceVertical
                    found.alwaysBounceVertical = true
                    found.panGestureRecognizer.addTarget(self, action: #selector(pan(_:)))
                    return
                }
                ancestor = current.superview
            }
        }
        func invalidate() {
            invalidated = true
            detach()
        }
        func detach() {
            if ownsPan { parent.update(.cancelled, 0, 0) }
            ownsPan = false
            scroll?.panGestureRecognizer.removeTarget(self, action: #selector(pan(_:)))
            scroll?.alwaysBounceVertical = originalBounce
            scroll = nil
        }
        @objc private func pan(_ recognizer: UIPanGestureRecognizer) {
            guard let scroll else { return }
            // Window coordinates remain stable while the sheet changes its frame.
            let translation = recognizer.translation(in: scroll.window)
            let velocity = recognizer.velocity(in: scroll.window)
            switch recognizer.state {
            case .began:
                ownsPan = false
                baseline = 0
                pinnedOffset = scroll.contentOffset.y
                finalOffset = pinnedOffset
                travel = parent.expansionTravel
                if parent.detent == 1, abs(velocity.y) >= abs(velocity.x) {
                    ownsPan = true
                    parent.update(.began, 0, 0)
                }
            case .changed:
                if !ownsPan {
                    let top = -scroll.adjustedContentInset.top
                    guard parent.detent == 2, scroll.contentOffset.y <= top + 1,
                          velocity.y > 0, abs(translation.y) > abs(translation.x) else { return }
                    ownsPan = true
                    baseline = translation.y
                    pinnedOffset = top
                    finalOffset = top
                    travel = parent.expansionTravel
                    parent.update(.began, 0, 0)
                }
                let distance = translation.y - baseline
                // Upward distance first opens the sheet, then scrolls its body.
                // Reversing consumes that same overflow before lowering the sheet.
                let overflow = max(0, -distance - travel)
                let bottom = max(-scroll.adjustedContentInset.top,
                                 scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                finalOffset = min(bottom, pinnedOffset + overflow)
                scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: finalOffset), animated: false)
                parent.update(.changed, max(distance, -travel), velocity.y)
            case .ended, .cancelled, .failed:
                guard ownsPan else { return }
                ownsPan = false
                // Stop residual vertical deceleration without disabling nested
                // scroll views or replacing the scroll view's delegate.
                scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: finalOffset), animated: false)
                parent.update(recognizer.state, translation.y - baseline, finalOffset > pinnedOffset ? 0 : velocity.y)
            default: break
            }
        }
    }
}

struct DesktopSidebar: View {
    var columns = 2
    @Environment(MapState.self) private var map
    @Environment(\.colorScheme) private var scheme
    @State private var searching = false
    var body: some View {
        ScrollView {
            LazyVStack(spacing: 8) {
                SearchRow(searching: $searching, height: 48).padding(.bottom, 8)
                if !map.query.isEmpty { PointSearchResults() }
                SidebarContent(columns: columns, mobile: false)
                AccountCard()
            }
            .padding(.horizontal, 15).padding(.top, 15).padding(.bottom, 24)
        }
        .scrollClipDisabled()
        .scrollBar(edge: .top) {
            OEMAssetImage(name: "observator_6").scaledToFit()
                .frame(height: 80).padding(4).frame(maxWidth: .infinity)
                .background(scheme == .dark ? OEMPalette.ink : OEMPalette.paper)
        }
        .softScrollEdges()
        .oemGlass(in: Rectangle())
    }
}

private struct SearchField: UIViewRepresentable {
    @Binding var text: String
    let placeholder: String
    var searching: Binding<Bool>

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UISearchBar {
        let view = UISearchBar()
        view.searchBarStyle = .minimal
        view.returnKeyType = .search
        view.autocorrectionType = .no
        view.delegate = context.coordinator
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        if let image = OEMResources.image("Rendered/search.png") {
            let size = CGSize(width: 18 * image.size.width / image.size.height, height: 18)
            let icon = UIGraphicsImageRenderer(size: size).image { _ in
                image.draw(in: CGRect(origin: .zero, size: size))
            }
            view.setImage(icon.withRenderingMode(.alwaysTemplate), for: .search, state: .normal)
        }
        return view
    }

    func updateUIView(_ view: UISearchBar, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        coordinator.updating = true
        defer { coordinator.updating = false }

        view.placeholder = placeholder
        view.semanticContentAttribute = context.environment.layoutDirection == .rightToLeft ? .forceRightToLeft : .forceLeftToRight
        if !searching.wrappedValue, view.searchTextField.isFirstResponder {
            view.searchTextField.resignFirstResponder()
        }
        // Avoid replacing UIKit's text during composition or echoing each keystroke
        // back into the field, which would reset the selection.
        if view.searchTextField.markedTextRange == nil, view.text != text {
            view.text = text
        }
        if searching.wrappedValue, view.window != nil, !view.searchTextField.isFirstResponder {
            view.searchTextField.becomeFirstResponder()
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UISearchBar, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        return CGSize(width: width, height: proposal.height ?? 44)
    }

    final class Coordinator: NSObject, UISearchBarDelegate {
        var parent: SearchField
        var updating = false

        init(_ parent: SearchField) { self.parent = parent }

        func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
            guard !updating, parent.text != searchText else { return }
            parent.text = searchText
        }

        func searchBarTextDidBeginEditing(_ searchBar: UISearchBar) {
            guard !updating, !parent.searching.wrappedValue else { return }
            parent.searching.wrappedValue = true
        }

        func searchBarTextDidEndEditing(_ searchBar: UISearchBar) {
            guard !updating, parent.searching.wrappedValue else { return }
            parent.searching.wrappedValue = false
        }

        func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
            searchBar.searchTextField.resignFirstResponder()
        }
    }
}

private struct FilterOffset: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

private struct SearchRow: View {
    @Environment(MapState.self) private var map
    var searching: Binding<Bool>
    var height: CGFloat = SearchMetrics.rowHeight
    var body: some View {
        @Bindable var map = map
        HStack(spacing: 12) {
            SearchField(text: $map.query, placeholder: map.ui("search.placeholder"), searching: searching)
                .padding(.horizontal, -SearchMetrics.barInset)
            if searching.wrappedValue {
                Button(map.ui("language.cancel")) { searching.wrappedValue = false; map.query = "" }
                    .font(.system(size: 14))
            }
        }.frame(height: height).buttonStyle(.plain)
    }
}

struct SidebarContent: View {
    var columns = 2
    var mobile = true
    var query: String?
    @Environment(MapState.self) private var map
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expandedName: String?
    @State private var statistics = Statistics()
    @State private var liveOrder: [String]?
    @State private var draggingID: String?
    @State private var startSlotMinY: CGFloat = 0
    @State private var desiredTopY: CGFloat = 0
    @State private var slotFrames: [String: CGRect] = [:]
    @State private var reexpandID: String?
    @State private var settling = false
    @State private var menuCategory: Catalog.Category?
    @State private var stackHeight: CGFloat = 0

    private var spacing: CGFloat { mobile ? 8.8 : 8 }
    private var reorderAnimation: Animation? {
        reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.84)
    }
    private var menuAnimation: Animation? {
        reduceMotion ? nil : .easeInOut(duration: 0.18)
    }

    private struct Statistics {
        var counts: [String: Int] = [:]
        var collected: [String: Int] = [:]
        var ids: Set<String> = []
    }

    private struct StatisticsInput: Equatable {
        let region: String
        let collected: Set<String>
    }

    private func updateStatistics(_ input: StatisticsInput) {
        var result = Statistics()
        for point in map.catalog.points[input.region] ?? [] {
            result.counts[point.type, default: 0] += 1
            result.ids.insert(point.id)
            if map.isCollectible(point) && input.collected.contains(point.id) {
                result.collected[point.type, default: 0] += 1
            }
        }
        statistics = result
    }

    var body: some View {
        let input = StatisticsInput(region: map.region, collected: map.collected)
        let counts = statistics.counts
        let query = (self.query ?? map.query).trimmingCharacters(in: .whitespacesAndNewlines)
        let items = map.catalog.items.filter { (counts[$0.id] ?? 0) > 0 && (query.isEmpty || map.title($0).localizedCaseInsensitiveContains(query) || $0.id.localizedCaseInsensitiveContains(query)) }
        let categories = map.orderedCategories
        let byID = Dictionary(categories.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let members = Dictionary(grouping: items, by: \.category)
        let displayed = (liveOrder ?? categories.map(\.id)).compactMap { byID[$0] }.filter { members[$0.id] != nil }
        let visible = Set(displayed.map(\.id))
        VStack(spacing: spacing) {
            if let added = map.catalog.newlyAdded {
                let regionIDs = statistics.ids
                let addedIDs = added.mapValues { Set($0).intersection(regionIDs) }
                let newItems = items.filter { !(addedIDs[$0.id] ?? []).isEmpty }
                if !newItems.isEmpty {
                    let collectedCounts = addedIDs.filter { map.isCollectible(type: $0.key) }
                        .mapValues { $0.intersection(input.collected).count }
                    CategoryPanel(category: Catalog.Category(id: "version-new", title: map.ui("sidebar.newlyAdded")), items: newItems,
                                  counts: addedIDs.mapValues(\.count), searching: !query.isEmpty,
                                  columns: columns, usesBinders: false, mobile: mobile, expandedName: $expandedName,
                                  collectedCounts: collectedCounts, onToggle: dismissMenu)
                }
            }
            ForEach(displayed) { category in
                CategoryPanel(category: category, items: members[category.id] ?? [], counts: counts,
                              searching: !query.isEmpty, columns: columns, usesBinders: mobile || columns >= 3,
                              mobile: mobile, expandedName: $expandedName, collectedCounts: statistics.collected,
                              lifted: draggingID == category.id, onToggle: dismissMenu) { event in
                    switch event {
                    case .began:
                        dismissMenu()
                        beginDrag(category.id)
                    case let .changed(delta, moving):
                        if moving { dismissMenu() }
                        updateDrag(category.id, delta: delta, moving: moving, visible: visible)
                    case .ended:
                        dismissMenu()
                        endDrag(category.id, visible: visible)
                    case .menu:
                        guard draggingID == category.id else { return }
                        withAnimation(menuAnimation) { menuCategory = category }
                    case .menuReleased:
                        guard draggingID == category.id else { return }
                        withAnimation(reorderAnimation) { restoreCard() }
                    }
                }
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("sidebar-reorder")) } action: {
                    slotFrames[category.id] = $0
                }
            }
        }
        .coordinateSpace(name: "sidebar-reorder")
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { stackHeight = $0 }
        .overlay(alignment: .top) {
            if let draggingID, let category = byID[draggingID] {
                // The slot and its touch recognizers stay in the stack. The
                // lifted card has its own origin, so slot swaps cannot move it.
                LiftedCategory(category: category, settling: settling)
                    .offset(y: desiredTopY)
                    .transaction { if !settling { $0.animation = nil } }
                    .transition(.identity)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .overlay(alignment: .top) {
            if let menuCategory {
                let anchorTop = (draggingID == menuCategory.id ? desiredTopY : slotFrames[menuCategory.id]?.minY) ?? 0
                let cardBottom = anchorTop + CategoryLabel.height
                let menuTop = cardBottom + 112 > stackHeight
                    ? max(0, anchorTop - CategoryActionMenu.height - 8)
                    : cardBottom + 8
                CategoryActionMenu { selected in
                    map.setSelected((members[menuCategory.id] ?? []).map(\.id), selected: selected)
                    expandedName = nil
                    dismissMenu()
                }
                .background(OutsideTap(active: draggingID == nil, onDismiss: dismissMenu))
                .allowsHitTesting(draggingID == nil)
                .offset(y: menuTop)
                .transition(.opacity)
            }
        }
        .zIndex(draggingID != nil || menuCategory != nil ? 100 : 0)
        .onChange(of: input, initial: true) { _, value in
            updateStatistics(value)
        }
        .onChange(of: query) { _, _ in expandedName = nil; dismissMenu() }
        .onChange(of: map.region) { _, _ in expandedName = nil; dismissMenu() }
        .onChange(of: map.language) { _, _ in expandedName = nil; dismissMenu() }
    }

    private func dismissMenu() {
        guard menuCategory != nil else { return }
        withAnimation(menuAnimation) { menuCategory = nil }
    }

    private func beginDrag(_ id: String) {
        guard draggingID == nil, let frame = slotFrames[id] else { return }
        expandedName = nil
        liveOrder = map.orderedCategories.map(\.id)
        draggingID = id
        startSlotMinY = frame.minY
        desiredTopY = frame.minY
        if map.categoryExpansion[id] == true {
            reexpandID = id
            map.categoryExpansion[id] = false
        }
    }

    // Calculate the destination slots from measured heights. Geometry callbacks
    // can arrive after a swap, so their old positions cannot decide the next one.
    private func slotTops(_ ids: [String]) -> [String: CGFloat] {
        guard var top = ids.compactMap({ slotFrames[$0]?.minY }).min() else { return [:] }
        var tops: [String: CGFloat] = [:]
        for id in ids {
            tops[id] = top
            top += slotHeight(id) + spacing
        }
        return tops
    }

    private func slotHeight(_ id: String) -> CGFloat {
        id == draggingID ? CategoryLabel.height : slotFrames[id]?.height ?? CategoryLabel.height
    }

    private func updateDrag(_ id: String, delta: CGFloat, moving: Bool, visible: Set<String>) {
        guard draggingID == id, !settling, var order = liveOrder else { return }
        let top = startSlotMinY + delta
        if desiredTopY != top { desiredTopY = top }
        guard moving else { return }
        let ids = order.filter { visible.contains($0) }
        guard let index = ids.firstIndex(of: id) else { return }
        let tops = slotTops(ids)
        let center = top + CategoryLabel.height / 2
        // Scan across adjacent thresholds so a fast drag can cross several
        // cards between touch events, including on the final movement.
        var destination = index
        while destination > 0 {
            let previous = ids[destination - 1]
            guard let previousTop = tops[previous], center < previousTop + slotHeight(previous) / 2 - 4 else { break }
            destination -= 1
        }
        if destination == index {
            while destination + 1 < ids.count {
                let next = ids[destination + 1]
                guard let nextTop = tops[next], center > nextTop + slotHeight(next) / 2 + 4 else { break }
                destination += 1
            }
        }
        guard destination != index, let from = order.firstIndex(of: id),
              let to = order.firstIndex(of: ids[destination]) else { return }
        order.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
        withAnimation(reorderAnimation) { liveOrder = order }
        let feedback = UISelectionFeedbackGenerator()
        for _ in 0..<abs(destination - index) { feedback.selectionChanged() }
    }

    private func endDrag(_ id: String, visible: Set<String>) {
        guard draggingID == id, !settling, let order = liveOrder else { return }
        if order != map.orderedCategories.map(\.id) { map.categoryOrder = order }
        guard let reorderAnimation, let top = slotTops(order.filter { visible.contains($0) })[id] else {
            restoreCard()
            return
        }
        withAnimation(reorderAnimation) {
            settling = true
            desiredTopY = top
        } completion: {
            withAnimation(reorderAnimation) { restoreCard() }
        }
    }

    private func restoreCard() {
        draggingID = nil
        liveOrder = nil
        settling = false
        if let reexpandID { map.categoryExpansion[reexpandID] = true }
        reexpandID = nil
    }
}

private struct CategoryPanel: View {
    @Environment(MapState.self) private var map
    let category: Catalog.Category
    let items: [Catalog.Item]
    let counts: [String: Int]
    let searching: Bool
    var columns = 2
    var usesBinders = true
    var mobile = true
    @Binding var expandedName: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let collectedCounts: [String: Int]
    var lifted = false
    let onToggle: () -> Void
    var reorder: ((CategoryHeaderTouch.Event) -> Void)?
    private var expanded: Bool { map.categoryExpansion[category.id] ?? false }
    private var showsItems: Bool { !lifted && (expanded || searching) }
    private var compactItems: Bool { mobile && columns >= 3 }
    private var ownsExpandedName: Bool {
        guard let expandedName else { return false }
        return expandedName.hasPrefix("category:\(category.id)/") || map.catalog.groups.contains {
            $0.category == category.id && expandedName.hasPrefix("binder:\($0.id)/")
        }
    }
    var body: some View {
        VStack(spacing: 0) {
            let label = CategoryLabel(category: category, showsItems: showsItems)
            if let reorder {
                label.opacity(lifted ? 0 : 1)
                    .animation(nil, value: lifted)
                    .overlay { CategoryHeaderTouch(toggle: toggle, reorder: reorder).accessibilityHidden(true) }
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityIdentifier("category.header.\(category.id)")
                    .accessibilityAction { toggle() }
                    .accessibilityAction(named: Text(map.ui("contextMenu.selectAllCategoryFilters"))) { selectAll(true) }
                    .accessibilityAction(named: Text(map.ui("contextMenu.deselectAllCategoryFilters"))) { selectAll(false) }
            } else {
                Button(action: toggle) { label }.buttonStyle(.plain)
                    .contextMenu {
                        Button(map.ui("contextMenu.selectAllCategoryFilters")) { selectAll(true) }
                        Button(map.ui("contextMenu.deselectAllCategoryFilters")) { selectAll(false) }
                    }
            }
            if showsItems {
                let groups = map.catalog.groups.filter { usesBinders && $0.category == category.id && $0.items.contains(where: { id in items.contains(where: { $0.id == id }) }) }
                let grouped = Set(groups.flatMap(\.items))
                VStack(spacing: 0) {
                    ForEach(groups) { group in
                        BinderPanel(group: group, items: items.filter { group.items.contains($0.id) }, counts: counts, collectedCounts: collectedCounts, mobile: mobile, columns: columns, expandedName: $expandedName)
                            .padding(.horizontal, compactItems ? 8 : 12).padding(.bottom, 10)
                    }
                    SelectorGrid(items: items.filter { !grouped.contains($0.id) }, counts: counts,
                                 collectedCounts: collectedCounts, scope: "category:\(category.id)", columns: columns, compact: compactItems,
                                 spacing: compactItems ? 8 : 12, expandedName: $expandedName)
                        .zIndex(expandedName?.hasPrefix("category:\(category.id)/") == true ? 1 : 0)
                        .padding(.horizontal, compactItems ? 8 : 12).padding(.bottom, 12)
                }
                // Leave the content unclipped so expanded names can overflow their grid slots.
                .transition(.opacity.combined(with: .offset(y: -8)))
            }
        }
        .foregroundStyle(OEMPalette.text)
        .background {
            CategoryCardBackground(isNew: category.id == "version-new", lifted: false)
                .opacity(lifted ? 0 : 1)
                .animation(nil, value: lifted)
        }
        .overlay(alignment: .topTrailing) {
            if category.id == "version-new" {
                Text("NEW!!").font(OEMType.label(10, emphasis: true)).fontWeight(.black)
                    .foregroundStyle(OEMPalette.charcoal).padding(.horizontal, 3).padding(.vertical, 2)
                    .background(OEMPalette.accent, in: RoundedRectangle(cornerRadius: 2))
                    .shadow(color: .black.opacity(0.25), radius: 1.5, y: 2)
                    .offset(x: 4, y: -8).allowsHitTesting(false)
            }
        }
        .zIndex(ownsExpandedName ? 1 : 0)
        .onChange(of: expanded) { _, value in
            if !value, ownsExpandedName { expandedName = nil }
        }
    }

    private func toggle() {
        guard !lifted else { return }
        onToggle()
        expandedName = nil
        withAnimation(reduceMotion ? nil : .timingCurve(0.2, 0, 0, 1, duration: 0.24)) {
            map.categoryExpansion[category.id] = !expanded
        }
    }

    private func selectAll(_ selected: Bool) {
        expandedName = nil
        map.setSelected(items.map(\.id), selected: selected)
    }
}

private struct CategoryActionMenu: View {
    @Environment(MapState.self) private var map
    let select: (Bool) -> Void
    private static let rowHeight: CGFloat = 44
    private static let dividerHeight: CGFloat = 1
    static var height: CGFloat { rowHeight * 2 + dividerHeight }

    var body: some View {
        VStack(spacing: 0) {
            row("contextMenu.selectAllCategoryFilters", icon: "checkmark.circle", selected: true)
                .accessibilityIdentifier("category.menu.selectAll")
            Divider().padding(.horizontal, 14).frame(height: Self.dividerHeight)
            row("contextMenu.deselectAllCategoryFilters", icon: "circle", selected: false)
                .accessibilityIdentifier("category.menu.deselectAll")
        }
        .frame(width: 216)
        .foregroundStyle(OEMPalette.text)
        .buttonStyle(.plain)
        .oemGlass(in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .shadow(color: .black.opacity(0.16), radius: 14, y: 6)
    }

    private func row(_ key: String, icon: String, selected: Bool) -> some View {
        Button {
            select(selected)
        } label: {
            HStack(spacing: 12) {
                Text(map.ui(key))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: icon).accessibilityHidden(true)
            }
            .font(.system(size: 16))
            .padding(.horizontal, 16)
            .frame(height: Self.rowHeight)
            .contentShape(Rectangle())
        }
    }
}

private struct CategoryLabel: View {
    static let height: CGFloat = 48
    let category: Catalog.Category
    let showsItems: Bool
    @Environment(MapState.self) private var map
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 0) {
            OEMAssetImage(name: category.id == "version-new" ? "filter" : category.id, template: true).scaledToFit().frame(width: 16, height: 16)
                .scaleEffect(categoryIconScale)
                .shadow(color: .black.opacity(0.25), radius: 1.5, y: 2)
                .frame(width: Self.height, height: Self.height)
            Text(OEMType.text(map.title(category), size: 16, locale: map.language))
                .lineLimit(1).shadow(color: .black.opacity(scheme == .dark ? 0.8 : 0.25), radius: 1.5, y: 2)
            Spacer()
            OEMDisclosure().fill(showsItems ? (scheme == .dark ? OEMPalette.accent : OEMPalette.accentWarm) : OEMPalette.text)
                .frame(width: 9.6, height: 11.1)
                .frame(width: 12.8, height: 12.8)
                .rotationEffect(.degrees(showsItems ? 90 : 0))
                .animation(reduceMotion ? nil : .easeOut(duration: 0.20), value: showsItems)
                .offset(y: 1)
                .padding(.trailing, 16)
        }
        .frame(height: Self.height).contentShape(Rectangle())
    }

    private var categoryIconScale: CGFloat {
        ["collection": 1.08, "valuable": 1.08, "exploration": 1.1,
         "combat": 0.9, "npc": 1.15, "facility": 0.95, "mob": 1.02, "boss": 1.25][category.id] ?? 1
    }
}

private struct LiftedCategory: View {
    let category: Catalog.Category
    let settling: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var raised = false

    var body: some View {
        let elevated = raised && !settling
        CategoryLabel(category: category, showsItems: false)
            .foregroundStyle(OEMPalette.text)
            .background { CategoryCardBackground(isNew: false, lifted: elevated) }
            .scaleEffect(elevated ? 1.025 : 1)
            .animation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.82), value: elevated)
            .onAppear { raised = true }
    }
}

private struct CategoryCardBackground: View {
    let isNew: Bool
    let lifted: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        RoundedRectangle(cornerRadius: 3)
            .fill(isNew ? (scheme == .dark ? Color(white: 0.4) : Color(red: 245 / 255, green: 240 / 255, blue: 235 / 255)) : OEMPalette.panel)
            .shadow(color: .black.opacity(lifted ? 0.28 : 0.25), radius: lifted ? 14 : 2, y: lifted ? 8 : 3)
    }
}

private struct SelectorGrid: View {
    let items: [Catalog.Item]
    let counts: [String: Int]
    let collectedCounts: [String: Int]
    let scope: String
    let columns: Int
    let compact: Bool
    let spacing: CGFloat
    @Binding var expandedName: String?
    @State private var measuredName: String?
    @State private var expandedHeight: CGFloat = 0

    private var rowHeight: CGFloat { compact ? 44 : 51.2 }
    private var bottomOverflow: CGFloat {
        guard measuredName == expandedName,
              let index = items.firstIndex(where: { scope + "/" + $0.id == expandedName }) else { return 0 }
        let rowsBelow = (items.count - 1) / columns - index / columns
        return max(0, expandedHeight - rowHeight - CGFloat(rowsBelow) * (rowHeight + spacing))
    }

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: spacing), count: columns), spacing: spacing) {
            ForEach(items) { item in
                SelectorItem(item: item, count: counts[item.id] ?? 0,
                             collectedCount: collectedCounts[item.id] ?? 0, compact: compact,
                             expansionID: scope + "/" + item.id, expandedName: $expandedName) { height in
                    guard expandedName == scope + "/" + item.id else { return }
                    measuredName = expandedName
                    expandedHeight = height
                }
            }
        }
        // CSS absolute overflow extends its scrollable area. Reserve only the
        // amount extending past this grid; the ordinary row slots do not grow.
        .padding(.bottom, bottomOverflow)
    }
}

private struct SelectorItem: View {
    @Environment(MapState.self) private var map
    @Environment(\.colorScheme) private var scheme
    let item: Catalog.Item
    let count: Int
    let collectedCount: Int
    var compact = false
    let expansionID: String
    @Binding var expandedName: String?
    let onExpandedHeight: (CGFloat) -> Void
    @State private var hovered = false
    @State private var nameWidth: CGFloat = 0
    @State private var naturalWidth: CGFloat = 0
    private var completed: Int { collectedCount }
    private var truncated: Bool { nameWidth > 0 && naturalWidth > nameWidth + 0.5 }
    private var expanded: Bool { truncated && expandedName == expansionID }
    private var name: Text {
        Text(OEMType.text(map.title(item), size: 12, emphasis: true, locale: map.language)).tracking(-0.2)
    }

    var body: some View {
        let selected = map.selected.contains(item.id)
        let displayedCompleted = item.isCollectible ? completed : count
        let progress = count > 0 ? Double(displayedCompleted) / Double(count) : 0
        GeometryReader { proxy in
            Button {
                if truncated || expandedName != nil {
                    expandedName = truncated ? expansionID : nil
                }
                map.toggle(item.id)
            } label: {
                    HStack(spacing: 2) {
                        OEMItemImage(name: item.icon)
                            .frame(width: compact ? 30 : 36, height: compact ? 30 : 36)
                            .frame(width: compact ? 32 : (proxy.size.width - 10) * 0.25)
                        VStack(alignment: .leading, spacing: compact ? 2 : 4) {
                            name.lineLimit(expanded ? nil : 1)
                                .fixedSize(horizontal: false, vertical: true)
                            if item.category != "archives" {
                                Text("\(displayedCompleted)/\(count)")
                                    .font(OEMType.number(12.8).weight(.semibold))
                                    .foregroundStyle(displayedCompleted >= count && count > 0 ? OEMPalette.text : scheme == .dark ? Color(red: 242 / 255, green: 242 / 255, blue: 235 / 255) : OEMPalette.stats)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { nameWidth = $0 }
                        .background(alignment: .topLeading) {
                            name.lineLimit(1).fixedSize().hidden().accessibilityHidden(true)
                                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { naturalWidth = $0 }
                        }
                    }
                    .padding(4).frame(minHeight: 44)
                    .fixedSize(horizontal: false, vertical: true)
                    .modifier(ItemSelection(selected: selected, progress: progress))
                    .background(expanded ? OEMPalette.panel : .clear)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        if expanded { onExpandedHeight(height) }
                    }
                .contentShape(Rectangle())
            }
            .buttonStyle(OEMPressStyle())
            .background {
                if expanded {
                    OutsideTap(active: true) {
                        if expandedName == expansionID { expandedName = nil }
                    }
                }
            }
            .help(map.title(item))
            .onHover { value in
                hovered = value
                if value { expandedName = truncated ? expansionID : nil }
                else if expandedName == expansionID { expandedName = nil }
            }
            .onChange(of: truncated) { _, value in
                if hovered { expandedName = value ? expansionID : nil }
                else if !value, expandedName == expansionID { expandedName = nil }
            }
            .animation(OEMMotion.standard, value: expanded)
            .offset(y: hovered ? -1 : 0)
            .shadow(color: .black.opacity(hovered || expanded ? 0.2 : 0), radius: 2.5, x: 1, y: 3)
            .animation(OEMMotion.standard, value: hovered)
            .accessibilityLabel("\(map.title(item))，\(displayedCompleted) / \(count)")
            .accessibilityIdentifier("sidebar.selector.\(expansionID)")
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
        .frame(height: compact ? 44 : 51.2, alignment: .top)
        .zIndex(expanded ? 1 : 0)
    }
}

private struct BinderPanel: View {
    @Environment(MapState.self) private var map
    @Environment(\.colorScheme) private var scheme
    let group: Catalog.Group
    let items: [Catalog.Item]
    let counts: [String: Int]
    let collectedCounts: [String: Int]
    var mobile = true
    var columns = 2
    @Binding var expandedName: String?
    @State private var hovered = false
    private var total: Int { group.items.reduce(0) { $0 + (counts[$1] ?? 0) } }
    private var completed: Int {
        group.isCollectible ? group.items.reduce(0) { $0 + (collectedCounts[$1] ?? 0) } : total
    }
    private var active: Bool { !group.items.isEmpty && group.items.allSatisfy { map.selected.contains($0) } }
    private var complete: Bool { total > 0 && completed >= total }
    private var compactItems: Bool { mobile && columns >= 3 }
    private var children: [Catalog.Item] {
        guard group.isCollectible else { return items }
        return items.enumerated().sorted { lhs, rhs in
            let leftComplete = (counts[lhs.element.id] ?? 0) > 0 && (collectedCounts[lhs.element.id] ?? 0) >= (counts[lhs.element.id] ?? 0)
            let rightComplete = (counts[rhs.element.id] ?? 0) > 0 && (collectedCounts[rhs.element.id] ?? 0) >= (counts[rhs.element.id] ?? 0)
            return leftComplete == rightComplete ? lhs.offset < rhs.offset : leftComplete
        }.map(\.element)
    }
    var body: some View {
        VStack(spacing: 0) {
            Button {
                if expandedName != nil { expandedName = nil }
                let next = !active
                map.setSelected(group.items, selected: next)
            } label: {
                HStack(spacing: 0) {
                    OEMItemImage(name: group.icon).frame(width: 40, height: 40).frame(width: 44)
                    Text(OEMType.text(map.title(group), size: 12.8, emphasis: true, locale: map.language))
                        .tracking(-0.2).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                    Text("\(completed)/\(total)")
                        .font(OEMType.number(12.8).weight(.semibold))
                        .foregroundStyle(active || complete ? OEMPalette.text : scheme == .dark ? Color(red: 242 / 255, green: 242 / 255, blue: 235 / 255) : OEMPalette.stats)
                        .padding(.leading, 6)
                }.frame(minHeight: 40).offset(x: -5).contentShape(Rectangle())
            }.buttonStyle(OEMPressStyle()).accessibilityAddTraits(active ? .isSelected : [])
            if !items.isEmpty && (mobile || !map.query.isEmpty || items.count != 1) {
                SelectorGrid(items: children, counts: counts, collectedCounts: collectedCounts, scope: "binder:\(group.id)", columns: mobile ? columns : 1,
                             compact: compactItems, spacing: compactItems ? 4 : 0, expandedName: $expandedName)
                    .padding(.top, 3.2).padding(.bottom, 1.6)
            }
        }
        .padding(.horizontal, compactItems ? 8 : 12).padding(.top, 6).padding(.bottom, 4)
        .foregroundStyle(OEMPalette.text)
        .background(alignment: .top) {
            GeometryReader { geometry in
                (complete ? (scheme == .dark ? OEMPalette.accentWarm.opacity(0.6) : OEMPalette.accent.opacity(0.8)) : OEMPalette.accent.opacity(0.6))
                    .frame(height: active && total > 0 ? geometry.size.height * min(1, Double(completed) / Double(total)) : 0)
            }
        }
        .background {
            Rectangle()
                .fill(active ? (scheme == .dark ? OEMPalette.ink : OEMPalette.paper) : hovered ? OEMPalette.panel : .clear)
                .shadow(color: .black.opacity(active ? 0.4 : hovered ? 0.2 : 0), radius: 2, y: 3)
        }
        .overlay(alignment: .top) {
            if active { Rectangle().fill(complete ? (scheme == .dark ? OEMPalette.accent : OEMPalette.accentWarm) : scheme == .dark ? Color(white: 228 / 255) : OEMPalette.charcoal).frame(height: 4) }
        }
        .zIndex(expandedName?.hasPrefix("binder:\(group.id)/") == true ? 1 : 0)
        .onHover { hovered = $0 }.offset(y: hovered ? -1 : 0)
        .animation(OEMMotion.standard, value: active)
        .animation(OEMMotion.standard, value: completed)
        .animation(OEMMotion.standard, value: hovered)
    }
}

private struct CategoryHeaderTouch: UIViewRepresentable {
    enum Event {
        case began, changed(CGFloat, moving: Bool), ended, menu, menuReleased
    }

    let toggle: () -> Void
    let reorder: (Event) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isAccessibilityElement = false
        context.coordinator.install(on: view)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.parent = self
    }

    static func dismantleUIView(_ view: UIView, coordinator: Coordinator) {
        coordinator.dismantle()
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: CategoryHeaderTouch
        private weak var scroll: UIScrollView?
        private weak var pager: PagerScrollView?
        private weak var press: UILongPressGestureRecognizer?
        private var displayLink: CADisplayLink?
        private var holdTimer: Timer?
        private var menuOpen = false
        private var menuAnchorWindowPoint = CGPoint.zero
        private var startContentY: CGFloat = 0
        private var previousContentY: CGFloat = 0
        private var startWindowPoint = CGPoint.zero

        init(_ parent: CategoryHeaderTouch) { self.parent = parent }

        func install(on view: UIView) {
            let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
            let hold = UILongPressGestureRecognizer(target: self, action: #selector(held(_:)))
            hold.minimumPressDuration = 0.22
            hold.allowableMovement = 12
            hold.delegate = self
            view.addGestureRecognizer(tap)
            view.addGestureRecognizer(hold)
            press = hold
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer.state == .possible, let scroll = other.view as? UIScrollView else { return false }
            return other === scroll.panGestureRecognizer
        }

        @objc private func tapped() { parent.toggle() }

        @objc private func held(_ recognizer: UILongPressGestureRecognizer) {
            switch recognizer.state {
            case .began:
                guard let view = recognizer.view, let scroll = enclosingScroll(from: view) else { return }
                guard pager?.categoryReorder == nil else { return }
                self.scroll = scroll
                pager?.categoryReorder = recognizer
                scroll.panGestureRecognizer.isEnabled = false
                scroll.panGestureRecognizer.isEnabled = true
                startWindowPoint = recognizer.location(in: view.window)
                startContentY = recognizer.location(in: scroll).y
                previousContentY = startContentY
                parent.reorder(.began)
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()

                let timer = Timer(timeInterval: 0.36, target: self, selector: #selector(showMenu), userInfo: nil, repeats: false)
                holdTimer = timer
                RunLoop.main.add(timer, forMode: .common)
                let link = CADisplayLink(target: self, selector: #selector(autoscroll(_:)))
                OEMDisplayRefresh.configure(link, for: scroll)
                link.isPaused = true
                displayLink = link
                link.add(to: .main, forMode: .common)
            case .changed:
                guard let scroll else { return }
                let point = recognizer.location(in: recognizer.view?.window)
                if menuOpen {
                    let dx = point.x - menuAnchorWindowPoint.x
                    let dy = point.y - menuAnchorWindowPoint.y
                    guard abs(dy) > 10 || hypot(dx, dy) > 12 else { return }
                    menuOpen = false
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    reportLocation(of: recognizer, in: scroll, force: true)
                    updateAutoscroll(in: scroll, press: recognizer)
                    return
                }
                if let holdTimer, hypot(point.x - startWindowPoint.x, point.y - startWindowPoint.y) > 8 {
                    holdTimer.invalidate()
                    self.holdTimer = nil
                }
                reportLocation(of: recognizer, in: scroll)
                updateAutoscroll(in: scroll, press: recognizer)
            case .ended, .cancelled, .failed:
                guard displayLink != nil else { return }
                let wasMenuOpen = menuOpen && recognizer.state == .ended
                if recognizer.state == .ended, !menuOpen, holdTimer == nil, let scroll {
                    reportLocation(of: recognizer, in: scroll, force: true)
                }
                stop()
                parent.reorder(wasMenuOpen ? .menuReleased : .ended)
            default: break
            }
        }

        private func enclosingScroll(from view: UIView) -> UIScrollView? {
            var vertical: UIScrollView?
            var ancestor = view.superview
            while let current = ancestor {
                if let pager = current as? PagerScrollView {
                    self.pager = pager
                    break
                }
                if vertical == nil, let scroll = current as? UIScrollView { vertical = scroll }
                ancestor = current.superview
            }
            return vertical
        }

        @objc private func showMenu() {
            holdTimer?.invalidate()
            holdTimer = nil
            menuOpen = true
            menuAnchorWindowPoint = press?.location(in: press?.view?.window) ?? startWindowPoint
            UISelectionFeedbackGenerator().selectionChanged()
            parent.reorder(.menu)
        }

        private func scrollVelocity(in scroll: UIScrollView, press: UILongPressGestureRecognizer) -> CGFloat {
            guard holdTimer == nil, !menuOpen else { return 0 }
            let edge: CGFloat = 72
            let inset = scroll.adjustedContentInset
            let fingerY = press.location(in: scroll).y - scroll.bounds.minY
            let up = min(1, max(0, (edge - (fingerY - inset.top)) / edge))
            let down = min(1, max(0, (edge - (scroll.bounds.height - inset.bottom - fingerY)) / edge))
            let velocity = (down - up) * 480
            let minY = -inset.top
            let maxY = max(minY, scroll.contentSize.height - scroll.bounds.height + inset.bottom)
            if velocity < 0 && scroll.contentOffset.y <= minY || velocity > 0 && scroll.contentOffset.y >= maxY { return 0 }
            return velocity
        }

        private func updateAutoscroll(in scroll: UIScrollView, press: UILongPressGestureRecognizer) {
            displayLink?.isPaused = scrollVelocity(in: scroll, press: press) == 0
        }

        @objc private func autoscroll(_ link: CADisplayLink) {
            guard let scroll, let press else { link.isPaused = true; return }
            let velocity = scrollVelocity(in: scroll, press: press)
            guard velocity != 0 else { link.isPaused = true; return }
            let inset = scroll.adjustedContentInset
            let minY = -inset.top
            let maxY = max(minY, scroll.contentSize.height - scroll.bounds.height + inset.bottom)
            let offset = scroll.contentOffset
            let y = min(maxY, max(minY, offset.y + velocity * (link.targetTimestamp - link.timestamp)))
            scroll.setContentOffset(CGPoint(x: offset.x, y: y), animated: false)
            reportLocation(of: press, in: scroll)
        }

        private func reportLocation(of recognizer: UILongPressGestureRecognizer, in scroll: UIScrollView, force: Bool = false) {
            let y = recognizer.location(in: scroll).y
            guard force || y != previousContentY else { return }
            previousContentY = y
            parent.reorder(.changed(y - startContentY, moving: holdTimer == nil && !menuOpen))
        }

        private func stop() {
            holdTimer?.invalidate()
            holdTimer = nil
            menuOpen = false
            displayLink?.invalidate()
            displayLink = nil
            if pager?.categoryReorder === press { pager?.categoryReorder = nil }
            pager = nil
            scroll = nil
        }

        func dismantle() {
            // The enclosing scroll view can already be gone during teardown.
            guard displayLink != nil else { return }
            stop()
            let reorder = parent.reorder
            DispatchQueue.main.async { reorder(.ended) }
        }
    }
}

struct BottomScrollTarget: PreferenceKey {
    static var defaultValue: String? = nil
    static func reduce(value: inout String?, nextValue: () -> String?) {
        value = nextValue() ?? value
    }
}

struct PointDetailHeader: View {
    var compact = false
    @Environment(MapState.self) private var map
    var body: some View {
        if let point = map.detail, let item = map.catalog.items.first(where: { $0.id == point.type }) {
            ZStack(alignment: .top) {
                Text(map.title(item))
                    .font(compact ? .headline : .title2.bold())
                    .multilineTextAlignment(.center)
                    .lineLimit(compact ? 1 : 2)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .padding(.horizontal, 56)
                HStack {
                    ShareLink(item: point.shareURL) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 19, weight: .semibold))
                            .frame(width: 44, height: 44)
                            .oemGlass(in: Circle(), interactive: true)
                    }
                    Spacer(minLength: 0)
                    Button { map.detail = nil } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 17, weight: .semibold))
                            .frame(width: 44, height: 44)
                            .oemGlass(in: Circle(), interactive: true)
                    }.accessibilityLabel(map.ui("common.close"))
                }
            }.buttonStyle(.plain).foregroundStyle(.primary)
        }
    }
}

struct PointDetail: View {
    var showsHeader = true
    @Environment(MapState.self) private var map
    @Environment(LayerPreviewState.self) private var preview
    var body: some View {
        if let point = map.detail, let item = map.catalog.items.first(where: { $0.id == point.type }) {
            VStack(alignment: .leading, spacing: 20) {
                if showsHeader { PointDetailHeader() }
                if item.isCollectible {
                    DetailStatistics(point: point, item: item)
                }
                if item.category == "archives" { ArchiveContent(type: item.id, language: map.language) }
                if preview.supports(point: point, region: map.region) {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(spacing: 6) {
                            Text(map.ui("detail.noclip.title").uppercased())
                                .font(OEMType.label(14, emphasis: true))
                                .accessibilityAddTraits(.isHeader)
                            LinearGradient(stops: [.init(color: .secondary, location: 0.25),
                                                   .init(color: .clear, location: 1)],
                                           startPoint: .leading, endPoint: .trailing)
                                .frame(height: 1.5)
                                .accessibilityHidden(true)
                        }
                        .foregroundStyle(.secondary)
                        Button {
                            preview.open(map: map, point: point)
                        } label: {
                            Text(map.ui("detail.noclip.layers"))
                                .font(.custom("HarmonyOSSans-Regular", size: 14, relativeTo: .subheadline).weight(.semibold))
                                .underline()
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 12)
                }
                PointCommunity(point: point).id(point.id)
            }.font(.body).foregroundStyle(.primary)
        }
    }
}

private struct SheetPlatter: ViewModifier {
    let cornerRadius: CGFloat
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var fill: Color {
        if reduceTransparency { return Color(uiColor: .secondarySystemGroupedBackground) }
        return .white.opacity(scheme == .dark ? 0.09 : 0.62)
    }

    func body(content: Content) -> some View {
        content.background {
            if #available(iOS 26.0, *) {
                platter(ConcentricRectangle(corners: .concentric(minimum: .fixed(cornerRadius)), isUniform: true))
            } else {
                platter(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            }
        }
    }

    private func platter<S: Shape>(_ shape: S) -> some View {
        shape.fill(fill).overlay {
            if contrast == .increased {
                shape.stroke(Color.primary.opacity(0.18), lineWidth: 0.5)
            }
        }
        .allowsHitTesting(false)
    }
}

private func categoryColor(_ category: String, scheme: ColorScheme) -> Color {
    switch category {
    case "collection":
        return scheme == .dark ? OEMPalette.accent : Color(red: 224 / 255, green: 161 / 255, blue: 0)
    case "archives":
        return scheme == .dark ? Color(red: 94 / 255, green: 142 / 255, blue: 1) : OEMPalette.accentBlue
    case "exploration":
        return scheme == .dark ? OEMPalette.accentWarm : Color(red: 230 / 255, green: 110 / 255, blue: 25 / 255)
    default:
        return .accentColor
    }
}

private func progressTrack(_ scheme: ColorScheme) -> Color {
    Color.primary.opacity(scheme == .dark ? 0.14 : 0.08)
}

private struct CapsuleGaugeStyle: GaugeStyle {
    let tint: Color
    let height: CGFloat
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        GeometryReader { geometry in
            Capsule().fill(progressTrack(scheme))
                .overlay(alignment: .leading) {
                    Capsule().fill(tint)
                        .frame(width: geometry.size.width * configuration.value)
                }
                .clipShape(Capsule())
                .animation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.85),
                           value: configuration.value)
        }
        .frame(height: height)
    }
}

private struct ProgressCount: Equatable {
    private(set) var collected = 0
    private(set) var total = 0

    var complete: Bool { total > 0 && collected == total }
    var percent: Int { collected * 100 / max(1, total) }
    var percentText: Text { Text(Double(percent) / 100, format: .percent) }
    var countText: Text { Text("\(collected) / \(total)") }
    var accessibilityValue: Text { Text("\(countText), \(percentText)") }

    mutating func add(collected: Bool) {
        total += 1
        if collected { self.collected += 1 }
    }

    func countLine() -> some View {
        (Text("\(collected)").font(.headline.weight(.semibold))
         + Text(" / \(total)").font(.caption.weight(.medium)).foregroundStyle(.secondary))
            .monospacedDigit()
            .contentTransition(.numericText())
            .lineLimit(1)
            .minimumScaleFactor(0.75)
    }

    func gauge(tint: Color, height: CGFloat) -> some View {
        Gauge(value: Double(collected), in: 0...Double(max(1, total))) { EmptyView() }
            .gaugeStyle(CapsuleGaugeStyle(tint: complete ? .green : tint, height: height))
    }

    @ViewBuilder var status: some View {
        if complete {
            Image(systemName: "checkmark.circle.fill").font(.caption2).foregroundStyle(.green)
        } else {
            percentText.font(.caption2.weight(.semibold)).monospacedDigit().foregroundStyle(.secondary)
                .contentTransition(.numericText())
        }
    }
}

private struct DetailStatistics: View {
    @Environment(MapState.self) private var map
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let point: Catalog.Point
    let item: Catalog.Item

    private struct Input: Equatable {
        let pointID: String
        let type: String
        let subregion: String?
        let region: String
        let collected: Set<String>
    }

    private let labels = ["world", "main", "sub"]
    @State private var counts = Array(repeating: ProgressCount(), count: 3)

    var body: some View {
        HStack(alignment: .center, spacing: 0) {
            ForEach(labels.indices, id: \.self) { index in
                let label = map.ui("detail.stat." + labels[index])
                let progress = counts[index]
                if index > 0 { Divider().frame(height: 44).opacity(0.55) }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 4) {
                        Text(label).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                            .lineLimit(1).minimumScaleFactor(0.85)
                        Spacer(minLength: 0)
                        progress.status
                    }
                    progress.countLine()
                    progress.gauge(tint: categoryColor(item.category, scheme: scheme), height: 5)
                }
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(label)
                .accessibilityValue(progress.accessibilityValue)
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 12)
        .modifier(SheetPlatter(cornerRadius: 18))
        .padding(.horizontal, 12)
        .animation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.85), value: counts)
        .onChange(of: Input(pointID: point.id, type: point.type, subregion: point.subregion,
                            region: map.region, collected: map.collected), initial: true) { _, input in
            var scopes = Array(repeating: ProgressCount(), count: labels.count)
            for (region, points) in map.catalog.points {
                for point in points where point.type == input.type {
                    let collected = map.isCollected(point)
                    scopes[0].add(collected: collected)
                    if region == input.region {
                        scopes[1].add(collected: collected)
                        if point.subregion == input.subregion { scopes[2].add(collected: collected) }
                    }
                }
            }
            counts = scopes
        }
    }
}

private struct RegionProgress {
    struct Category: Identifiable {
        let category: Catalog.Category
        let count: ProgressCount
        var id: String { category.id }
    }

    struct Subregion: Identifiable {
        let area: Catalog.Region.Area
        let count: ProgressCount
        var id: String { area.id }
    }

    var overall = ProgressCount()
    var categories: [Category] = []
    var items: [String: ProgressCount] = [:]
    var subregions: [Subregion] = []

    @MainActor init() {}

    @MainActor init(region: String, map: MapState) {
        let itemCategories = Dictionary(uniqueKeysWithValues: map.catalog.items.map { ($0.id, $0.category) })
        var categories: [String: ProgressCount] = [:]
        var areas: [String: ProgressCount] = [:]
        for point in map.catalog.points[region] ?? [] where map.isCollectible(point) {
            guard let category = itemCategories[point.type] else { continue }
            let collected = map.isCollected(point)
            overall.add(collected: collected)
            categories[category, default: ProgressCount()].add(collected: collected)
            items[point.type, default: ProgressCount()].add(collected: collected)
            if let subregion = point.subregion {
                areas[subregion, default: ProgressCount()].add(collected: collected)
            }
        }
        self.categories = Catalog.collectibleCategoryOrder.compactMap { id in
            guard let count = categories[id],
                  let category = map.catalog.categories.first(where: { $0.id == id }) else { return nil }
            return Category(category: category, count: count)
        }
        subregions = (map.catalog.regions[region]?.areas ?? []).compactMap { area in
            areas[area.id].map { Subregion(area: area, count: $0) }
        }
    }
}

private struct ProgressInput: Equatable {
    let region: String
    let collected: Set<String>
}

private struct RegionProgressOverview: View {
    @Environment(MapState.self) private var map
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var summary = RegionProgress()
    @State private var expandedCategory: String?

    private var selectionTint: Color { scheme == .dark ? OEMPalette.accent : OEMPalette.accentBlue }
    private var animation: Animation? { reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.85) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            hero
            if let expandedCategory {
                itemList(category: expandedCategory)
            }
            if !summary.subregions.isEmpty {
                subregionList
            }
        }
        .onChange(of: ProgressInput(region: map.region, collected: map.collected), initial: true) { old, new in
            if old.region != new.region { expandedCategory = nil }
            withAnimation(old.region == new.region && old.collected != new.collected ? animation : nil) {
                summary = RegionProgress(region: new.region, map: map)
            }
        }
    }

    private var hero: some View {
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                OEMAssetImage(name: "_" + map.region, template: true)
                    .scaledToFit().frame(width: 22, height: 22).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(map.regionTitle(map.region)).font(.headline)
                    Text(map.ui("detail.label.collectionRate")).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 1) {
                    HStack(spacing: 5) {
                        if summary.overall.complete {
                            Image(systemName: "checkmark.circle.fill").font(.caption).foregroundStyle(.green)
                        }
                        summary.overall.percentText.font(.title2.weight(.bold)).fontDesign(.rounded)
                            .monospacedDigit().contentTransition(.numericText())
                    }
                    summary.overall.countText.font(.caption.weight(.medium)).monospacedDigit()
                        .foregroundStyle(.secondary).contentTransition(.numericText())
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text("\(map.regionTitle(map.region)), \(map.ui("detail.label.collectionRate"))"))
            .accessibilityValue(summary.overall.accessibilityValue)
            capacityBar
            if !summary.categories.isEmpty {
                Divider().opacity(0.5)
                HStack(alignment: .top, spacing: 0) {
                    ForEach(summary.categories) { entry in
                        if entry.id != summary.categories.first?.id {
                            Divider().frame(height: 46).opacity(0.5)
                        }
                        categoryColumn(entry)
                    }
                }
            }
        }
        .padding(14)
        .modifier(SheetPlatter(cornerRadius: 18))
    }

    private var capacityBar: some View {
        let segments = summary.categories.filter { $0.count.collected > 0 }
        return GeometryReader { geometry in
            let filledWidth = geometry.size.width * CGFloat(summary.overall.collected) / CGFloat(max(1, summary.overall.total))
            let gaps = CGFloat(max(0, segments.count - 1))
            let gap = min(2, filledWidth / max(1, gaps * 2))
            // Budget separators within the filled span so its endpoint still
            // represents the overall rate, including when every point is collected.
            let colorWidth = filledWidth - gaps * gap
            ZStack(alignment: .leading) {
                Capsule().fill(progressTrack(scheme))
                HStack(spacing: gap) {
                    ForEach(segments) { entry in
                        categoryColor(entry.id, scheme: scheme)
                            .frame(width: colorWidth * CGFloat(entry.count.collected) / CGFloat(max(1, summary.overall.collected)))
                    }
                }
            }
            .clipShape(Capsule())
        }
        .frame(height: 8)
        .accessibilityHidden(true)
    }

    private func categoryColumn(_ entry: RegionProgress.Category) -> some View {
        let active = expandedCategory == entry.id
        let tint = categoryColor(entry.id, scheme: scheme)
        let title = map.title(entry.category)
        return Button {
            withAnimation(animation) { expandedCategory = active ? nil : entry.id }
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 4) {
                    Circle().fill(tint).frame(width: 7, height: 7)
                    Text(title).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                        .lineLimit(1).minimumScaleFactor(0.85)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary).rotationEffect(.degrees(active ? 180 : 0))
                }
                HStack(spacing: 4) {
                    entry.count.countLine()
                    if entry.count.complete { entry.count.status }
                }
                entry.count.gauge(tint: tint, height: 4.5)
            }
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, minHeight: 44)
            .padding(.vertical, 2)
            .background(Color.primary.opacity(active ? (scheme == .dark ? 0.08 : 0.05) : 0),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(entry.count.accessibilityValue)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func itemList(category: String) -> some View {
        let items = map.catalog.items.filter { $0.category == category && summary.items[$0.id] != nil }
        let tint = categoryColor(category, scheme: scheme)
        return VStack(spacing: 0) {
            ForEach(items) { item in
                if let count = summary.items[item.id] {
                    if item.id != items.first?.id { Divider().padding(.leading, 52) }
                    let selected = map.selected.contains(item.id)
                    Button { map.toggle(item.id) } label: {
                        HStack(spacing: 10) {
                            OEMItemImage(name: item.icon).frame(width: 28, height: 28)
                            Text(map.title(item)).font(.subheadline).lineLimit(1)
                            Spacer(minLength: 4)
                            VStack(alignment: .trailing, spacing: 4) {
                                HStack(spacing: 4) {
                                    if count.complete { count.status }
                                    count.countText.font(.caption.monospacedDigit())
                                        .contentTransition(.numericText())
                                }
                                count.gauge(tint: tint, height: 4).frame(width: 52)
                            }
                            Image(systemName: "checkmark").font(.caption.weight(.semibold))
                                .foregroundStyle(selectionTint).frame(width: 14).opacity(selected ? 1 : 0)
                        }
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(map.title(item))
                    .accessibilityValue(count.accessibilityValue)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
        .modifier(SheetPlatter(cornerRadius: 18))
    }

    private var subregionList: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(map.ui("detail.stat.sub")).font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary).padding(.leading, 6)
            VStack(spacing: 0) {
                ForEach(summary.subregions) { entry in
                    if entry.id != summary.subregions.first?.id { Divider().padding(.leading, 14) }
                    subregionRow(entry)
                }
            }
            .modifier(SheetPlatter(cornerRadius: 18))
        }
    }

    private func subregionRow(_ entry: RegionProgress.Subregion) -> some View {
        let selected = map.currentSubregion == entry.id
        let title = map.subregionTitle(entry.area, in: map.region)
        return Button { map.selectSubregion(entry.id, in: map.region) } label: {
            HStack(spacing: 8) {
                if selected {
                    Image(systemName: "location.fill").font(.caption2).foregroundStyle(selectionTint)
                }
                Text(title).font(.subheadline.weight(selected ? .semibold : .regular))
                Spacer(minLength: 4)
                VStack(alignment: .trailing, spacing: 4) {
                    entry.count.countText.font(.caption.monospacedDigit()).contentTransition(.numericText())
                    entry.count.gauge(tint: selectionTint, height: 4).frame(width: 58)
                }
                entry.count.status.frame(minWidth: 34, alignment: .trailing)
                Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .frame(minHeight: 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(entry.count.accessibilityValue)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct DesktopFilterList: View {
    let availableWidth: CGFloat
    @Environment(MapState.self) private var map
    @State private var offset: CGFloat = 0
    private var items: [Catalog.Item] {
        map.selectionOrder.reversed().compactMap { id in
            map.catalog.items.first { $0.id == id && $0.category != "archives" }
        }
    }
    var body: some View {
        let contentWidth = CGFloat(items.count) * 44 + 12
        let width = min(availableWidth, items.count >= 8 ? 356 : CGFloat(items.count) * 44 + 16)
        if !items.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(items) { item in
                        Button { withAnimation(OEMMotion.standard) { map.toggle(item.id) } } label: {
                            OEMAssetImage(name: item.icon, item: true).scaledToFit().frame(width: 40, height: 40)
                        }.buttonStyle(.plain).accessibilityLabel(map.title(item)).help(map.title(item))
                    }
                }.padding(.horizontal, 8).frame(height: 56)
                    .background(GeometryReader { geometry in
                        Color.clear.preference(key: FilterOffset.self, value: geometry.frame(in: .named("desktopFilters")).minX)
                    })
            }
            .coordinateSpace(name: "desktopFilters")
            .onPreferenceChange(FilterOffset.self) { offset = $0 }
            .frame(width: max(0, width), height: 56)
            .mask(LinearGradient(stops: [
                .init(color: offset < -1 ? .clear : .black, location: 0),
                .init(color: .black, location: min(0.5, 36 / max(1, width))),
                .init(color: .black, location: max(0.5, 1 - 36 / max(1, width))),
                .init(color: offset + contentWidth > width + 1 ? .clear : .black, location: 1)
            ], startPoint: .leading, endPoint: .trailing))
            .oemGlass(in: RoundedRectangle(cornerRadius: 6))
            .shadow(color: .black.opacity(0.6), radius: 2.5)
            .animation(OEMMotion.standard, value: items.map(\.id))
        }
    }
}

struct AccountCard: View {
    @Environment(MapState.self) private var map
    @Environment(AccountState.self) private var account
    @AppStorage("guestCardID") private var guestID = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(10).description
    @State private var availableWidth: CGFloat = 336
    private var group: String {
        guard let user = account.user else { return "guest" }
        return ["a": "admin", "p": "pioneer", "s": "suspend", "r": "robot", "n": "normal"][user.role ?? "n"] ?? "normal"
    }
    private var caption: String {
        guard let user = account.user else { return map.ui("idcard.registip") }
        guard let raw = user.registeredAt else { return map.ui("idcard.since") + " --" }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = iso.date(from: raw) ?? ISO8601DateFormatter().date(from: raw)
        let sql = DateFormatter(); sql.locale = Locale(identifier: "en_US_POSIX"); sql.timeZone = TimeZone(secondsFromGMT: 0); sql.dateFormat = "yyyy-MM-dd HH:mm:ss"
        guard let value = date ?? sql.date(from: raw) else { return map.ui("idcard.since") + " --" }
        let absolute = DateFormatter(); absolute.locale = Locale(identifier: map.language); absolute.dateStyle = .short
        let relative = RelativeDateTimeFormatter(); relative.locale = Locale(identifier: map.language); relative.unitsStyle = .short
        return map.ui("idcard.since") + " " + absolute.string(from: value) + " (" + relative.localizedString(for: value, relativeTo: Date()) + ")"
    }
    var body: some View {
        GeometryReader { geometry in
            let scale = min(1, geometry.size.width / 336)
            IdentityCard(
                name: account.user?.nickname ?? "Anominstrator",
                identifier: (account.user == nil ? "GID: " : "UID: ") + (account.user.map { $0.needsProfileSetup ? map.ui("idcard.unassigned") : $0.uid } ?? guestID),
                group: map.ui("idcard.group") + map.ui("idcard." + group),
                caption: caption,
                title: account.user?.role?.uppercased() ?? "G",
                avatar: account.user?.avatar,
                karma: account.user?.karma,
                locale: map.language,
                avatarHint: map.ui("idcard.profile.avatarHint")
            ) { map.panel = .account }
            .scaleEffect(scale, anchor: .top)
            .frame(width: geometry.size.width, alignment: .top)
            .onAppear { availableWidth = geometry.size.width }
            .onChange(of: geometry.size.width) { _, width in availableWidth = width }
        }
        // Reserve the scaled height as well as scaling the drawing on narrow sidebars.
        .frame(height: 136 * min(1, availableWidth / 336))
        .padding(.vertical, 24)
        .onAppear {
            if UserDefaults.standard.object(forKey: "guestCardID") == nil {
                UserDefaults.standard.set(guestID, forKey: "guestCardID")
            }
        }
    }
}

/// The card is a fixed design canvas, not a stack of interchangeable form rows.
/// Baselines and avatar crops follow idcard.module.scss and _avatar.scss.
struct IdentityCard: View {
    let name: String
    let identifier: String
    let group: String
    let caption: String
    let title: String
    let avatar: Int?
    var karma: Double? = nil
    let locale: String
    let avatarHint: String
    let openProfile: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lightAngle: Double = 90
    @State private var avatarHovered = false
    private var dark: Bool { scheme == .dark }
    private var ink: Color { dark ? Color(white: 248 / 255) : Color(white: 0.2) }
    private var accent: Color { dark ? Color(red: 1, green: 229 / 255, blue: 36 / 255) : OEMPalette.accentWarm }
    private var crop: (width: CGFloat, height: CGFloat, x: CGFloat, y: CGFloat) {
        if avatar == 33 { return (103, 112, -11, -28) }
        if let avatar, avatar >= 2 { return (88, 103, -4, -14) }
        return (116, 114, -20, -30)
    }
    private var nameFace: String {
        ["zh-CN": "UDShinGoSCGbe-DeB", "zh-HK": "UDShinGo_HK_DB", "ja-JP": "ShinGoPr6N-DeBold"][locale] ?? "HarmonyOSSans-Regular"
    }
    private var captionText: AttributedString {
        let regional = ["zh-CN": "MOUDShinGoSCGb4-R", "zh-HK": "UDShinGo_HK_R", "ja-JP": "ShinGoPr6N-Regular"][locale]
        var result = AttributedString()
        for character in caption {
            var run = AttributedString(String(character))
            let latin = character.unicodeScalars.allSatisfy { $0.value < 0x0250 }
            run.font = .custom(latin ? "FedraSansPro-Book" : regional ?? "FedraSansPro-Book", fixedSize: 11.68)
            result.append(run)
        }
        return result
    }
    private var lightDirection: UnitPoint {
        let radians = lightAngle * .pi / 180
        // CSS gradient angles use physical coordinates, not a normalized square.
        let length = abs(342 * sin(radians)) + abs(142 * cos(radians))
        return UnitPoint(x: 0.5 + sin(radians) * length / 684, y: 0.5 - cos(radians) * length / 284)
    }
    var body: some View {
        ZStack(alignment: .topLeading) {
            CardOutline(radius: 32)
                .fill(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .clear, location: 0.2), .init(color: accent, location: 1)], startPoint: UnitPoint(x: 1 - lightDirection.x, y: 1 - lightDirection.y), endPoint: lightDirection))
                .frame(width: 342, height: 142).offset(x: -3, y: -3)
            paper.clipShape(CardOutline(radius: 30))
            avatarButton.offset(x: 24, y: 28)
            Text(OEMType.text(group, size: 18.4, locale: locale))
                .tracking(-0.5).lineLimit(1)
                .frame(width: 154, height: 22.08, alignment: .leading).offset(x: 124, y: 23)
            Text(captionText)
                .tracking(-0.8).foregroundStyle(dark ? Color(white: 0.8) : Color(white: 0.4))
                .lineLimit(1).frame(width: 154, height: 23.5, alignment: .leading).offset(x: 124, y: 40)
            Text(name)
                .font(.custom(nameFace, fixedSize: 20))
                .tracking(-1).lineLimit(1)
                .frame(width: 144, height: 26, alignment: .leading).offset(x: 124, y: 77)
            Text(identifier)
                .font(.custom("Novecento-Medium", fixedSize: 15.2))
                .tracking(-1).lineLimit(1)
                .foregroundStyle(dark ? Color(white: 217 / 255) : Color(white: 0.4))
                .frame(width: 188, height: 21.5, alignment: .leading).offset(x: 124, y: 99.5)
            if let karma {
                let level = Int(min(5, max(0, floor(karma))))
                OEMAssetImage(name: "Karma\(level)").scaledToFit().frame(width: 27, height: 7.5)
                    .offset(x: 282.5, y: 52)
                    .accessibilityLabel((Localization.bundled.catalogs[locale]?.ui["idcard.karma"] ?? Localization.bundled.catalogs["en-US"]!.ui["idcard.karma"]!) + ": " + String(karma))
            }
            Text(title).font(.custom("RobotoSlab-Bold", fixedSize: 16))
                .frame(width: 24, height: 24)
                .background(dark ? Color(white: 0.4) : Color(white: 0.8))
                .shadow(color: dark ? .white.opacity(0.43) : .black.opacity(0.5), radius: 2)
                .offset(x: 284, y: 24.5)
        }
        .frame(width: 336, height: 136, alignment: .topLeading)
        .foregroundStyle(ink)
        .onContinuousHover { phase in
            switch phase {
            case .active(let location):
                let angle = atan2(location.x - 168, 68 - location.y) * 180 / .pi
                let delta = (angle - lightAngle).truncatingRemainder(dividingBy: 360)
                lightAngle += delta > 180 ? delta - 360 : delta < -180 ? delta + 360 : delta
            case .ended:
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) { lightAngle = 90 }
            }
        }
    }
    private var avatarButton: some View {
        Button(action: openProfile) {
            ZStack(alignment: .topLeading) {
                Rectangle().fill((dark ? Color(white: 161 / 255) : Color(white: 248 / 255)).shadow(.inner(color: dark ? .white : Color(white: 161 / 255), radius: 3))).frame(width: 88, height: 88)
                Rectangle().strokeBorder(avatarHovered ? accent : dark ? .white : Color(white: 161 / 255), lineWidth: 4).frame(width: 88, height: 88)
                if let image = OEMResources.image(avatar.map { "Source/images/avatar/avt_\($0).webp" } ?? "Source/images/UI/avt/end.webp") {
                    Image(uiImage: image).resizable().scaledToFill()
                        .frame(width: crop.width, height: crop.height, alignment: .top).clipped()
                        // CSS background starts inside the four-point frame border.
                        .offset(x: crop.x + 4, y: crop.y + 4)
                        .shadow(color: dark ? Color(white: 0.2) : Color(white: 161 / 255), radius: 3, x: 1, y: 2)
                }
            }.frame(width: 88, height: 88, alignment: .topLeading)
                .overlay(Rectangle().stroke(avatarHovered ? accent : .clear, lineWidth: 3).padding(-5))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(avatarHint)
            .onHover { avatarHovered = $0 }
    }
    private var paper: some View {
        ZStack(alignment: .leading) {
            (dark ? Color(white: 0.2) : Color(red: 245 / 255, green: 240 / 255, blue: 235 / 255))
            if let image = OEMResources.image("Source/images/UI/avt/contour.webp") {
                Group {
                    if dark { contour(image) }
                    else { contour(image).colorInvert() }
                }
                .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .white, location: 0.1), .init(color: .white, location: 0.8), .init(color: .clear, location: 1)], startPoint: .leading, endPoint: .trailing))
                .frame(width: 168, height: 136)
            }
            if let image = OEMResources.image("Source/images/UI/avt/noise.webp") {
                Group {
                    if dark { Image(uiImage: image).resizable().interpolation(.none).scaledToFit() }
                    else { Image(uiImage: image).resizable().interpolation(.none).scaledToFit().colorInvert() }
                }.frame(width: 336, height: 136, alignment: .trailing)
            }
        }.frame(width: 336, height: 136)
    }
    private func contour(_ image: UIImage) -> some View {
        Image(uiImage: image).resizable().scaledToFill()
            .frame(width: 168, height: 136).clipped()
            .contrast(0).brightness(0.375)
            .shadow(color: Color(white: 0.4), radius: 0.5, y: 1)
    }
}

/// CSS corner-shape: superellipse(1.5), whose exponent is 2^1.5.
private struct CardOutline: Shape {
    let radius: CGFloat
    func path(in rect: CGRect) -> Path {
        let r = min(radius, min(rect.width, rect.height) / 2)
        let power = 2 / pow(2.0, 1.5)
        let corners: [(CGPoint, Double)] = [
            (CGPoint(x: rect.maxX - r, y: rect.minY + r), -.pi / 2),
            (CGPoint(x: rect.maxX - r, y: rect.maxY - r), 0),
            (CGPoint(x: rect.minX + r, y: rect.maxY - r), .pi / 2),
            (CGPoint(x: rect.minX + r, y: rect.minY + r), .pi)
        ]
        return Path { path in
            for (index, corner) in corners.enumerated() {
                for step in 0...24 {
                    let angle = corner.1 + Double(step) / 24 * .pi / 2
                    let x = cos(angle), y = sin(angle)
                    let point = CGPoint(x: corner.0.x + r * (x < 0 ? -1 : 1) * pow(abs(x), power),
                                        y: corner.0.y + r * (y < 0 ? -1 : 1) * pow(abs(y), power))
                    if index == 0 && step == 0 { path.move(to: point) }
                    else { path.addLine(to: point) }
                }
            }
            path.closeSubpath()
        }
    }
}

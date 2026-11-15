import SwiftUI
import UIKit

enum SearchMetrics {
    static let rowHeight: CGFloat = 44
    static let inset: CGFloat = 12
    static let nativeInset: CGFloat = 8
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
            } else if !map.query.isEmpty { PointSearchResults() }
        }
        .onChange(of: map.detailNavigationRevision) { searching = false }
    }
}

/// Embedded in the map page so horizontal navigation and app-level sheets retain ownership.
/// Header and content lifetimes are independent of the container's presentation height.
struct MapBottomContainer<Header: View, Content: View>: View {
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
    @State private var snap = 0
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
            let drag = DragGesture(minimumDistance: 8, coordinateSpace: .global)
                .updating($headerDragging) { _, active, _ in active = true }
                .onChanged { value in
                    guard abs(value.translation.height) > abs(value.translation.width) else { return }
                    guard dragOwner != .body else { return }
                    if dragOwner == nil {
                        dragGeneration += 1
                        dragOwner = .header
                        dragStartHeight = height
                    }
                    draggedHeight = min(max((dragStartHeight ?? height) - value.translation.height, heights[0]), heights[2])
                }
                .onEnded { value in
                    guard dragOwner == .header, let start = dragStartHeight else { return }
                    let projected = start - value.predictedEndTranslation.height
                    let destination = heights.indices.min(by: { abs(heights[$0] - projected) < abs(heights[$1] - projected) }) ?? index
                    // Settle from the last displayed height in the same transaction;
                    // a gesture-state reset must not restore the old detent first.
                    withAnimation(settling) {
                        snap = destination
                        draggedHeight = nil
                        dragStartHeight = nil
                        dragOwner = nil
                    }
                }
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                ScrollViewReader { proxy in
                ScrollView {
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
                        .allowsHitTesting(index > 0)
                        .accessibilityHidden(index == 0)
                    }

                }
                .scrollClipDisabled()
                .scrollDismissesKeyboard(.interactively)
                .scrollDisabled(index == 0)
                .nativeScrollBar(edge: .top) {
                    VStack(spacing: 0) {
                        Button {
                            withAnimation(settling) { snap = index == 0 ? 1 : 0 }
                            if snap == 0 { onCollapse() }
                        } label: {
                            Capsule().fill(.secondary.opacity(0.4)).frame(width: 56, height: 4)
                                .frame(maxWidth: .infinity).frame(height: 12 + 4 * opening).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("展开或收起地图面板")
                        .accessibilityValue(["收起", "半屏", "全屏"][index])
                        header(index == 0)
                            .padding(.horizontal, SearchMetrics.inset).padding(.bottom, SearchMetrics.inset)
                    }
                    .contentShape(Rectangle())
                    .highPriorityGesture(drag)
                }
                .nativeScrollEdges()
                .frame(height: height, alignment: .top)
                .frame(maxWidth: .infinity)
                .oemGlass(in: shape)
                .clipShape(shape)
                .shadow(color: OEMPalette.panelShadow, radius: 10, y: -3)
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
            .onAppear { if hasDetail || expand { snap = 1 } }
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
        .nativeScrollBar(edge: .top) {
            OEMAssetImage(name: "observator_6").scaledToFit()
                .frame(height: 80).padding(4).frame(maxWidth: .infinity)
                .background(scheme == .dark ? OEMPalette.ink : OEMPalette.paper)
        }
        .nativeScrollEdges()
        .oemGlass(in: Rectangle())
    }
}

private struct NativeSearchBar: UIViewRepresentable {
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
        var parent: NativeSearchBar
        var updating = false

        init(_ parent: NativeSearchBar) { self.parent = parent }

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
            NativeSearchBar(text: $map.query, placeholder: map.ui("search.placeholder"), searching: searching)
                .padding(.horizontal, -SearchMetrics.nativeInset)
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
    @State private var expandedName: String?
    private var statistics: (counts: [String: Int], collected: [String: Int], ids: Set<String>) {
        var result: (counts: [String: Int], collected: [String: Int], ids: Set<String>) = ([:], [:], [])
        let collected = map.collected
        for point in map.points {
            result.counts[point.type, default: 0] += 1
            result.ids.insert(point.id)
            if collected.contains(point.id) { result.collected[point.type, default: 0] += 1 }
        }
        return result
    }
    var body: some View {
        let statistics = statistics
        let counts = statistics.counts
        let query = (self.query ?? map.query).trimmingCharacters(in: .whitespacesAndNewlines)
        let items = map.catalog.items.filter { (counts[$0.id] ?? 0) > 0 && (query.isEmpty || map.title($0).localizedCaseInsensitiveContains(query) || $0.id.localizedCaseInsensitiveContains(query)) }
        Group {
            if let added = map.catalog.newlyAdded {
                let regionIDs = statistics.ids
                let addedIDs = added.mapValues { Set($0).intersection(regionIDs) }
                let newItems = items.filter { !(addedIDs[$0.id] ?? []).isEmpty }
                if !newItems.isEmpty {
                    CategoryPanel(category: Catalog.Category(id: "version-new", title: map.ui("sidebar.newlyAdded")), items: newItems,
                                  counts: addedIDs.mapValues(\.count), searching: !query.isEmpty,
                                  columns: columns, usesBinders: false, mobile: mobile, expandedName: $expandedName,
                                  collectedCounts: addedIDs.mapValues { $0.intersection(map.collected).count })
                }
            }
            ForEach(map.orderedCategories) { category in
                let members = items.filter { $0.category == category.id }
                if !members.isEmpty {
                    CategoryPanel(category: category, items: members, counts: counts, searching: !query.isEmpty, columns: columns, usesBinders: mobile || columns >= 3, mobile: mobile, expandedName: $expandedName, collectedCounts: statistics.collected)
                        .dropDestination(for: String.self) { ids, _ in
                            guard let source = ids.first, map.catalog.categories.contains(where: { $0.id == source }) else { return false }
                            withAnimation(OEMMotion.standard) { map.moveCategory(source, before: category.id) }
                            return true
                        }
                }
            }
        }
        .onChange(of: query) { _, _ in expandedName = nil }
        .onChange(of: map.region) { _, _ in expandedName = nil }
        .onChange(of: map.language) { _, _ in expandedName = nil }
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
    @Environment(\.colorScheme) private var scheme
    let collectedCounts: [String: Int]
    private var expanded: Bool { map.categoryExpansion[category.id] ?? false }
    private var compactItems: Bool { mobile && columns >= 3 }
    private var ownsExpandedName: Bool {
        guard let expandedName else { return false }
        return expandedName.hasPrefix("category:\(category.id)/") || map.catalog.groups.contains {
            $0.category == category.id && expandedName.hasPrefix("binder:\($0.id)/")
        }
    }
    var body: some View {
        VStack(spacing: 0) {
            Button { expandedName = nil; withAnimation(OEMMotion.standard) { map.categoryExpansion[category.id] = !expanded } } label: {
                HStack(spacing: 0) {
                    OEMAssetImage(name: category.id == "version-new" ? "filter" : category.id, template: true).scaledToFit().frame(width: 16, height: 16)
                        .scaleEffect(categoryIconScale)
                        .shadow(color: .black.opacity(0.25), radius: 1.5, y: 2)
                        .frame(width: 48, height: 48)
                    Text(OEMType.text(map.title(category), size: 16, locale: map.language))
                        .lineLimit(1).shadow(color: .black.opacity(scheme == .dark ? 0.8 : 0.25), radius: 1.5, y: 2)
                    Spacer()
                    OEMDisclosure().fill(expanded || searching ? (scheme == .dark ? OEMPalette.accent : OEMPalette.accentWarm) : OEMPalette.text)
                        .frame(width: 9.6, height: 11.1)
                        .frame(width: 12.8, height: 12.8)
                        .rotationEffect(.degrees(expanded || searching ? 90 : 0))
                        .offset(y: 1)
                        .padding(.trailing, 16)

                }
                .frame(height: 48).contentShape(Rectangle())
            }.buttonStyle(.plain)
                .modifier(CategoryDrag(id: category.id))
                .contextMenu {
                    Button(map.ui("contextMenu.selectAllCategoryFilters")) {
                        expandedName = nil
                        map.setSelected(items.map(\.id), selected: true)
                    }
                    Button(map.ui("contextMenu.deselectAllCategoryFilters")) {
                        expandedName = nil
                        map.setSelected(items.map(\.id), selected: false)
                    }
                }
            if expanded || searching {
                let groups = map.catalog.groups.filter { usesBinders && $0.category == category.id && $0.items.contains(where: { id in items.contains(where: { $0.id == id }) }) }
                let grouped = Set(groups.flatMap(\.items))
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
        }
        .foregroundStyle(OEMPalette.text)
        .background(category.id == "version-new" ? (scheme == .dark ? Color(white: 0.4) : Color(red: 245 / 255, green: 240 / 255, blue: 235 / 255)) : OEMPalette.panel, in: RoundedRectangle(cornerRadius: 3))
        .overlay(alignment: .topTrailing) {
            if category.id == "version-new" {
                Text("NEW!!").font(OEMType.label(10, emphasis: true)).fontWeight(.black)
                    .foregroundStyle(OEMPalette.charcoal).padding(.horizontal, 3).padding(.vertical, 2)
                    .background(OEMPalette.accent, in: RoundedRectangle(cornerRadius: 2))
                    .shadow(color: .black.opacity(0.25), radius: 1.5, y: 2)
                    .offset(x: 4, y: -8).allowsHitTesting(false)
            }
        }
        .compositingGroup()
        .zIndex(ownsExpandedName ? 1 : 0)
        .onChange(of: expanded) { _, value in
            if !value, ownsExpandedName { expandedName = nil }
        }
        .shadow(color: .black.opacity(0.25), radius: 2, y: 3)
    }
    private var categoryIconScale: CGFloat {
        ["collection": 1.08, "valuable": 1.08, "exploration": 1.1,
         "combat": 0.9, "npc": 1.15, "facility": 0.95, "mob": 1.02, "boss": 1.25][category.id] ?? 1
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
        GeometryReader { proxy in
            Button {
                expandedName = truncated ? expansionID : nil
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
                                Text("\(completed)/\(count)").font(OEMType.number(12.8).weight(.semibold))
                                    .foregroundStyle(completed >= count && count > 0 ? OEMPalette.text : scheme == .dark ? Color(red: 242 / 255, green: 242 / 255, blue: 235 / 255) : OEMPalette.stats)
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
                    .modifier(ItemSelection(selected: selected, progress: count > 0 ? Double(completed) / Double(count) : 0))
                    .background(expanded ? OEMPalette.panel : .clear)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        if expanded { onExpandedHeight(height) }
                    }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(OutsideTap(active: expanded) {
                if expandedName == expansionID { expandedName = nil }
            })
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
            .accessibilityLabel("\(map.title(item))，\(completed) / \(count)")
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
    private var completed: Int { group.items.reduce(0) { $0 + (collectedCounts[$1] ?? 0) } }
    private var active: Bool { !group.items.isEmpty && group.items.allSatisfy { map.selected.contains($0) } }
    private var complete: Bool { total > 0 && completed >= total }
    private var compactItems: Bool { mobile && columns >= 3 }
    private var children: [Catalog.Item] {
        items.enumerated().sorted { lhs, rhs in
            let leftComplete = (counts[lhs.element.id] ?? 0) > 0 && (collectedCounts[lhs.element.id] ?? 0) >= (counts[lhs.element.id] ?? 0)
            let rightComplete = (counts[rhs.element.id] ?? 0) > 0 && (collectedCounts[rhs.element.id] ?? 0) >= (counts[rhs.element.id] ?? 0)
            return leftComplete == rightComplete ? lhs.offset < rhs.offset : leftComplete
        }.map(\.element)
    }
    var body: some View {
        VStack(spacing: 0) {
            Button {
                expandedName = nil
                let next = !active
                map.setSelected(group.items, selected: next)
            } label: {
                HStack(spacing: 0) {
                    OEMItemImage(name: group.icon).frame(width: 40, height: 40).frame(width: 44)
                    Text(OEMType.text(map.title(group), size: 12.8, emphasis: true, locale: map.language))
                        .tracking(-0.2).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                    Text("\(completed)/\(total)").font(OEMType.number(12.8).weight(.semibold))
                        .foregroundStyle(active || complete ? OEMPalette.text : scheme == .dark ? Color(red: 242 / 255, green: 242 / 255, blue: 235 / 255) : OEMPalette.stats)
                        .padding(.leading, 6)
                }.frame(minHeight: 40).offset(x: -5).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : [])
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
        .background(active ? (scheme == .dark ? OEMPalette.ink : OEMPalette.paper) : .clear)
        .overlay(alignment: .top) {
            if active { Rectangle().fill(complete ? (scheme == .dark ? OEMPalette.accent : OEMPalette.accentWarm) : scheme == .dark ? Color(white: 228 / 255) : OEMPalette.charcoal).frame(height: 4) }
        }
        .compositingGroup()
        .zIndex(expandedName?.hasPrefix("binder:\(group.id)/") == true ? 1 : 0)
        .shadow(color: .black.opacity(active ? 0.4 : hovered ? 0.2 : 0), radius: 2, y: 3)
        .onHover { hovered = $0 }.offset(y: hovered ? -1 : 0)
        .animation(OEMMotion.standard, value: active)
        .animation(OEMMotion.standard, value: completed)
        .animation(OEMMotion.standard, value: hovered)
    }
}

private struct CategoryDrag: ViewModifier {
    let id: String
    @ViewBuilder func body(content: Content) -> some View {
        if id == "version-new" { content }
        else { content.draggable(id) }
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
    var body: some View {
        if let point = map.detail, let item = map.catalog.items.first(where: { $0.id == point.type }) {
            let regionPoints = map.points.filter { $0.type == point.type }
            let scopes = [map.catalog.points.values.flatMap { $0 }.filter { $0.type == point.type }, regionPoints, regionPoints.filter { $0.subregion == point.subregion }]
            VStack(alignment: .leading, spacing: 20) {
                if showsHeader { PointDetailHeader() }
                DetailStatistics(scopes: scopes)
                if item.category == "archives" { ArchiveContent(type: item.id, language: map.language) }
                PointCommunity(point: point).id(point.id)
            }.font(.body).foregroundStyle(.primary)
        }
    }
}

private struct DetailStatistics: View {
    @Environment(MapState.self) private var map
    let scopes: [[Catalog.Point]]
    private let labels = ["world", "main", "sub"]
    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            ForEach(0..<3) { index in
                let points = scopes[index]
                let count = points.filter { map.collected.contains($0.id) }.count
                VStack(alignment: .leading, spacing: 6) {
                    Text(map.ui("detail.stat." + labels[index])).font(.caption).foregroundStyle(.secondary)
                    Text("\(count) / \(points.count)").font(.subheadline.weight(.semibold).monospacedDigit())
                    ProgressView(value: Double(count), total: Double(max(1, points.count)))
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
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
                    .accessibilityLabel("Karma: \(karma)")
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

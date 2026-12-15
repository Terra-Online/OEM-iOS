import SwiftUI
import UIKit

enum SearchMetrics {
    static let rowHeight: CGFloat = 44
    static let barInset: CGFloat = 8
    static let collapsedHeight: CGFloat = 66
}

extension EnvironmentValues {
    @Entry var drawerContentVisible = true
    @Entry var drawerScroll: DrawerScrollCoordinator? = nil
}

/// A fixed map page with a draggable header and an independently scrolling body.
struct MobileDrawer: View {
    let bottomInset: CGFloat
    let viewportHeight: CGFloat
    @Environment(MapState.self) private var map
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var searching = false
    @State private var searchOrigin: Int?
    private var hasDetail: Bool { map.detail != nil }
    private var hasQuery: Bool { !map.searchTerm.isEmpty }
    private var snap: Int {
        get { map.drawerSnap }
        nonmutating set { map.drawerSnap = newValue }
    }

    private func cancelSearch() {
        searching = false
        map.query = ""
        if let searchOrigin { withAnimation(settling) { snap = min(snap, searchOrigin) } }
        searchOrigin = nil
    }

    @ViewBuilder private var content: some View {
        if let point = map.detail {
            PointDetail().id(point.id)
        } else if hasQuery {
            PointSearchResults(inDrawer: true)
        } else {
            RegionProgressOverview()
        }
    }

    @State private var drawerScroll = DrawerScrollCoordinator()
    private enum DragOwner { case header, body }
    private struct Drag {
        let owner: DragOwner
        let start: CGFloat
        let height: CGFloat
    }
    @State private var drag: Drag?
    @GestureState private var headerDragging = false
    private var settling: Animation? { reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.86) }

    var body: some View {
        GeometryReader { geometry in
            // The map pager stays full-screen. Only the drawer moves above its own keyboard.
            let keyboardOverlap = drawerScroll.keyboardOverlap
            let collapsed = hasDetail ? 68.0 : SearchMetrics.collapsedHeight
            let maximumHeight = max(collapsed, geometry.size.height - keyboardOverlap)
            let heights = [collapsed,
                           min(maximumHeight, max(100, (viewportHeight - 16) * 0.44)),
                           maximumHeight]
            let index = min(max(snap, 0), 2)
            let height = min(max(drag?.height ?? heights[index], heights[0]), heights[2])
            let opening = min(1, max(0, (height - heights[0]) / max(1, heights[1] - heights[0])))
            let expanding = heights[1] == heights[2] && index == 2 ? 1 :
                min(1, max(0, (height - heights[1]) / max(1, heights[2] - heights[1])))
            // The middle detent remains a floating card; only the transition to
            // the top detent joins its lower edge to the screen.
            let sideInset = (28 - 20 * opening) * (1 - expanding)
            let headerScale = 1 - 2 * sideInset / max(geometry.size.width, 1)
            let collapsedInset = min(bottomInset + 8, 28)
            let lowerInset = (collapsedInset + (8 - collapsedInset) * opening) * (1 - expanding)
            let shape = UnevenRoundedRectangle(topLeadingRadius: 34,
                                              bottomLeadingRadius: (34 + 16 * opening) * (1 - expanding),
                                              bottomTrailingRadius: (34 + 16 * opening) * (1 - expanding),
                                              topTrailingRadius: 34)
            let update: (DragOwner, UIGestureRecognizer.State, CGFloat, CGFloat) -> Void = { owner, phase, distance, projection in
                guard drag == nil || drag?.owner == owner else { return }
                switch phase {
                case .began, .changed:
                    let start = drag?.start ?? height
                    drag = Drag(owner: owner, start: start, height: min(max(start - distance, heights[0]), heights[2]))
                case .ended:
                    guard let active = drag else { return }
                    // Headers predict total translation. The scroll view has already
                    // consumed any overflow and reports only its residual velocity.
                    let target = owner == .header ? active.start - projection : active.height - projection * 0.18
                    let destination = heights.indices.min(by: { abs(heights[$0] - target) < abs(heights[$1] - target) }) ?? index
                    withAnimation(settling) {
                        snap = destination
                        drag = nil
                    }
                case .cancelled, .failed:
                    withAnimation(settling) { drag = nil }
                default: break
                }
            }
            let headerDrag = DragGesture(minimumDistance: 8, coordinateSpace: .global)
                .updating($headerDragging) { _, active, _ in active = true }
                .onChanged { value in
                    guard drag?.owner == .header || abs(value.translation.height) > abs(value.translation.width) else { return }
                    update(.header, .changed, value.translation.height, 0)
                }
                .onEnded { value in
                    update(.header, .ended, value.translation.height, value.predictedEndTranslation.height)
                }
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                ScrollViewReader { proxy in
                    let request = DetailScrollTarget(map: map)
                    let scroll = ScrollView {
                        VStack(spacing: 0) {
                            Color.clear.frame(height: 0).id("bottom-content-top")
                                .background(DrawerScrollPan(detent: index, expansionTravel: max(0, heights[2] - height)) { phase, distance, velocity in
                                    update(.body, phase, distance, velocity)
                                })
                            content.padding(.horizontal, 16).padding(.top, 4).padding(.bottom, 24)
                                .environment(\.drawerContentVisible, index > 0 || opening > 0)
                                .opacity(Double(opening))
                                .allowsHitTesting(index > 0)
                                .accessibilityHidden(index == 0)
                        }
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .scrollDisabled(index == 0)
                    let bar = VStack(spacing: 0) {
                        Button {
                            withAnimation(settling) { snap = index == 0 ? 1 : 0 }
                        } label: {
                            Capsule().fill(.secondary.opacity(0.48))
                                .frame(width: 60 * headerScale, height: 4 * headerScale)
                                .frame(maxWidth: .infinity).frame(height: 16 * headerScale).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(map.ui("app.map.panel"))
                        .accessibilityValue(map.ui(["app.map.collapsed", "app.map.half", "app.map.full"][index]))
                        if hasDetail {
                            PointDetailHeader(compact: index == 0)
                                .padding(.horizontal, 16)
                                .padding(.bottom, 10 - 4 * opening)
                        } else {
                            // Lay out UIKit at its natural size. The row shrinks with the
                            // floating sheet, without compressing text or the clear button.
                            SearchRow(searching: $searching, cancel: cancelSearch)
                                .frame(width: max(0, geometry.size.width - 32))
                                .scaleEffect(headerScale)
                                .frame(width: max(0, geometry.size.width - 2 * sideInset),
                                       height: SearchMetrics.rowHeight * headerScale)
                                .padding(.bottom, 14 - 8 * opening)
                        }
                    }
                    .contentShape(Rectangle())
                    let draggableBar = Group {
                        // Fail horizontal input before it can take the pager's pan.
                        if #available(iOS 18.0, *) {
                            bar.gesture(DrawerHeaderPan { update(.header, $0, $1, $2) })
                        } else {
                            bar.simultaneousGesture(headerDrag)
                        }
                    }
                    let sheet = Group {
                        if hasDetail {
                            VStack(spacing: 0) {
                                draggableBar
                                scroll.clipped().softScrollEdges(edges: .bottom)
                            }
                        } else {
                            scroll.scrollClipDisabled()
                                .scrollBar(edge: .top) { draggableBar }
                                .softScrollEdges()
                        }
                    }
                    .frame(height: height, alignment: .top)
                    .frame(maxWidth: .infinity)
                    .background {
                        if !reduceTransparency {
                            Color(uiColor: .systemBackground).opacity(0.68 * opening)
                            Color(uiColor: .systemGroupedBackground).opacity(expanding)
                        }
                    }
                    .modifier(PointDetailSurface(shape: shape, opaque: reduceTransparency))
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
                    .modifier(PointDetailScroll(request: request, proxy: proxy, coordinator: drawerScroll))
                    .onChange(of: map.detailNavigationRevision) {
                        if request == nil { proxy.scrollTo("bottom-content-top", anchor: .top) }
                    }
                    .onChange(of: map.searchTerm) {
                        guard !hasDetail else { return }
                        if !hasQuery && !searching { searchOrigin = nil }
                        if hasQuery && snap == 0 { withAnimation(settling) { snap = 1 } }
                        proxy.scrollTo("bottom-content-top", anchor: .top)
                    }
                }
            }
            .padding(.bottom, keyboardOverlap)
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
            .onChange(of: headerDragging) { _, active in
                if !active && drag?.owner == .header {
                    // A cancelled SwiftUI drag resets its gesture state without onEnded.
                    withAnimation(settling) { drag = nil }
                }
            }
            .onChange(of: snap) { _, value in
                if value == 0 {
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    searching = false
                }
            }
            .onChange(of: searching) { _, focused in
                guard focused else {
                    if !hasQuery { searchOrigin = nil }
                    return
                }
                if searchOrigin == nil { searchOrigin = snap }
                withAnimation(settling) { snap = 2 }
            }
            .onChange(of: hasDetail) { _, presented in
                revealContent(at: presented || hasQuery ? 1 : 0)
            }
            .onChange(of: map.detailNavigationRevision) {
                searching = false
                revealContent(at: 1)
            }
            .onAppear {
                revealContent(at: snap == 0 && (hasDetail || hasQuery) ? 1 : snap, animated: false)
            }
        }
    }

    private func revealContent(at detent: Int, animated: Bool = true) {
        #if DEBUG
        let target = LaunchOptions.drawerSnap ?? detent
        #else
        let target = detent
        #endif
        withAnimation(animated ? settling : nil) { snap = min(max(target, 0), 2) }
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
                if !map.searchTerm.isEmpty { PointSearchResults() }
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
    var drawerAccent: UIColor?
    @Environment(\.drawerScroll) private var drawerScroll

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UISearchBar {
        let view = UISearchBar()
        view.searchBarStyle = .minimal
        view.returnKeyType = .search
        view.autocorrectionType = .no
        view.delegate = context.coordinator
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        if drawerAccent == nil, let image = OEMResources.image("Rendered/search.png") {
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

        if let drawerAccent { view.tintColor = drawerAccent }
        if view.placeholder != placeholder { view.placeholder = placeholder }
        view.semanticContentAttribute = context.environment.layoutDirection == .rightToLeft ? .forceRightToLeft : .forceLeftToRight
        if !searching.wrappedValue, view.searchTextField.isFirstResponder {
            // Resigning synchronously asks SwiftUI to rebuild the responder graph mid-update.
            DispatchQueue.main.async { [weak view, weak coordinator] in
                guard let view, let coordinator, view.delegate === coordinator,
                      !coordinator.parent.searching.wrappedValue else { return }
                view.searchTextField.resignFirstResponder()
            }
        }
        // Avoid replacing UIKit's text during composition or echoing each keystroke
        // back into the field, which would reset the selection.
        if view.searchTextField.markedTextRange == nil, view.text != text {
            view.text = text
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UISearchBar, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        return CGSize(width: width, height: proposal.height ?? 44)
    }

    static func dismantleUIView(_ view: UISearchBar, coordinator: Coordinator) {
        coordinator.parent.drawerScroll?.endEditing(view.searchTextField)
        view.delegate = nil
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
            parent.drawerScroll?.beginEditing(searchBar.searchTextField)
            guard !updating, !parent.searching.wrappedValue else { return }
            parent.searching.wrappedValue = true
        }

        func searchBarTextDidEndEditing(_ searchBar: UISearchBar) {
            parent.drawerScroll?.endEditing(searchBar.searchTextField)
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
    @Environment(AccountState.self) private var account
    @Environment(\.colorScheme) private var scheme
    @Binding var searching: Bool
    var height: CGFloat = SearchMetrics.rowHeight
    var cancel: (() -> Void)?

    var body: some View {
        @Bindable var map = map
        let active = searching || !map.searchTerm.isEmpty
        HStack(spacing: active ? 11 : 8) {
            SearchField(text: $map.query, placeholder: map.ui("search.placeholder"), searching: $searching,
                        drawerAccent: cancel == nil ? nil : UIColor(OEMPalette.interactiveAccent(in: scheme)))
                .frame(maxWidth: .infinity)
                .padding(.horizontal, -SearchMetrics.barInset)
            if let cancel {
                Button {
                    if active { cancel() } else { map.panel = .account }
                } label: {
                    Group {
                        if active {
                            Image(systemName: "xmark").font(.system(size: 20, weight: .medium))
                        } else if let index = account.user?.avatar,
                                  let image = OEMResources.image("Source/images/avatar/avt_\(index).webp") {
                            Image(uiImage: image).resizable().scaledToFill().frame(width: 36, height: 36)
                                .clipShape(Circle())
                        } else {
                            Image(systemName: "person.crop.circle").font(.system(size: 32)).foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
                    .oemGlass(in: Circle(), interactive: true)
                }
                .accessibilityLabel(map.ui(active ? "language.cancel" : account.user == nil ? "headbar.auth" : "userHub.title"))
            } else if searching {
                Button(map.ui("language.cancel")) { searching = false; map.query = "" }
                    .font(.system(size: 14))
            }
        }
        .frame(height: height)
        .buttonStyle(.plain)
    }
}

struct SidebarContent: View {
    var columns = 2
    var mobile = true
    var query: String?
    @Environment(MapState.self) private var map
    @Environment(\.sidebarActivity) private var activity
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expandedName: String?
    @State private var statistics = Statistics()
    @State private var liveOrder: [String]?
    @State private var draggingID: String?
    @State private var startSlotMinY: CGFloat = 0
    @State private var desiredTopY: CGFloat = 0
    @State private var slotFrames: [String: CGRect] = [:]
    @State private var dragListOriginY: CGFloat = 0
    @State private var dragSlotHeights: [String: CGFloat] = [:]
    @State private var settling = false
    @State private var menuCategory: Catalog.Category?
    @State private var menuPrefersAbove = false
    @State private var dragResetToken = 0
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

    private func updateStatistics(_ input: ProgressInput) {
        guard let index = map.regionPointIndex[input.region] else { statistics = Statistics(); return }
        var result = Statistics(counts: index.typeTotals, ids: index.ids)
        index.forEachCollected(in: input.collected) { result.collected[$0.type, default: 0] += 1 }
        statistics = result
    }

    var body: some View {
        let input = activity?.visible == false ? nil : ProgressInput(region: map.region, collected: map.collected)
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
                        .mapValues { $0.intersection(input?.collected ?? []).count }
                    CategoryPanel(category: Catalog.Category(id: "version-new", title: map.ui("sidebar.newlyAdded")), items: newItems,
                                  counts: addedIDs.mapValues(\.count), searching: !query.isEmpty,
                                  columns: columns, usesBinders: false, mobile: mobile, expandedName: $expandedName,
                                  collectedCounts: collectedCounts, onToggle: dismissMenu)
                }
            }
            let displayedIDs = displayed.map(\.id)
            ForEach(Array(displayed.enumerated()), id: \.element.id) { index, category in
                CategoryPanel(category: category, items: members[category.id] ?? [], counts: counts,
                              searching: !query.isEmpty, columns: columns, usesBinders: mobile || columns >= 3,
                              mobile: mobile, expandedName: $expandedName, collectedCounts: statistics.collected,
                              lifted: draggingID == category.id, resetToken: dragResetToken,
                              reorderPosition: (index: index, count: displayed.count),
                              onAccessibleMove: { step in moveCategoryAccessible(category.id, step: step, displayedIDs: displayedIDs) },
                              onToggle: dismissMenu) { event in
                    switch event {
                    case .began:
                        dismissMenu()
                        beginDrag(category.id, visible: visible)
                    case let .changed(delta, moving):
                        if moving { dismissMenu() }
                        updateDrag(category.id, delta: delta, moving: moving, visible: visible)
                    case .ended:
                        dismissMenu()
                        endDrag(category.id, visible: visible)
                    case let .menu(prefersAbove):
                        guard draggingID == category.id else { return }
                        menuPrefersAbove = prefersAbove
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
                LiftedCategory(category: category, items: members[draggingID] ?? [], counts: counts,
                               collectedCounts: statistics.collected,
                               showsItems: (map.categoryExpansion[draggingID] ?? false) || !query.isEmpty,
                               columns: columns, usesBinders: mobile || columns >= 3, mobile: mobile,
                               slotHeight: slotHeight(draggingID), settling: settling)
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
                let belowHeader = anchorTop + CategoryLabel.height + 8
                let aboveHeader = max(0, anchorTop - CategoryActionMenu.height - 8)
                let menuTop = (menuPrefersAbove || belowHeader + CategoryActionMenu.height > stackHeight)
                    ? aboveHeader
                    : belowHeader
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
            if let value { updateStatistics(value) }
        }
        .onChange(of: query) { _, _ in resetInteraction() }
        .onChange(of: map.region) { _, _ in resetInteraction() }
        .onChange(of: map.language) { _, _ in resetInteraction() }
    }

    private func resetInteraction() {
        if draggingID != nil {
            dragResetToken &+= 1
            restoreCard()
        }
        expandedName = nil
        dismissMenu()
    }

    private func moveCategoryAccessible(_ id: String, step: Int, displayedIDs: [String]) {
        guard draggingID == nil, let current = displayedIDs.firstIndex(of: id) else { return }
        let targetIndex = current + step
        guard displayedIDs.indices.contains(targetIndex) else { return }
        dismissMenu()
        withAnimation(reorderAnimation) {
            map.moveCategory(id, to: displayedIDs[targetIndex])
        }
    }

    private func dismissMenu() {
        guard menuCategory != nil else { return }
        menuPrefersAbove = false
        withAnimation(menuAnimation) { menuCategory = nil }
    }

    private func beginDrag(_ id: String, visible: Set<String>) {
        guard draggingID == nil, let frame = slotFrames[id] else { return }
        // The stack's coordinate space stays fixed as its scroll view moves.
        dragListOriginY = visible.compactMap { slotFrames[$0]?.minY }.min() ?? frame.minY
        dragSlotHeights = Dictionary(uniqueKeysWithValues: visible.map {
            ($0, slotFrames[$0]?.height ?? CategoryLabel.height)
        })
        liveOrder = map.orderedCategories.map(\.id)
        draggingID = id
        startSlotMinY = frame.minY
        desiredTopY = frame.minY
    }

    // Calculate the destination slots from measured heights. Geometry callbacks
    // can arrive after a swap, so their old positions cannot decide the next one.
    private func slotTops(_ ids: [String]) -> [String: CGFloat] {
        var top = dragListOriginY
        var tops: [String: CGFloat] = [:]
        for id in ids {
            tops[id] = top
            top += slotHeight(id) + spacing
        }
        return tops
    }

    private func slotHeight(_ id: String) -> CGFloat {
        dragSlotHeights[id] ?? slotFrames[id]?.height ?? CategoryLabel.height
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
            guard let previousTop = tops[previous], center < previousTop + CategoryLabel.height / 2 - 4 else { break }
            destination -= 1
        }
        if destination == index {
            while destination + 1 < ids.count {
                let next = ids[destination + 1]
                guard let nextTop = tops[next], center > nextTop + CategoryLabel.height / 2 + 4 else { break }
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
            guard draggingID == id, settling else { return }
            withAnimation(reorderAnimation) { restoreCard() }
        }
    }

    private func restoreCard() {
        draggingID = nil
        liveOrder = nil
        settling = false
        dragListOriginY = 0
        dragSlotHeights = [:]
    }
}

private struct CategoryPanel: View {
    @Environment(MapState.self) private var map
    let category: Catalog.Category
    let items: [Catalog.Item]
    let counts: [String: Int]
    let searching: Bool
    let columns: Int
    let usesBinders: Bool
    let mobile: Bool
    @Binding var expandedName: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let collectedCounts: [String: Int]
    var lifted = false
    var resetToken = 0
    var reorderPosition: (index: Int, count: Int)?
    var onAccessibleMove: ((Int) -> Void)?
    let onToggle: () -> Void
    var reorder: ((CategoryHeaderTouch.Event) -> Void)?
    private var expanded: Bool { map.categoryExpansion[category.id] ?? false }
    private var showsItems: Bool { expanded || searching }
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
                    .overlay { CategoryHeaderTouch(toggle: toggle, resetToken: resetToken, reorder: reorder).accessibilityHidden(true) }
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityIdentifier("category.header.\(category.id)")
                    .accessibilityValue(reorderPosition.map { "\($0.index + 1)/\($0.count)" } ?? "")
                    .accessibilityAction { toggle() }
                    .accessibilityAdjustableAction { direction in
                        switch direction {
                        case .increment: onAccessibleMove?(-1)
                        case .decrement: onAccessibleMove?(1)
                        @unknown default: break
                        }
                    }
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
                CategoryBody(categoryID: category.id, items: items, counts: counts, collectedCounts: collectedCounts,
                             columns: columns, usesBinders: usesBinders, mobile: mobile, expandedName: $expandedName)
                    .opacity(lifted ? 0 : 1)
                    .animation(nil, value: lifted)
                    .allowsHitTesting(!lifted)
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

private struct CategoryBody: View {
    @Environment(MapState.self) private var map
    let categoryID: String
    let items: [Catalog.Item]
    let counts: [String: Int]
    let collectedCounts: [String: Int]
    let columns: Int
    let usesBinders: Bool
    let mobile: Bool
    @Binding var expandedName: String?

    var body: some View {
        let compact = mobile && columns >= 3
        let scope = "category:\(categoryID)"
        let groups = map.catalog.groups.filter { usesBinders && $0.category == categoryID && $0.items.contains(where: { id in items.contains(where: { $0.id == id }) }) }
        let grouped = Set(groups.flatMap(\.items))
        // Leave the content unclipped so expanded names can overflow their grid slots.
        VStack(spacing: 0) {
            ForEach(groups) { group in
                BinderPanel(group: group, items: items.filter { group.items.contains($0.id) }, counts: counts,
                            collectedCounts: collectedCounts, mobile: mobile, columns: columns, expandedName: $expandedName)
                    .padding(.horizontal, compact ? 8 : 12).padding(.bottom, 10)
            }
            SelectorGrid(items: items.filter { !grouped.contains($0.id) }, counts: counts,
                         collectedCounts: collectedCounts, scope: scope, columns: columns, compact: compact,
                         spacing: compact ? 8 : 12, expandedName: $expandedName)
                .zIndex(expandedName?.hasPrefix(scope + "/") == true ? 1 : 0)
                .padding(.horizontal, compact ? 8 : 12).padding(.bottom, 12)
        }
    }
}

private struct CategoryActionMenu: View {
    @Environment(MapState.self) private var map
    @Environment(\.colorScheme) private var scheme
    let select: (Bool) -> Void
    private static let rowHeight: CGFloat = 44
    private static let dividerHeight: CGFloat = 1
    static var height: CGFloat { rowHeight * 2 + dividerHeight }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        let surface = scheme == .dark ? OEMPalette.ink : OEMPalette.paper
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
        .background(surface.opacity(0.76), in: shape)
        .oemGlass(in: shape)
        .overlay {
            shape.strokeBorder(.white.opacity(scheme == .dark ? 0.18 : 0.65))
                .allowsHitTesting(false)
        }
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
    let items: [Catalog.Item]
    let counts: [String: Int]
    let collectedCounts: [String: Int]
    let showsItems: Bool
    let columns: Int
    let usesBinders: Bool
    let mobile: Bool
    let slotHeight: CGFloat
    let settling: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var raised = false

    var body: some View {
        let elevated = raised && !settling
        VStack(spacing: 0) {
            CategoryLabel(category: category, showsItems: showsItems)
            if showsItems {
                CategoryBody(categoryID: category.id, items: items, counts: counts, collectedCounts: collectedCounts,
                             columns: columns, usesBinders: usesBinders, mobile: mobile, expandedName: .constant(nil))
            }
        }
        .frame(minHeight: slotHeight, alignment: .top)
        .foregroundStyle(OEMPalette.text)
        .background { CategoryCardBackground(isNew: false, lifted: elevated) }
        .scaleEffect(elevated ? 1.02 : 1, anchor: .top)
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
    let compact: Bool
    let expansionID: String
    @Binding var expandedName: String?
    let onExpandedHeight: (CGFloat) -> Void
    @State private var hovered = false
    @State private var nameWidth: CGFloat = 0
    @State private var naturalWidth: CGFloat = 0
    private var truncated: Bool { nameWidth > 0 && naturalWidth > nameWidth + 0.5 }
    private var expanded: Bool { truncated && expandedName == expansionID }
    private var name: Text {
        Text(OEMType.text(map.title(item), size: 12, emphasis: true, locale: map.language)).tracking(-0.2)
    }

    var body: some View {
        let selected = map.selected.contains(item.id)
        let displayedCompleted = item.isCollectible ? collectedCount : count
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
        case began, changed(CGFloat, moving: Bool), ended, menu(prefersAbove: Bool), menuReleased
    }

    let toggle: () -> Void
    let resetToken: Int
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
        context.coordinator.syncResetToken(resetToken)
    }

    static func dismantleUIView(_ view: UIView, coordinator: Coordinator) {
        coordinator.dismantle()
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: CategoryHeaderTouch
        private var lastResetToken: Int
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

        init(_ parent: CategoryHeaderTouch) {
            self.parent = parent
            self.lastResetToken = parent.resetToken
        }

        func syncResetToken(_ token: Int) {
            guard token != lastResetToken else { return }
            lastResetToken = token
            guard displayLink != nil else { return }
            stop()
            if let press, press.state == .began || press.state == .changed {
                press.isEnabled = false
                press.isEnabled = true
            }
        }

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
            var prefersAbove = false
            if let scroll, let view = press?.view {
                let header = view.convert(view.bounds, to: scroll)
                let inset = scroll.adjustedContentInset
                let visibleBottom = scroll.bounds.maxY - inset.bottom
                let visibleTop = scroll.bounds.minY + inset.top
                let spaceBelow = visibleBottom - header.maxY
                let spaceAbove = header.minY - visibleTop
                let needed = CategoryActionMenu.height + 16
                prefersAbove = spaceBelow < needed && spaceAbove > spaceBelow
            }
            UISelectionFeedbackGenerator().selectionChanged()
            parent.reorder(.menu(prefersAbove: prefersAbove))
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

struct DetailScrollTarget: Hashable {
    let pointID: String
    let revision: Int
    let kind: String
    let targetID: String
    let snapshotID: String?
    var readyID: String?

    @MainActor init?(map: MapState) {
        guard let navigation = map.navigationTarget, navigation.pointID == map.detail?.id,
              let target = navigation.content else { return nil }
        pointID = navigation.pointID
        revision = map.detailNavigationRevision
        kind = target.kind.rawValue
        targetID = target.id
        snapshotID = target.snapshotID
    }

    func request(ready: Self?) -> Self {
        guard var ready else { return self }
        let id = ready.readyID
        ready.readyID = nil
        guard ready == self, id == targetID else { return self }
        var request = self
        request.readyID = id
        return request
    }

    var section: String { kind == ContentTarget.Kind.comment.rawValue ? "point-comments" : "point-images" }
}

struct BottomScrollTarget: PreferenceKey {
    static let defaultValue: DetailScrollTarget? = nil
    static func reduce(value: inout DetailScrollTarget?, nextValue: () -> DetailScrollTarget?) {
        value = nextValue() ?? value
    }
}

enum PointCommentScrollAnchor {
    case editor
}

@MainActor @Observable
final class DrawerScrollCoordinator: NSObject {
    struct Target: Hashable {
        let detail: DetailScrollTarget
        let sessionID: UUID
    }

    @ObservationIgnored var proxy: ScrollViewProxy?
    @ObservationIgnored private(set) var overriddenTarget: Target?
    @ObservationIgnored private weak var input: UIView?
    @ObservationIgnored private var revealAfterResize: (() -> Void)?
    @ObservationIgnored private var pendingReveal = false
    private(set) var keyboardOverlap: CGFloat = 0

    func reveal(override target: DetailScrollTarget?, sessionID: UUID) {
        guard let proxy else { return }
        overriddenTarget = target.map { Target(detail: $0, sessionID: sessionID) }
        proxy.scrollTo(PointCommentScrollAnchor.editor, anchor: .center)
    }

    func beginEditing(_ view: UIView, reveal: (() -> Void)? = nil) {
        if input == nil {
            let center = NotificationCenter.default
            for name in [UIResponder.keyboardWillShowNotification, UIResponder.keyboardWillChangeFrameNotification,
                         UIResponder.keyboardWillHideNotification] {
                center.addObserver(self, selector: #selector(keyboardWillChange), name: name, object: nil)
            }
            for name in [UIResponder.keyboardDidShowNotification, UIResponder.keyboardDidChangeFrameNotification] {
                center.addObserver(self, selector: #selector(keyboardDidChange), name: name, object: nil)
            }
        }
        input = view
        revealAfterResize = reveal
        pendingReveal = reveal != nil
    }

    func endEditing(_ view: UIView) {
        guard input === view else { return }
        NotificationCenter.default.removeObserver(self)
        input = nil
        revealAfterResize = nil
        pendingReveal = false
        // UIKit may end editing during a SwiftUI update or hand focus to another input.
        DispatchQueue.main.async { [weak self] in
            guard let self, input == nil else { return }
            withAnimation(OEMMotion.standard) { self.keyboardOverlap = 0 }
        }
    }

    @objc private func keyboardWillChange(_ notification: Notification) {
        guard let input, let window = input.window else { return }
        if let screen = notification.object as? UIScreen, screen !== window.screen { return }
        var overlap: CGFloat = 0
        if notification.name != UIResponder.keyboardWillHideNotification {
            guard input.isFirstResponder,
                  let value = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue else { return }
            let frame = window.convert(value.cgRectValue, from: window.screen.coordinateSpace)
            let intersection = window.bounds.intersection(frame)
            if !intersection.isEmpty, intersection.maxY >= window.bounds.maxY - 1 { overlap = intersection.height }
        }
        guard overlap != keyboardOverlap else { return }
        pendingReveal = overlap > keyboardOverlap && revealAfterResize != nil
        let duration = notification.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? TimeInterval ?? 0
        withAnimation(duration > 0 ? .easeInOut(duration: duration) : nil) { keyboardOverlap = overlap }
    }

    @objc private func keyboardDidChange() {
        guard pendingReveal else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, pendingReveal, input?.isFirstResponder == true else { return }
            pendingReveal = false
            revealAfterResize?()
        }
    }

    func reset() {
        if let input { endEditing(input) }
        proxy = nil
        overriddenTarget = nil
        keyboardOverlap = 0
    }
}

private struct PointDetailScroll: ViewModifier {
    let request: DetailScrollTarget?
    let proxy: ScrollViewProxy
    let coordinator: DrawerScrollCoordinator
    @Environment(AccountState.self) private var account
    @State private var ready: DetailScrollTarget?
    @State private var scrolledSection: DrawerScrollCoordinator.Target?
    @State private var scrolledTarget: DrawerScrollCoordinator.Target?

    func body(content: Content) -> some View {
        let sessionID = account.sessionID
        let taskTarget = request.map { DrawerScrollCoordinator.Target(detail: $0.request(ready: ready), sessionID: sessionID) }
        content
            .environment(\.drawerScroll, coordinator)
            .onAppear { coordinator.proxy = proxy }
            .onDisappear { coordinator.reset() }
            .onPreferenceChange(BottomScrollTarget.self) { ready = $0 }
            .task(id: taskTarget) {
                guard let request else {
                    scrolledSection = nil
                    scrolledTarget = nil
                    return
                }
                let section = DrawerScrollCoordinator.Target(detail: request, sessionID: sessionID)
                await Task.yield()
                guard !Task.isCancelled, account.sessionID == sessionID,
                      coordinator.overriddenTarget != section else { return }
                if request.kind == ContentTarget.Kind.image.rawValue, scrolledSection != section {
                    proxy.scrollTo(request.section, anchor: .top)
                    scrolledSection = section
                    await Task.yield()
                    guard !Task.isCancelled, account.sessionID == sessionID,
                          coordinator.overriddenTarget != section else { return }
                }
                let resolved = request.request(ready: ready)
                let target = DrawerScrollCoordinator.Target(detail: resolved, sessionID: sessionID)
                guard let id = resolved.readyID else {
                    scrolledTarget = nil
                    return
                }
                guard scrolledTarget != target else { return }
                if request.kind == ContentTarget.Kind.comment.rawValue {
                    proxy.scrollTo(id, anchor: .center)
                } else {
                    proxy.scrollTo(request.section, anchor: .top)
                }
                scrolledTarget = target
            }
    }
}

private struct PointDetailSurface<S: Shape>: ViewModifier {
    let shape: S
    let opaque: Bool

    func body(content: Content) -> some View {
        content.background {
            if opaque {
                shape.fill(Color(uiColor: .systemBackground))
            } else {
                Color.clear.oemGlass(in: shape)
            }
        }
    }
}

struct FloatingPointDetail: View {
    let width: CGFloat
    let maximumHeight: CGFloat
    @Environment(MapState.self) private var map
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var drawerScroll = DrawerScrollCoordinator()

    var body: some View {
        if let point = map.detail {
            let shape = RoundedRectangle(cornerRadius: 28, style: .continuous)
            let request = DetailScrollTarget(map: map)
            ScrollViewReader { proxy in
                VStack(spacing: 0) {
                    PointDetailHeader(compact: false)
                        .padding(.horizontal, 16)
                        .padding(.top, 16)
                        .padding(.bottom, 12)
                    ScrollView {
                        PointDetail().id(point.id)
                            .padding(.horizontal, 16)
                            .padding(.bottom, 24)
                    }
                    .clipped()
                    .scrollDismissesKeyboard(.interactively)
                    .softScrollEdges(edges: .bottom)
                }
                .frame(width: width)
                .frame(maxHeight: maximumHeight)
                .modifier(PointDetailSurface(shape: shape, opaque: reduceTransparency))
                .clipShape(shape)
                .contentShape(shape)
                .modifier(PointDetailScroll(request: request, proxy: proxy, coordinator: drawerScroll))
            }
            .id(point.id)
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(key: LayerRailBounds.self, value: [proxy.frame(in: .global)])
                }
            }
        }
    }
}

struct PointDetailDivider: View {
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        Rectangle()
            .fill(Color(uiColor: contrast == .increased ? .opaqueSeparator : .separator))
            .frame(height: 1 / displayScale)
            .accessibilityHidden(true)
    }
}

struct PointDetailToggleStyle: ToggleStyle {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    func makeBody(configuration: Configuration) -> some View {
        let accent = OEMPalette.interactiveAccent(in: scheme)
        let secondary: Color = contrast == .increased ? .primary : .secondary
        return Button { configuration.isOn.toggle() } label: {
            HStack(spacing: 5) {
                Image(systemName: configuration.isOn ? "checkmark.circle.fill" : "circle")
                    .accessibilityHidden(true)
                configuration.label
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(configuration.isOn ? accent : secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(minHeight: 34)
            .background(configuration.isOn ? accent.opacity(0.12) : Color.primary.opacity(0.06), in: Capsule())
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.switch)
        }
    }
}

/// Use the actual two-line layout as the height budget, including Dynamic Type
/// and localized line breaks. Only names that exceed it need an animated view.
struct PlaceName: View {
    let text: Text
    var scrollingText: Text? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if reduceMotion {
            text.fixedSize(horizontal: false, vertical: true)
        } else {
            let wrapped = text.lineLimit(nil).fixedSize(horizontal: false, vertical: true)
            text.lineLimit(2, reservesSpace: scrollingText != nil)
                .fixedSize(horizontal: false, vertical: true)
                .hidden()
                .overlay {
                    ViewThatFits(in: .vertical) {
                        // Give centered titles a more even break before using the full width.
                        if scrollingText != nil { wrapped.padding(.horizontal, 28) }
                        wrapped
                        ScrollingName(text: scrollingText ?? text)
                            // VoiceOver tracks the stationary slot, not the moving glyphs.
                            .contentShape(.accessibility, Rectangle())
                            .accessibilityRepresentation { text.lineLimit(2) }
                    }
                }
        }
    }
}

private struct ScrollingName: View {
    let text: Text
    @Environment(MapState.self) private var map
    @Environment(\.drawerContentVisible) private var visible
    @Environment(\.scenePhase) private var phase
    @State private var lineWidth: CGFloat = 0

    var body: some View {
        // The place-name catalog can use a different language from the interface.
        // SwiftUI already mirrors the leading alignment and offset together.
        let language = Locale.Language(identifier: map.messages.contentLanguage)
        GeometryReader { bounds in
            let width = bounds.size.width
            let fade = min(0.15, 16 / max(1, width))
            let distance = lineWidth - width
            // Reserve the fade at both ends so the first and last glyph rest on opaque pixels.
            let name = text.lineLimit(1).fixedSize().padding(.horizontal, width * fade)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { lineWidth = $0 }
            Group {
                if visible && phase == .active && distance > 0 {
                    name.phaseAnimator([false, true]) { label, atEnd in
                        label.offset(x: atEnd ? -distance : 0)
                    } animation: { _ in
                        .timingCurve(0.12, 0, 0.88, 1, duration: distance / 34).delay(1.5)
                    }
                } else {
                    name
                }
            }
            .frame(width: width, height: bounds.size.height, alignment: .leading)
            .mask(LinearGradient(stops: [
                .init(color: .clear, location: 0),
                .init(color: .black, location: fade),
                .init(color: .black, location: 1 - fade),
                .init(color: .clear, location: 1)
            ], startPoint: .leading, endPoint: .trailing))
        }
        .environment(\.layoutDirection, language.characterDirection == .rightToLeft ? .rightToLeft : .leftToRight)
        .allowsHitTesting(false)
    }
}

private struct PointDetailTitle: View {
    let name: String
    var compact = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .title2) private var singleSize: CGFloat = 21

    var body: some View {
        let title = Text(verbatim: name)
        let single = title.font(compact ? .headline : .system(size: singleSize, weight: .bold))
        let wrapped = title.font(compact ? .footnote.weight(.semibold) : .headline)
        Group {
            if typeSize.isAccessibilitySize {
                wrapped.fixedSize(horizontal: false, vertical: true)
            } else {
                ViewThatFits(in: .horizontal) {
                    single.lineLimit(1).fixedSize()
                    PlaceName(text: wrapped, scrollingText: single)
                }
                .id(name)
            }
        }
        .multilineTextAlignment(.center)
        .lineLimit(compact ? 2 : nil)
        .accessibilityAddTraits(.isHeader)
        .frame(maxWidth: .infinity)
    }
}

struct PointDetailHeader: View {
    var compact = false
    @Environment(MapState.self) private var map
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    var body: some View {
        if let point = map.detail, let item = map.itemsByID[point.type] {
            HStack(spacing: 8) {
                ShareLink(item: point.shareURL) { icon("square.and.arrow.up") }
                    .accessibilityLabel(map.ui("contextMenu.sharePoint"))
                if !compact && typeSize.isAccessibilitySize {
                    Spacer(minLength: 0)
                } else {
                    PointDetailTitle(name: map.title(item), compact: compact)
                        .dynamicTypeSize(compact ? min(typeSize, .large) : typeSize)
                        .frame(height: compact ? 44 : nil)
                }
                Button { map.detail = nil } label: { icon("xmark") }
                    .accessibilityLabel(map.ui("common.close"))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
        }
    }

    private func icon(_ symbol: String) -> some View {
        let icon = Image(systemName: symbol).font(.system(size: 17, weight: .semibold))
            .frame(width: 44, height: 44).contentShape(Circle())
        return Group {
            if reduceTransparency { icon.background(Color(uiColor: .secondarySystemBackground), in: Circle()) }
            else { icon.oemGlass(in: Circle(), interactive: true) }
        }
    }
}

enum PointDetailTab: String, Hashable {
    case general, comments
}

private struct PointDetailTabs: View {
    @Environment(MapState.self) private var map
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Namespace private var indicator
    @Binding var selection: PointDetailTab
    let commentCount: Int
    private let trackInset: CGFloat = 3

    var body: some View {
        let track = RoundedRectangle(cornerRadius: 14, style: .continuous)
        let fill = reduceTransparency ? Color(uiColor: .secondarySystemFill) :
            Color.primary.opacity(scheme == .dark ? 0.14 : 0.08)
        let rim = Color.primary.opacity(contrast == .increased ? 0.30 : (scheme == .dark ? 0.12 : 0.07))
        let accent = OEMPalette.interactiveAccent(in: scheme)
        HStack(spacing: 0) {
            segment(.general)
            segment(.comments, count: commentCount)
        }
        .background {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(accent)
                .shadow(color: accent.opacity(scheme == .dark ? 0.22 : 0.28), radius: 6, y: 2)
                .matchedGeometryEffect(id: "point-detail-tab-thumb", in: indicator, isSource: false)
                .allowsHitTesting(false)
        }
        .padding(.horizontal, trackInset)
        .frame(maxWidth: .infinity)
        .background {
            track.fill(fill)
                .overlay { track.strokeBorder(rim, lineWidth: 0.5) }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.84), value: selection)
    }

    private func segment(_ tab: PointDetailTab, count: Int = 0) -> some View {
        let selected = selection == tab
        let isDark = scheme == .dark
        let activeForeground = isDark ? OEMPalette.charcoal : Color.white
        let inactiveForeground = contrast == .increased ? Color.primary : Color.primary.opacity(0.68)
        let title = map.ui("detail.tabs." + tab.rawValue)
        return Button { selection = tab } label: {
            HStack(spacing: 5) {
                icon(for: tab).accessibilityHidden(true)
                Text(title).multilineTextAlignment(.center)
                if count > 0 {
                    Text(count, format: .number)
                        .font(.caption2.weight(selected ? .bold : .semibold).monospacedDigit())
                        .foregroundStyle(selected ? activeForeground : Color.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(selected ? activeForeground.opacity(isDark ? 0.16 : 0.22) :
                                        Color.primary.opacity(0.08), in: Capsule())
                }
            }
            .font(.subheadline.weight(selected ? .semibold : .medium))
            .foregroundStyle(selected ? activeForeground : inactiveForeground)
            .padding(.horizontal, 4)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, minHeight: 38)
            .background {
                if selected {
                    Color.clear
                        .matchedGeometryEffect(id: "point-detail-tab-thumb", in: indicator)
                        .transition(.identity)
                }
            }
            .padding(.vertical, trackInset)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder
    private func icon(for tab: PointDetailTab) -> some View {
        switch tab {
        case .general:
            OEMAssetImage(name: "general_info", template: true).scaledToFit().frame(width: 16, height: 16)
        case .comments:
            OEMAssetImage(name: "comment", template: true).scaledToFit().frame(width: 19, height: 15)
        }
    }
}

// Preserve view identity and ongoing loads while removing the inactive panel from layout and input.
struct PointDetailTabVisibility: ViewModifier {
    let isActive: Bool

    func body(content: Content) -> some View {
        content
            .transformEnvironment(\.drawerContentVisible) { $0 = $0 && isActive }
            .frame(height: isActive ? nil : 0, alignment: .top)
            .opacity(isActive ? 1 : 0)
            .allowsHitTesting(isActive)
            .accessibilityHidden(!isActive)
    }
}

struct PointDetail: View {
    @Environment(MapState.self) private var map
    @Environment(LayerPreviewState.self) private var preview
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var archive: (request: ArchiveRequest, content: String)?
    @State private var activeTab: PointDetailTab = .general
    @State private var commentCount = 0

    private struct ArchiveRequest: Hashable {
        let pointID: String
        let type: String
        let language: String
        let contentLanguage: String
    }

    private struct Navigation: Equatable {
        let pointID: String
        let revision: Int
        let target: MarkerTarget?
    }

    var body: some View {
        if let point = map.detail, let item = map.itemsByID[point.type] {
            let supportsPreview = preview.supports(point: point, region: map.region)
            let archiveRequest = ArchiveRequest(pointID: point.id, type: item.id, language: map.language,
                                                contentLanguage: map.messages.contentLanguage)
            VStack(alignment: .leading, spacing: 0) {
                if typeSize.isAccessibilitySize {
                    PointDetailTitle(name: map.title(item)).padding(.bottom, 12)
                }
                PointDetailTabs(selection: $activeTab, commentCount: commentCount)
                    .id("point-detail-tabs")
                    .padding(.bottom, 12)
                if activeTab == .general {
                    identitySection(point, item: item)
                        .padding(.bottom, 12)
                }
                PointCommunity(point: point, tab: $activeTab, commentCount: $commentCount) {
                    detailActions(for: point, archiveRequest: archiveRequest, supportsPreview: supportsPreview)
                }
                .id(point.id)
            }
            .font(.body)
            .foregroundStyle(.primary)
            .task(id: archiveRequest) {
                archive = nil
                guard item.category == "archives",
                      let content = await PointArchiveText.load(type: archiveRequest.type, language: archiveRequest.contentLanguage),
                      !Task.isCancelled else { return }
                archive = (archiveRequest, content)
            }
            .onChange(of: Navigation(pointID: point.id, revision: map.detailNavigationRevision,
                                     target: map.navigationTarget), initial: true) { old, new in
                if new.target?.pointID == new.pointID, let kind = new.target?.content?.kind {
                    activeTab = kind == .comment ? .comments : .general
                } else if old.pointID != new.pointID {
                    activeTab = .general
                }
            }
        }
    }

    @ViewBuilder private func detailActions(for point: Catalog.Point, archiveRequest: ArchiveRequest,
                                            supportsPreview: Bool) -> some View {
        if archive?.request == archiveRequest || supportsPreview {
            VStack(alignment: .leading, spacing: 0) {
                PointDetailDivider()
                if let archive, archive.request == archiveRequest {
                    ArchiveContent(content: archive.content, followedByPreview: supportsPreview)
                        .id(archiveRequest)
                }
                if supportsPreview {
                    Button { preview.open(map: map, point: point) } label: {
                        HStack(spacing: 8) {
                            Label(map.ui("detail.noclip.layers"), systemImage: "cube")
                            Spacer(minLength: 8)
                            Image(systemName: "chevron.forward")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                        }
                        .frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(map.ui("detail.noclip.title"))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func identitySection(_ point: Catalog.Point, item: Catalog.Item) -> some View {
        let collectible = map.isCollectible(point)
        let area = map.catalog.regions[map.region]?.areas?.first { $0.id == point.subregion }
        let location = area.map { map.subregionTitle($0, in: map.region) } ?? map.regionTitle(map.region)
        let category = map.catalog.categories.first { $0.id == item.category }.map { map.title($0) }
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                OEMItemImage(name: item.icon)
                    .frame(width: 30, height: 30)
                    .frame(width: 40, height: 40)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    PlaceName(text: Text(location)).font(.subheadline.weight(.semibold))
                    if let category, !category.isEmpty, category != location {
                        Text(category).font(.caption)
                            .foregroundStyle(contrast == .increased ? Color.primary : .secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                if collectible {
                    Toggle(map.ui("app.pointDetail.collected"), isOn: Binding(
                        get: { map.isCollected(point) },
                        set: { if $0 != map.isCollected(point) { map.toggleCollected(point) } }
                    ))
                    .toggleStyle(PointDetailToggleStyle())
                }
            }
            if collectible, let counts = map.detailProgress(for: point) {
                PointDetailDivider()
                DetailStatistics(counts: counts)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private extension ProgressCount {
    var percentText: Text { Text(Double(percent) / 100, format: .percent) }
    var countText: Text { Text("\(collected) / \(total)") }
    var accessibilityValue: Text { Text("\(countText), \(percentText)") }
}

private struct DetailStatistics: View {
    @Environment(MapState.self) private var map
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let counts: [ProgressCount]

    private let labels = ["world", "main", "sub"]

    var body: some View {
        let accent = OEMPalette.interactiveAccent(in: scheme)
        let secondary: Color = contrast == .increased ? .primary : .secondary
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
        layout {
            ForEach(labels.indices, id: \.self) { index in
                let label = map.ui("detail.stat." + labels[index])
                let progress = counts[index]
                VStack(alignment: .leading, spacing: 6) {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(label).foregroundStyle(secondary)
                            progress.countText.fontWeight(.semibold)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(label).foregroundStyle(secondary)
                            progress.countText.fontWeight(.semibold)
                        }
                    }
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(progress.complete ? accent : .primary)
                    .contentTransition(.numericText())
                    Capsule().fill(Color.primary.opacity(0.1))
                        .overlay(alignment: .leading) {
                            Capsule().fill(accent).scaleEffect(x: progress.fraction, anchor: .leading)
                        }
                        .frame(height: 3)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(label)
                .accessibilityValue(progress.accessibilityValue)
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.85), value: counts)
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
        guard let index = map.regionPointIndex[region] else { return }
        var total = 0
        var categories: [String: ProgressCount] = [:]
        var collectedTypes: [String: Int] = [:]
        var collectedAreas: [String: Int] = [:]
        var completeTotal = 0
        index.forEachCollected(in: map.collected) { point in
            completeTotal += 1
            collectedTypes[point.type, default: 0] += 1
            if let area = point.subregion { collectedAreas[area, default: 0] += 1 }
        }
        for (type, offsets) in index.collectibleOffsets {
            let count = offsets.count
            guard let category = map.itemsByID[type]?.category else { continue }
            let complete = collectedTypes[type, default: 0]
            total += count
            items[type] = ProgressCount(collected: complete, total: count)
            let previous = categories[category, default: ProgressCount()]
            categories[category] = ProgressCount(collected: previous.collected + complete, total: previous.total + count)
        }
        overall = ProgressCount(collected: completeTotal, total: total)
        self.categories = Catalog.collectibleCategoryOrder.compactMap { id in
            guard let count = categories[id],
                  let category = map.catalog.categories.first(where: { $0.id == id }) else { return nil }
            return Category(category: category, count: count)
        }
        subregions = (map.catalog.regions[region]?.areas ?? []).compactMap { area in
            guard let total = index.areaTotals[area.id] else { return nil }
            return Subregion(area: area, count: ProgressCount(collected: collectedAreas[area.id, default: 0], total: total))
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
    @Environment(\.drawerContentVisible) private var visible
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .subheadline) private var areaWidth = 146.0
    @State private var summary = RegionProgress()
    @State private var expandedCategory: String?

    private var accent: Color { OEMPalette.interactiveAccent(in: scheme) }
    private var animation: Animation? { reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.85) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            heading
            if !summary.categories.isEmpty {
                categories
                if let expandedCategory { itemList(category: expandedCategory) }
            } else if visible && map.regionPointIndex[map.region]?.collectibleOffsets.isEmpty == true {
                itemList(category: nil)
            }
            if !summary.subregions.isEmpty {
                Divider()
                LazyVGrid(columns: [GridItem(.adaptive(minimum: areaWidth), spacing: 22)], spacing: 6) {
                    ForEach(summary.subregions) { entry in subregion(entry) }
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel(map.ui("detail.stat.sub"))
            }
        }
        .padding(.horizontal, 4)
        .padding(.top, 6)
        .onChange(of: visible ? ProgressInput(region: map.region, collected: map.collected) : nil, initial: true) { old, new in
            guard let new else { return }
            if old?.region != new.region { expandedCategory = nil }
            withAnimation(old?.region == new.region ? animation : nil) {
                summary = RegionProgress(region: new.region, map: map)
            }
        }
    }

    private var heading: some View {
        let progress = summary.overall
        return HStack(spacing: 12) {
            ZStack {
                if progress.total > 0 {
                    Circle().stroke(Color.primary.opacity(0.10), lineWidth: 3.5)
                    Circle().trim(from: 0, to: progress.fraction)
                        .stroke(accent, style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                OEMAssetImage(name: "_" + map.region, template: true)
                    .scaledToFit().frame(width: 24, height: 24)
            }
            .frame(width: 42, height: 42)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                PlaceName(text: Text(map.regionTitle(map.region))).font(.title3.bold())
                if progress.total > 0 {
                    progress.countText.font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            if progress.total > 0 {
                progress.percentText.font(.system(.largeTitle, design: .rounded, weight: .bold))
                    .monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
                    .foregroundStyle(accent)
            }
        }
        .contentTransition(.numericText())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private var categories: some View {
        let layout = typeSize >= .xxLarge
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 10))
        return layout {
            ForEach(summary.categories) { entry in
                let active = expandedCategory == entry.id
                let title = map.title(entry.category)
                Button {
                    withAnimation(animation) { expandedCategory = active ? nil : entry.id }
                } label: {
                    HStack(spacing: 7) {
                        OEMAssetImage(name: entry.id, template: true)
                            .scaledToFit().frame(width: 18, height: 18)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 4) {
                                Text(title).font(.footnote.weight(.semibold))
                                    .fixedSize(horizontal: false, vertical: true)
                                    .multilineTextAlignment(.leading)
                                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .rotationEffect(.degrees(active ? 180 : 0))
                            }
                            entry.count.countText.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                .lineLimit(1).minimumScaleFactor(0.8).contentTransition(.numericText())
                        }
                    }
                    .foregroundStyle(active ? accent : .primary)
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(OEMPressStyle())
                .accessibilityLabel(title)
                .accessibilityValue(entry.count.accessibilityValue)
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
    }

    private func itemList(category: String?) -> some View {
        let totals = map.regionPointIndex[map.region]?.typeTotals ?? [:]
        let items = map.catalog.items.filter { item in
            if let category { return item.category == category && summary.items[item.id] != nil }
            return totals[item.id] != nil
        }
        return LazyVStack(spacing: 0) {
            ForEach(items) { item in
                let selected = map.selected.contains(item.id)
                if item.id != items.first?.id { Divider().padding(.leading, 38) }
                Button { map.toggle(item.id) } label: {
                    HStack(spacing: 10) {
                        OEMItemImage(name: item.icon).frame(width: 28, height: 28)
                        PlaceName(text: Text(map.title(item))).font(.subheadline.weight(selected ? .semibold : .regular))
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 4)
                        if let count = summary.items[item.id] {
                            count.countText.font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                        } else if let total = totals[item.id] {
                            Text(total, format: .number).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        Image(systemName: "checkmark").font(.caption.bold())
                            .foregroundStyle(accent).frame(width: 14).opacity(selected ? 1 : 0)
                            .accessibilityHidden(true)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(OEMPressStyle())
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }

    private func subregion(_ entry: RegionProgress.Subregion) -> some View {
        let active = map.currentSubregion == entry.id
        let title = map.subregionTitle(entry.area, in: map.region)
        return Button {
            map.selectSubregion(entry.id, in: map.region)
            withAnimation(animation) { map.drawerSnap = 1 }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    PlaceName(text: Text(title)).font(.subheadline.weight(.semibold)).multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                    Image(systemName: active ? "location.fill" : "chevron.forward")
                        .font(.caption2.weight(.semibold)).foregroundStyle(active ? accent : Color.secondary.opacity(0.65))
                }
                .foregroundStyle(active ? accent : .primary)
                HStack(spacing: 10) {
                    entry.count.countText.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .fixedSize(horizontal: true, vertical: false).contentTransition(.numericText())
                    if summary.overall.collected > 0 {
                        Capsule().fill(Color.primary.opacity(0.10))
                            .overlay(alignment: .leading) {
                                Capsule().fill(active || entry.count.complete ? accent : Color.secondary)
                                    .scaleEffect(x: entry.count.fraction, anchor: .leading)
                            }
                            .frame(height: 3)
                    }
                }
            }
            .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(OEMPressStyle())
        .accessibilityLabel(title)
        .accessibilityValue(entry.count.accessibilityValue)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

struct DesktopFilterList: View {
    let availableWidth: CGFloat
    @Environment(MapState.self) private var map
    @State private var offset: CGFloat = 0
    var body: some View {
        let items: [Catalog.Item] = map.selectionOrder.reversed().compactMap { id in
            guard let item = map.itemsByID[id], item.category != "archives" else { return nil }
            return item
        }
        let contentWidth = CGFloat(items.count) * 44 + 12
        let width = min(availableWidth, items.count >= 8 ? 356 : CGFloat(items.count) * 44 + 16)
        if !items.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 4) {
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
            ) {
                #if DEBUG
                guard LaunchOptions.pointDetailFixture == nil else { return }
                #endif
                map.panel = .account
            }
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

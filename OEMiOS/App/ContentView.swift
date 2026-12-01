import SwiftUI

private extension EnvironmentValues {
    var mapVerticalBarEdge: HorizontalEdge? {
        if #available(iOS 27.1, *) { return toolbarVerticalEdge }
        return nil
    }
}

struct ContentView: View {
    @Environment(\.mapVerticalBarEdge) private var verticalBarEdge
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var desktopLegendHeight: CGFloat = 0
    @State private var map: MapState = {
        #if DEBUG
        if LaunchOptions.value("--gesture-region=") != nil { return MapGestureFixture.makeMap() }
        #endif
        return MapState()
    }()
    @State private var preview = LayerPreviewState()
    @State private var layerRailBounds: [CGRect] = []
    @State private var account = AccountState()
    @State private var sync = ProgressSync()
    @State private var locator = LocatorState()
    @State private var notifications = NotificationsState()
    @State private var linkError: String?
    @Environment(\.scenePhase) private var scenePhase
    @State private var resumeLocator = false
    @State private var mapScale: CGFloat = 1
    @State private var recenterToken = 0
    @State private var showingFilters = false
    @AppStorage("desktopSidebarWidth") private var savedSidebarWidth = 500.0
    @AppStorage("desktopSidebarOpen") private var sidebarOpen = true
    @GestureState private var sidebarDrag: CGFloat = 0

    var body: some View {
        progressObservedContent
            .transaction { transaction in
                if UIAccessibility.isReduceMotionEnabled { transaction.animation = nil }
            }
    }
    private var sessionObservedContent: some View {
        presentedContent
            .task { await initialize() }
            .onChange(of: account.sessionID) { sessionChanged() }
            .onChange(of: scenePhase) { _, phase in sceneChanged(phase) }
    }
    private var progressObservedContent: some View {
        sessionObservedContent
            .onChange(of: map.collected) { sync.localDidChange(map: map, account: account); locator.refreshNearby() }
            .onChange(of: map.readArchives) { sync.localDidChange(map: map, account: account) }
            .onChange(of: map.region) { locator.refreshNearby(); preview.followMap(map) }
            .onChange(of: map.currentSubregion) { preview.followMap(map) }
            .onChange(of: preview.active) { showingFilters = false }
    }
    private func initialize() async {
            #if DEBUG
            if LaunchOptions.value("--gesture-region=") != nil { return }
            #endif
            #if DEBUG
            if let pointID = LaunchOptions.pointID,
               let point = map.catalog.points.values.joined().first(where: { $0.id == pointID }) {
                map.show(point)
            }
            if LaunchOptions.themeCycle {
                let original = map.theme
                for theme in ["light", "dark", "light", "dark"] {
                    do { try await Task.sleep(for: .seconds(1)) }
                    catch { map.theme = original; return }
                    map.theme = theme
                }
                do { try await Task.sleep(for: .seconds(1)) }
                catch { map.theme = original; return }
                map.theme = original
                print("[ThemeCycle] finished")
            }
            #endif
            await account.refresh()
            #if DEBUG
            if LaunchOptions.developmentLogin,
               ["localhost", "127.0.0.1"].contains(OEMAPI.base.host ?? ""),
               let email = ProcessInfo.processInfo.environment["OEM_TEST_EMAIL"],
               let password = ProcessInfo.processInfo.environment["OEM_TEST_PASSWORD"] {
                await account.login(email: email, password: password, locale: map.language)
                if account.error != nil { map.panel = .account }
            }
            #endif
            notifications.start(account: account)
            sync.resume(map: map, account: account)
    }
    private func sessionChanged() {
        locator.stop(map: map); resumeLocator = false; sync.resetSession(); notifications.stop()
        notifications.start(account: account); sync.resume(map: map, account: account)
        if account.user?.needsProfileSetup == true { map.panel = .account }
    }
    private var mapContent: some View {
        Group {
            if horizontalSizeClass == .regular {
                mapPage
            } else {
                SidebarPager(showingSidebar: $showingFilters, enabled: map.interfaceVisible && !preview.active) {
                    FilterSidebar { showingFilters = false }
                } content: {
                    mapPage
                }
                .ignoresSafeArea()
            }
        }
        .onChange(of: map.detailNavigationRevision) { showingFilters = false }
        .onChange(of: map.interfaceVisible) { _, visible in
            if !visible { showingFilters = false }
        }
        .onChange(of: horizontalSizeClass) { _, sizeClass in
            if sizeClass == .regular { showingFilters = false }
        }
    }
    private func usesInnerPhoneDisplay(_ geometry: GeometryProxy) -> Bool {
        guard #available(iOS 27.1, *), UIDevice.current.userInterfaceIdiom == .phone else { return false }
        // The hinge can be inactive while the inner screen is flat.
        if !geometry.reservedRegions(kind: .division, options: .includeInactive).isEmpty { return true }
        return horizontalSizeClass == .regular && verticalSizeClass == .regular
    }

    private var mapPage: some View {
        GeometryReader { proxy in
            let rightRail = usesInnerPhoneDisplay(proxy)
            ZStack(alignment: .topLeading) {
                if preview.active {
                    layerCanvas.ignoresSafeArea()
                } else {
                    MapSurface(scale: $mapScale, recenterToken: recenterToken).ignoresSafeArea()
                }
                mapToolbar
                if map.interfaceVisible {
                    if preview.active && (proxy.size.width <= 768 || proxy.size.height + proxy.safeAreaInsets.top + proxy.safeAreaInsets.bottom <= 500) { compactLayerInterface(proxy, rightRail: rightRail) }
                    else if horizontalSizeClass == .regular { desktopInterface(size: proxy.size, insets: proxy.safeAreaInsets, viewport: proxy.frame(in: .global), rightRail: rightRail) }
                    else { mobileInterface(size: proxy.size, insets: proxy.safeAreaInsets, viewport: proxy.frame(in: .global), rightRail: rightRail) }
                }
                #if DEBUG
                if LaunchOptions.value("--gesture-region=") != nil { GesturePoseControls(map: map) }
                #endif
            }
            .onPreferenceChange(LayerRailBounds.self) { layerRailBounds = $0 }
        }
    }
    private func sceneChanged(_ phase: ScenePhase) {
        #if DEBUG
        if LaunchOptions.value("--gesture-region=") != nil { return }
        #endif
        if phase == .background {
            resumeLocator = locator.active
            locator.stop(map: map, preservePosition: true)
            notifications.stop()
        } else if phase == .active {
            notifications.start(account: account)
            sync.resume(map: map, account: account)
            if resumeLocator { locator.start(map: map, account: account); resumeLocator = false }
        }
    }
    private var mapToolbar: some View {
        HStack(alignment: .top, spacing: 0) {
            if horizontalSizeClass != .regular && map.interfaceVisible && !preview.active {
                FilterSidebarButton(showingFilters: false) { showingFilters = true }
            }
            Spacer(minLength: 0)
            MapTopBar()
        }
            .padding(.horizontal, horizontalSizeClass == .regular ? CGFloat(24) : CGFloat(16))
            .padding(.top, horizontalSizeClass == .regular ? CGFloat(12) : CGFloat(8))
    }
    private func railEdge(onRight: Bool) -> HorizontalEdge {
        guard onRight else { return .leading }
        return verticalBarEdge ?? (map.layoutDirection == .leftToRight ? .trailing : .leading)
    }

    private func maximumSidebarWidth(_ size: CGSize) -> CGFloat {
        let limit: CGFloat = size.width >= 2560 ? 800 : size.width >= 1920 ? 600 : 500
        return min(size.width - 180, limit)
    }
    private func desktopInterface(size: CGSize, insets: EdgeInsets, viewport: CGRect, rightRail: Bool) -> some View {
        let maximum = maximumSidebarWidth(size)
        let width = min(maximum, max(300, CGFloat(savedSidebarWidth) + sidebarDrag))
        let offset: CGFloat = sidebarOpen ? width : 0
        return ZStack(alignment: .topLeading) {
            MapControlRail(scale: $mapScale, onRecenter: { recenterToken += 1 })
                .frame(maxWidth: .infinity, alignment: .trailing).padding(.top, size.height * 0.31)
            MapModeControls(edge: railEdge(onRight: rightRail), viewport: viewport,
                            preferredTop: max(0, (size.height + insets.top + insets.bottom) * 0.30 - insets.top),
                            bottomClearance: rightRail && preview.active ? desktopLegendHeight + 24 : 0)
                .padding(.leading, offset + 16)
                .padding(.trailing, rightRail ? 16 + 24 + 12 : 0)
            if sidebarOpen {
                DesktopSidebar(columns: width >= 700 ? 4 : width >= 400 ? 3 : 2)
                    .frame(width: width, height: size.height)
                    .overlay(alignment: .trailing) {
                        Rectangle().fill(.clear).frame(width: 16).contentShape(Rectangle())
                            .gesture(DragGesture(minimumDistance: 2)
                                .updating($sidebarDrag) { value, state, _ in state = value.translation.width }
                                .onEnded { value in
                                    savedSidebarWidth = Double(min(maximum, max(300, CGFloat(savedSidebarWidth) + value.translation.width)))
                                })
                    }
            }
            Button { withAnimation(OEMMotion.standard) { sidebarOpen.toggle() } } label: {
                OEMAssetImage(name: "sideCollap", template: true).scaledToFit().frame(width: 32, height: 32)
                    .foregroundStyle(OEMPalette.accent).shadow(color: .black.opacity(0.6), radius: 2.5)
                    .frame(width: 88, height: 88).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel(map.ui(sidebarOpen ? "common.collapse" : "common.expand"))
                .offset(x: sidebarOpen ? -8 : -2)
            if preview.active {
                legend(compact: false)
                    .frame(maxWidth: min(336, max(64, size.width - 32 - (map.detail == nil ? 0 : 420))))
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { desktopLegendHeight = $0 }
                    .padding(.trailing, map.detail == nil ? 16 : 436).padding(.bottom, 16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            }
            if map.detail != nil {
                ScrollView { PointDetail() }
                    .frame(width: min(408, size.width - 32)).frame(maxHeight: size.height * 0.8)
                    .fixedSize(horizontal: false, vertical: true).padding(16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            }
            DesktopFilterList(availableWidth: max(0, size.width - offset - 32))
                .padding(.leading, offset + 16).padding(.bottom, 16)
                .frame(maxHeight: .infinity, alignment: .bottom)
        }
    }
    private func mobileInterface(size: CGSize, insets: EdgeInsets, viewport: CGRect, rightRail: Bool) -> some View {
        ZStack(alignment: .topLeading) {
            MapModeControls(edge: railEdge(onRight: rightRail), viewport: viewport,
                            preferredTop: max(0, (size.height + insets.top + insets.bottom) * 0.29 - insets.top),
                            bottomClearance: max(0, SearchMetrics.collapsedHeight + min(insets.bottom + 8, 28) - insets.bottom + 12),
                            onLocate: { map.panel = account.user == nil ? .account : .locator },
                            enabled: !showingFilters)
                .padding(.horizontal, 16)
            MobileDrawer(bottomInset: insets.bottom, viewportHeight: size.height + insets.top + insets.bottom)
                .ignoresSafeArea(.container, edges: .bottom)
        }
    }
    private var layerCanvas: some View {
        ZStack {
            MapBackground(overdragged: false)
            LayerMetalView(scenes: preview.scenes, mode: preview.mode, floor: preview.floor,
                           resetToken: preview.resetToken, showsLandmarks: preview.showsLandmarks,
                           playsMotion: preview.playsMotion, normalizeElevation: preview.normalizeElevation,
                           hiddenFacilities: preview.hiddenFacilities, elevationSlice: preview.elevationSlice,
                           focusPointID: preview.focusPointID, zoomStep: preview.zoomStep, hudObstacles: layerRailBounds,
                           travel: preview.travel, onTravel: preview.travel(through:),
                           onArrival: { preview.finishTravel($0, success: $1, map: map) },
                           onPortal: { preview.portal(region: $0, area: $1, level: $2, map: map) },
                           onFloor: preview.selectFloor, onPoint: { id in
                if let point = map.catalog.points[map.region]?.first(where: { $0.id == id }) { map.clickMarker(point) }
            })
            if preview.scenes.isEmpty && preview.failed {
                Button(LayerPreviewState.retryLabels[map.language] ?? "Retry") { preview.load() }
            } else if preview.scenes.isEmpty && preview.loading {
                ProgressView()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            OEMResources.cache.removeAllObjects()
            MapCoverage.releaseCache()
        }
    }

    private func legend(compact: Bool) -> some View {
        let scenes = preview.scenes
        let elevation = scenes.first.map { first in
            scenes.dropFirst().reduce(first.elevation) { range, scene in
                SIMD2(min(range.x, scene.elevation.x), max(range.y, scene.elevation.y))
            }
        }
        return LayerLegendView(compact: compact, scene: scenes.first, overviewElevation: elevation,
                               preview: preview, overviewScenes: scenes)
    }

    private func compactLayerInterface(_ proxy: GeometryProxy, rightRail: Bool) -> some View {
        let viewport = proxy.frame(in: .global)
        let inset = proxy.safeAreaInsets
        return ZStack(alignment: .topLeading) {
            MapModeControls(edge: railEdge(onRight: rightRail), viewport: viewport,
                            preferredTop: max(0, (proxy.size.height + inset.top + inset.bottom) * 0.25 - inset.top),
                            bottomClearance: 64)
                .padding(.horizontal, 16)
            VStack(spacing: 8) {
                if map.detail != nil && preview.mode == .region {
                    ScrollView { PointDetail() }
                        .frame(maxWidth: 408, maxHeight: proxy.size.height * 0.46)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                legend(compact: true).frame(maxWidth: 256)
            }
            .padding(.horizontal, 16).padding(.bottom, max(0, 16 - inset.bottom))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
    }

    private var presentedContent: some View {
        mapContent
        .background(Color.black)
        .environment(map)
        .environment(preview)
        .environment(account)
        .environment(sync)
        .environment(locator)
        .environment(notifications)
        .environment(\.locale, Locale(identifier: map.language))
        .environment(\.layoutDirection, map.layoutDirection)
        .background(Appearance(scheme: map.colorScheme).frame(width: 0, height: 0))
        .animation(OEMMotion.standard, value: map.interfaceVisible)
        .sheet(item: $map.panel) { panel in
            AppPanels(panel: panel).environment(map).environment(account).environment(sync).environment(locator).environment(notifications)
        }
        .alert(map.ui("app.error.title"), isPresented: Binding(get: { linkError != nil }, set: { if !$0 { linkError = nil } })) {
            Button(map.ui("common.close")) { linkError = nil }
        } message: { Text(linkError ?? "") }
        .onOpenURL { handleLink($0) }
        .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in if let url = activity.webpageURL { handleLink(url) } }
    }
    private func handleLink(_ url: URL) {
        if url.scheme == "com.terraonline.oemios", url.host == "auth", url.path == "/callback" { return }
        if let token = AppLink.passwordResetToken(url.absoluteString) {
            map.panel = .account
            Task { await account.preparePasswordReset(token: token) }
            return
        }
        guard let destination = AppLink.resolve(url, catalog: map.catalog, defaultRegion: map.region) else {
            linkError = map.ui("app.link.invalid")
            return
        }
        if let language = destination.language, Localization.bundled.catalogs[language] != nil { map.language = language }
        for filter in destination.filters ?? [] { map.setSelected(filter, selected: true) }
        preview.close()
        map.panel = nil
        showingFilters = false
        switch destination.target {
        case .point(let id, _, _, let content): map.openMarker(id, content: content)
        case .region(let id, let subregion):
            map.selectRegion(id)
            if let subregion { map.selectSubregion(subregion, in: id) }
        case .location(let region, let latitude, let longitude, let zoom):
            map.selectRegion(region)
            map.focus(x: longitude, y: -latitude, region: region, zoom: zoom)
        }
    }

}

#Preview("iPhone") {
    ContentView()
}

#Preview("iPad") {
    ContentView()
}

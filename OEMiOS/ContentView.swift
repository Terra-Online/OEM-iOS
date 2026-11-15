import SwiftUI

struct ContentView: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var map = MapState()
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
            .onChange(of: map.region) { locator.refreshNearby() }
    }
    private func initialize() async {
            #if DEBUG
            if let argument = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("--parity-point=") }),
               let point = map.catalog.points.values.joined().first(where: { $0.id == String(argument.dropFirst("--parity-point=".count)) }) {
                map.show(point)
            }
            #endif
            await account.refresh()
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--dev-login"),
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
                SidebarPager(showingSidebar: $showingFilters, enabled: map.interfaceVisible) {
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
    private var mapPage: some View {
        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                MapSurface(scale: $mapScale, recenterToken: recenterToken).ignoresSafeArea()
                mapToolbar
                if map.interfaceVisible {
                    if horizontalSizeClass == .regular { desktopInterface(size: proxy.size, insets: proxy.safeAreaInsets, viewport: proxy.frame(in: .global)) }
                    else { mobileInterface(size: proxy.size, insets: proxy.safeAreaInsets, viewport: proxy.frame(in: .global)) }
                }
            }
        }
    }
    private func sceneChanged(_ phase: ScenePhase) {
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
            if horizontalSizeClass != .regular && map.interfaceVisible {
                FilterSidebarButton(showingFilters: false) { showingFilters = true }
            }
            Spacer(minLength: 0)
            MapTopBar()
        }
            .padding(.horizontal, horizontalSizeClass == .regular ? CGFloat(24) : CGFloat(16))
            .padding(.top, horizontalSizeClass == .regular ? CGFloat(12) : CGFloat(8))
    }
    private func maximumSidebarWidth(_ size: CGSize) -> CGFloat {
        let limit: CGFloat = size.width >= 2560 ? 800 : size.width >= 1920 ? 600 : 500
        return min(size.width - 180, limit)
    }
    private func desktopInterface(size: CGSize, insets: EdgeInsets, viewport: CGRect) -> some View {
        let maximum = maximumSidebarWidth(size)
        let width = min(maximum, max(300, CGFloat(savedSidebarWidth) + sidebarDrag))
        let offset: CGFloat = sidebarOpen ? width : 0
        return ZStack(alignment: .topLeading) {
            MapControlRail(scale: $mapScale, onRecenter: { recenterToken += 1 })
                .frame(maxWidth: .infinity, alignment: .trailing).padding(.top, size.height * 0.31)
            MapModeControls(compact: false, viewport: viewport,
                            preferredTop: max(0, (size.height + insets.top + insets.bottom) * 0.30 - insets.top))
                .padding(.leading, offset + 16)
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
    private func mobileInterface(size: CGSize, insets: EdgeInsets, viewport: CGRect) -> some View {
        ZStack(alignment: .topLeading) {
            MapModeControls(compact: true, viewport: viewport,
                            preferredTop: max(0, (size.height + insets.top + insets.bottom) * 0.29 - insets.top),
                            bottomClearance: max(0, SearchMetrics.collapsedHeight + min(insets.bottom + 8, 28) - insets.bottom + 12),
                            onLocate: { map.panel = account.user == nil ? .account : .locator },
                            enabled: !showingFilters)
                .padding(.leading, 16)
            MobileDrawer(bottomInset: insets.bottom, viewportHeight: size.height + insets.top + insets.bottom)
                .ignoresSafeArea(.container, edges: .bottom)
        }
    }
    private var presentedContent: some View {
        mapContent
        .background(Color.black)
        .environment(map)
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
        .alert(map.ui("common.error"), isPresented: Binding(get: { linkError != nil }, set: { if !$0 { linkError = nil } })) {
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
            linkError = map.language.hasPrefix("zh") ? "无法打开该链接，或点位不在当前数据中。" : "This link is invalid or its marker is not in the current data."
            return
        }
        if let language = destination.language, Localization.bundled.catalogs[language] != nil { map.language = language }
        for filter in destination.filters ?? [] { map.setSelected(filter, selected: true) }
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

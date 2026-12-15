import AuthenticationServices
import Network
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
        if LaunchOptions.pointDetailFixture != nil {
            let map = MapState(defaults: LaunchOptions.pointDetailDefaults)
            map.language = LaunchOptions.panelLanguage ?? "en-US"
            map.theme = LaunchOptions.panelTheme ?? "light"
            return map
        }
        if LaunchOptions.stage5Panel != nil {
            let map = MapState(defaults: LaunchOptions.stage5Defaults)
            map.language = LaunchOptions.panelLanguage ?? "en-US"
            map.theme = LaunchOptions.panelTheme ?? "auto"
            map.interfaceVisible = false
            return map
        }
        if LaunchOptions.announcements {
            let defaults = UserDefaults(suiteName: "com.terraonline.oemios.announcements-preview") ?? .standard
            let map = MapState(defaults: defaults)
            map.language = LaunchOptions.value("--announcements-language=") ?? "en-US"
            map.theme = LaunchOptions.panelTheme ?? "auto"
            return map
        }
        if LaunchOptions.notifications || LaunchOptions.notificationsFixture != nil {
            let defaults = UserDefaults(suiteName: "com.terraonline.oemios.notifications-preview") ?? .standard
            let map = MapState(defaults: defaults)
            map.language = LaunchOptions.notificationsLanguage ?? "en-US"
            map.theme = LaunchOptions.notificationsTheme ?? "auto"
            return map
        }
        if LaunchOptions.authPreview != nil || LaunchOptions.authTheme != nil {
            let defaults = UserDefaults(suiteName: "com.terraonline.oemios.auth-preview") ?? .standard
            let map = MapState(defaults: defaults)
            if LaunchOptions.authPreview != nil { map.language = "en-US" }
            if let theme = LaunchOptions.authTheme { map.theme = theme }
            return map
        }
        if LaunchOptions.value("--gesture-region=") != nil { return MapGestureFixture.makeMap() }
        if let region = DialDebug.region { return DialDebug.makeMap(region: region) }
        if LaunchOptions.layerFixture {
            let region = LaunchOptions.value("--parity-layer-region=") ?? "Valley_4"
            let defaults = UserDefaults(suiteName: "com.terraonline.oemios.layer-fixture") ?? .standard
            let map = MapState(defaults: defaults)
            map.selectRegion(region)
            map.currentSubregion = nil
            map.language = "en-US"
            map.theme = LaunchOptions.value("--layer-fixture-theme=") == "dark" ? "dark" : "light"
            map.interfaceVisible = true
            if let area = LaunchOptions.value("--layer-fixture-area=") { map.selectSubregion(area, in: region) }
            else if region == "Valley_4" { map.selectSubregion("VL_1", in: region) }
            return map
        }
        if LaunchOptions.drawerSnap != nil {
            let map = MapState(defaults: LaunchOptions.drawerDefaults)
            map.language = LaunchOptions.panelLanguage ?? "en-US"
            map.theme = LaunchOptions.panelTheme ?? "light"
            return map
        }
        #endif
        return MapState()
    }()
    @State private var preview = LayerPreviewState()
    @State private var layerRailBounds: [CGRect] = []
    @State private var compactLegendBounds: CGRect = .null
    @State private var expandingLocator = false
    #if DEBUG
    @State private var fixturePresentedLevel: String?
    #endif
    @State private var bindingLookup = false
    @State private var auth: AuthFlowCoordinator = {
        #if DEBUG
        if LaunchOptions.pointDetailFixture != nil || LaunchOptions.stage5Panel != nil || LaunchOptions.authPreview != nil || LaunchOptions.authLast != nil {
            return AuthFlowCoordinator(account: .preview())
        }
        if LaunchOptions.drawerSnap != nil, !LaunchOptions.developmentLogin {
            return AuthFlowCoordinator(account: .preview())
        }
        #endif
        return AuthFlowCoordinator()
    }()
    @State private var sync: ProgressSync = {
        #if DEBUG
        if LaunchOptions.pointDetailFixture != nil { return ProgressSync(defaults: LaunchOptions.pointDetailDefaults) }
        if LaunchOptions.stage5Panel != nil { return ProgressSync(defaults: LaunchOptions.stage5Defaults) }
        if LaunchOptions.drawerSnap != nil { return ProgressSync(defaults: LaunchOptions.drawerDefaults) }
        #endif
        return ProgressSync()
    }()
    @State private var locator: LocatorState = {
        #if DEBUG
        if LaunchOptions.pointDetailFixture != nil { return LocatorState(defaults: LaunchOptions.pointDetailDefaults) }
        if LaunchOptions.stage5Panel != nil { return LocatorState(defaults: LaunchOptions.stage5Defaults) }
        if LaunchOptions.layerFixture {
            return LocatorState(defaults: UserDefaults(suiteName: "com.terraonline.oemios.layer-fixture")!)
        }
        if LaunchOptions.drawerSnap != nil { return LocatorState(defaults: LaunchOptions.drawerDefaults) }
        #endif
        return LocatorState()
    }()
    @State private var notifications = NotificationsState()
    @State private var linkError: String?
    @Environment(\.scenePhase) private var scenePhase
    @State private var resumeLocator = false
    @State private var mapScale: CGFloat = 1
    @State private var recenterToken = 0
    @State private var showingFilters = false
    @AppStorage("desktopSidebarWidth") private var savedSidebarWidth = 360.0
    @AppStorage("desktopSidebarOpen") private var sidebarOpen = true
    @GestureState private var sidebarDrag: CGFloat = 0
    @State private var rootModals = RootModalState()
    @State private var authWindowHeight: CGFloat = 0

    private var account: AccountState { auth.account }
    private var monitorSession: Bool {
        scenePhase == .active && !offlinePanelFixture && !auth.restoring && account.monitorsSession
    }

    var body: some View {
        progressObservedContent
            .transaction { transaction in
                if UIAccessibility.isReduceMotionEnabled { transaction.animation = nil }
            }
    }
    private var sessionObservedContent: some View {
        presentedContent
            .task { await initialize() }
            .task(id: monitorSession) {
                guard monitorSession else { return }
                for await path in NWPathMonitor() {
                    guard !Task.isCancelled else { return }
                    if path.status == .satisfied { await account.resumeSession() }
                }
            }
            .onChange(of: account.sessionID) { sessionChanged() }
            .onChange(of: account.lastMethod) { auth.reconcileRememberedMethod() }
            .onChange(of: account.busy) { _, busy in if !busy { auth.accountDidBecomeIdle() } }
            .onChange(of: auth.locatorRequest) { map.panel = .locator }
            .onReceive(NotificationCenter.default.publisher(for: ASAuthorizationAppleIDProvider.credentialRevokedNotification)) { _ in
                guard !offlinePanelFixture else { return }
                Task { await auth.handleAppleCredentialRevocation() }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                guard !offlinePanelFixture else { return }
                Task { await account.refresh() }
            }
            .onChange(of: scenePhase) { _, phase in sceneChanged(phase) }
            #if DEBUG
            .onReceive(NotificationCenter.default.publisher(for: LaunchOptions.layerPresented)) { event in
                fixturePresentedLevel = event.object as? String
            }
            #endif
    }
    private var progressObservedContent: some View {
        sessionObservedContent
            .onChange(of: map.collected) {
                if !offlinePanelFixture { sync.localDidChange(map: map, account: account) }
                locator.refreshNearby()
            }
            .onChange(of: map.readArchives) {
                if !offlinePanelFixture { sync.localDidChange(map: map, account: account) }
            }
            .onChange(of: map.region) { locator.refreshNearby(); preview.followMap(map) }
            .onChange(of: map.currentSubregion) { preview.followMap(map) }
            .onChange(of: preview.active) { showingFilters = false; syncLocator() }
            .onChange(of: preview.mode) { expandingLocator = false; syncLocator() }
            .onChange(of: preview.scenes.first?.level) { syncLocator() }
            .onChange(of: locator.packet?.sequence) { syncLocator() }
            .onChange(of: locator.viewMode) { syncLocator() }
            .onChange(of: locator.connected) { syncLocator() }
            .onChange(of: locator.returnIntent) { _, intent in if intent != nil { syncLocator() } }
            .onChange(of: locator.centerOnPosition) { syncLocator() }
            .onChange(of: preview.floor) { _, floor in if floor != nil { preview.detachLocator(locator) } }
            .onChange(of: preview.elevationSlice) { _, slice in if slice != nil { preview.detachLocator(locator) } }
            .onChange(of: map.detail?.id) { _, id in if id != nil { preview.detachLocator(locator) } }
            .onChange(of: map.panel) { _, panel in
                if panel == .account {
                    map.panel = nil
                    guard !pointDetailFixture else { return }
                    auth.openAccount()
                }
            }
    }
    private func initialize() async {
            #if DEBUG
            if let fixture = LaunchOptions.pointDetailFixture {
                if fixture != .guest { account.installProfileFixture() }
                auth.completeRestore()
                let target: ContentTarget? = switch LaunchOptions.pointDetailTarget {
                case .none: nil
                case .comment: .init(kind: .comment, id: LaunchOptions.detailCommentID)
                case .image: .init(kind: .image, id: LaunchOptions.detailImageID)
                }
                if map.openMarker(LaunchOptions.detailPointID, content: target),
                   LaunchOptions.pointDetailHost == .layer, let point = map.detail {
                    preview.open(map: map, point: point, mode: .region)
                }
                return
            }
            if let panel = LaunchOptions.stage5Panel {
                if panel == .account {
                    auth.showFixture(.profile)
                    sync.installFixture(LaunchOptions.progressFixture ?? .normal, map: map, account: account)
                } else {
                    if panel == .locator || (panel == .contributions && LaunchOptions.contributionsFixture != .guest) {
                        account.installProfileFixture()
                    }
                    auth.completeRestore()
                    map.panel = panel
                }
                return
            }
            if LaunchOptions.announcements {
                auth.completeRestore()
                map.panel = .announcements
                return
            }
            if let fixture = LaunchOptions.notificationsFixture {
                notifications.installFixture(fixture)
                auth.completeRestore()
                map.panel = .notifications
                return
            }
            if let fixture = LaunchOptions.authPreview {
                await account.refresh()
                if auth.activePresentation == nil { auth.showFixture(fixture) }
                else { auth.completeRestore() }
                return
            }
            if LaunchOptions.value("--gesture-region=") != nil { auth.completeRestore(); return }
            if DialDebug.region != nil {
                preview.open(map: map, mode: .dial)
                auth.completeRestore()
                return
            }
            if LaunchOptions.layerFixture {
                let mode = LayerRenderMode(rawValue: LaunchOptions.value("--parity-layer-mode=") ?? "region") ?? .region
                preview.open(map: map, mode: mode)
                auth.completeRestore()
                if LaunchOptions.layerRegionLocator, mode == .region { await runLocatorFixture() }
                else if let fixture = LaunchOptions.value("--layer-surface-fixture=") { await runSurfaceFixture(fixture) }
                return
            }
            #endif
            #if DEBUG
            if let pointID = LaunchOptions.pointID, let point = map.point(withID: pointID) {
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
            #if DEBUG && !targetEnvironment(simulator)
            // A fresh install has no session to restore, so start the listener here too.
            do { try await OEMAPI.prepareLocalBackend(for: OEMAPI.base) }
            catch is CancellationError { return }
            catch { NSLog("[Bayes] Local backend could not start (error %ld). Check the Debug upstream and certificate settings.", (error as NSError).code) }
            #endif
            await account.refresh()
            #if DEBUG
            if LaunchOptions.developmentLogin,
               ["localhost", "127.0.0.1"].contains(OEMAPI.base.host ?? ""),
               let email = ProcessInfo.processInfo.environment["OEM_TEST_EMAIL"],
               let password = ProcessInfo.processInfo.environment["OEM_TEST_PASSWORD"] {
                let signedIn = await account.login(email: email, password: password, locale: map.language)
                if !signedIn, account.user == nil, auth.activePresentation == nil { auth.openAccount() }
            }
            #endif
            auth.completeRestore()
            if scenePhase == .background { notifications.suspend() }
            else { notifications.start(account: account) }
            #if DEBUG
            if LaunchOptions.notifications { map.panel = .notifications }
            #endif
            sync.resume(map: map, account: account)
    }
    #if DEBUG
    private func runSurfaceFixture(_ fixture: String) async {
        for _ in 0..<800 {
            if fixturePresentedLevel != nil { break }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
        }
        guard let scene = preview.scenes.first else { return }
        switch fixture {
        case "muted", "shadow-reset":
            preview.selectFloor(scene.floors.first { $0.number > 0 }?.number)
            if fixture == "shadow-reset" {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                preview.selectFloor(nil)
            }
        case "slice":
            preview.elevationSlice = scene.elevation.x + (scene.elevation.y - scene.elevation.x) * 0.44
        case "motion", "motion-toggle":
            preview.playsMotion = true
            if fixture == "motion-toggle" {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                preview.playsMotion = false
            }
        case "mesh-hover":
            preview.normalizeElevation.toggle()
        case "portal":
            if let portal = scene.portals.first { preview.travel(through: portal) }
        case "theme-orbit":
            for theme in ["dark", "light", "dark", "light"] {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                map.theme = theme
                preview.normalizeElevation.toggle()
            }
        default: break
        }
        NSLog("[LayerSurfaceFixture] %@", fixture)
    }

    private func runLocatorFixture() async {
        let name = LaunchOptions.value("--layer-locator-fixture=") ?? "grounded"
        locator.startFixture(map: map)
        syncLocator()
        let hub = SIMD3<Double>(-270.6333, 119.64, -348.6)
        func packet(_ position: SIMD3<Double>, level: String = "map01_lv001", mapID: String = "map01") {
            locator.acceptFixture(.init(pos: .init(x: position.x, y: position.y, z: position.z),
                                        mapId: mapID, levelId: level, isOnline: true), map: map)
        }
        func pause(_ seconds: Double) async -> Bool {
            do { try await Task.sleep(for: .seconds(seconds)); return true } catch { return false }
        }
        for _ in 0..<800 {
            if fixturePresentedLevel == preview.scenes.first?.level, fixturePresentedLevel != nil { break }
            guard await pause(0.05) else { return }
        }
        if name == "cross-floor" { packet([-28.6333, 98.76, -385.8]) }
        else { packet(hub) }
        switch name {
        case "airborne":
            for i in 1...20 {
                guard await pause(0.65) else { return }
                let meters = min(18, Double(i) * 4)
                packet(hub + [Double(i) * 0.9, meters, -Double(i) * 0.5])
            }
        case "occluded":
            guard await pause(0.75) else { return }
            packet(hub - [0, 7, 0])
        case "pulse":
            guard await pause(0.85) else { return }
            packet(hub + [2, 0, 0])
        case "cross-floor":
            guard await pause(1.2) else { return }
            packet([-28.6333, 106.63, -385.8])
        case "cross-scene":
            guard await pause(1.2) else { return }
            packet([-685.9667, 138.98, 58.3], level: "map01_lv002")
        case "detached", "returned":
            guard await pause(0.85) else { return }
            preview.detachLocator(locator)
            preview.selectFloor(1)
            if name == "returned", await pause(0.9) { locator.resumeFollowing(map: map) }
        case "benchmark":
            for i in 1...50 {
                guard await pause(0.42) else { return }
                packet(hub + [Double(i) * 0.55, sin(Double(i) * 0.6) * 1.25 + 1.5, -Double(i) * 0.55])
            }
        default: break
        }
    }
    #endif

    private func syncLocator() { preview.updateLocator(locator, map: map) }

    private func openLocatorPanel() {
        guard !pointDetailFixture else { return }
        expandingLocator = false
        auth.openForLocator()
    }

    private func locate(compact: Bool) {
        guard !pointDetailFixture else { return }
        guard preview.active, preview.mode == .region else { openLocatorPanel(); return }
        guard account.user?.needsProfileSetup == false else { openLocatorPanel(); return }
        if let summary = locator.bindingSummary {
            locate(compact: compact, summary: summary)
            return
        }
        guard !bindingLookup else { return }
        bindingLookup = true
        let owner = account.sessionID
        Task {
            defer { bindingLookup = false }
            let summary = await locator.readBinding(map: map, account: account)
            guard account.sessionID == owner, preview.active, preview.mode == .region else { return }
            if let summary { locate(compact: compact, summary: summary) } else { openLocatorPanel() }
        }
    }

    private func locate(compact: Bool, summary: OEMAPI.BindingSummary) {
        guard summary.bound else { openLocatorPanel(); return }
        if compact && !expandingLocator { expandingLocator = true; return }
        expandingLocator = false
        switch locator.viewMode {
        case .off:
            guard summary.enabled else { openLocatorPanel(); return }
            locator.start(map: map, account: account, summary: summary)
        case .tracking:
            locator.stop(map: map)
        case .detached:
            locator.resumeFollowing(map: map)
        }
    }

    private func sessionChanged() {
        auth.accountSessionDidChange()
        guard !offlinePanelFixture else { return }
        #if DEBUG
        if LaunchOptions.authPreview == .profile { return }
        #endif
        locator.stop(map: map); resumeLocator = false; sync.resetSession(); notifications.stop()
        if scenePhase == .background { notifications.suspend() }
        else { notifications.start(account: account) }
        sync.resume(map: map, account: account)
        expandingLocator = false
    }
    private struct CompactMapInputs: Hashable {
        let recenterToken: Int
        let showingFilters: Bool
        let expandingLocator: Bool
        let verticalBarEdge: HorizontalEdge?
        let verticalSizeClass: UserInterfaceSizeClass?
        let layerRailBounds: [CGRect]
    }

    private var mapContent: some View {
        Group {
            if horizontalSizeClass == .regular {
                mapPage
            } else {
                SidebarPager(showingSidebar: $showingFilters, enabled: map.interfaceVisible && !preview.active,
                             contentRevision: CompactMapInputs(recenterToken: recenterToken, showingFilters: showingFilters,
                                expandingLocator: expandingLocator,
                                verticalBarEdge: verticalBarEdge, verticalSizeClass: verticalSizeClass,
                                layerRailBounds: preview.active ? layerRailBounds : [])) {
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
        MapChromeAppearance { appearance in
            mapPage(appearance: appearance)
        }
    }

    private func mapPage(appearance: MapChromePresentation) -> some View {
        GeometryReader { proxy in
            let rightRail = usesInnerPhoneDisplay(proxy)
            ZStack(alignment: .topLeading) {
                if preview.active {
                    let canvas = proxy.frame(in: .global).inset(by: UIEdgeInsets(
                        top: -proxy.safeAreaInsets.top, left: -proxy.safeAreaInsets.leading,
                        bottom: -proxy.safeAreaInsets.bottom, right: -proxy.safeAreaInsets.trailing))
                    let compact = proxy.size.width <= 768 || canvas.height <= 500
                    let inset = trackerInsets(canvas: canvas, compact: compact, size: proxy.size)
                    layerCanvas(trackerHUD: inset, appearance: appearance).ignoresSafeArea()
                } else {
                    MapSurface(scale: $mapScale, recenterToken: recenterToken).ignoresSafeArea()
                }
                if !offlinePanelFixture {
                    mapToolbar(preferredScheme: appearance.preferredScheme).modifier(appearance)
                }
                Group {
                    if map.interfaceVisible {
                        if preview.active && (proxy.size.width <= 768 || proxy.size.height + proxy.safeAreaInsets.top + proxy.safeAreaInsets.bottom <= 500) { compactLayerInterface(proxy, rightRail: rightRail) }
                        else if horizontalSizeClass == .regular { desktopInterface(size: proxy.size, insets: proxy.safeAreaInsets, viewport: proxy.frame(in: .global), rightRail: rightRail) }
                        else { mobileInterface(size: proxy.size, insets: proxy.safeAreaInsets, viewport: proxy.frame(in: .global), rightRail: rightRail) }
                    }
                }
                .modifier(appearance)
                #if DEBUG
                if LaunchOptions.value("--gesture-region=") != nil { GesturePoseControls(map: map) }
                #endif
            }
            .onPreferenceChange(LayerRailBounds.self) { layerRailBounds = $0 }
        }
    }
    private func sceneChanged(_ phase: ScenePhase) {
        guard !offlinePanelFixture else { return }
        #if DEBUG
        if LaunchOptions.value("--gesture-region=") != nil || LaunchOptions.layerFixture || LaunchOptions.authPreview == .profile { return }
        #endif
        if phase == .background {
            resumeLocator = locator.active
            locator.stop(map: map, preservePosition: true)
            notifications.suspend()
        } else if phase == .active {
            notifications.resume(account: account, panelOpen: map.panel == .notifications)
            sync.resume(map: map, account: account)
            if resumeLocator {
                resumeLocator = false
                let owner = account.sessionID
                Task {
                    let summary = await locator.readBinding(map: map, account: account)
                    guard account.sessionID == owner, scenePhase == .active else { return }
                    if let summary, summary.bound, summary.enabled {
                        locator.start(map: map, account: account, summary: summary)
                    } else {
                        locator.stop(map: map)
                    }
                }
            }
        }
    }
    private var offlinePanelFixture: Bool {
        #if DEBUG
        return LaunchOptions.stage5Panel != nil || pointDetailFixture
        #else
        return false
        #endif
    }
    private var pointDetailFixture: Bool {
        #if DEBUG
        return LaunchOptions.pointDetailFixture != nil
        #else
        return false
        #endif
    }
    private func mapToolbar(preferredScheme: ColorScheme) -> some View {
        HStack(alignment: .top, spacing: 0) {
            if horizontalSizeClass != .regular && map.interfaceVisible && !preview.active {
                FilterSidebarButton(showingFilters: false) { showingFilters = true }
            }
            Spacer(minLength: 0)
            MapTopBar(preferredScheme: preferredScheme)
                .background {
                    if preview.active && map.interfaceVisible {
                        GeometryReader { proxy in
                            Color.clear.preference(key: LayerRailBounds.self, value: [proxy.frame(in: .global)])
                        }
                    }
                }
        }
            .padding(.horizontal, horizontalSizeClass == .regular ? CGFloat(24) : CGFloat(16))
            .padding(.top, horizontalSizeClass == .regular ? CGFloat(12) : CGFloat(8))
    }
    private func railEdge(onRight: Bool) -> HorizontalEdge {
        guard onRight else { return .leading }
        return verticalBarEdge ?? (map.layoutDirection == .leftToRight ? .trailing : .leading)
    }

    private func maximumSidebarWidth(_ size: CGSize) -> CGFloat {
        if size.width < 1100 { return min(380, size.width * 0.45) }
        if size.width < 1366 { return 420 }
        let limit: CGFloat = size.width >= 2560 ? 800 : size.width >= 1920 ? 600 : 500
        return min(size.width - 180, limit)
    }
    private func trackerInsets(canvas: CGRect, compact: Bool, size: CGSize) -> CGSize {
        guard map.interfaceVisible else { return .zero }
        let sidebar = min(maximumSidebarWidth(size), max(300, CGFloat(savedSidebarWidth) + sidebarDrag))
        let left = !compact && sidebarOpen ? min(sidebar, canvas.width * 0.55) : 0
        let bottom = compact && !compactLegendBounds.isNull ? canvas.maxY - compactLegendBounds.minY : 0
        return CGSize(width: min(max(0, canvas.width - 1), max(0, left)),
                      height: min(max(0, canvas.height - 1), max(0, bottom)))
    }

    private func desktopInterface(size: CGSize, insets: EdgeInsets, viewport: CGRect, rightRail: Bool) -> some View {
        let maximum = maximumSidebarWidth(size)
        let width = min(maximum, max(300, CGFloat(savedSidebarWidth) + sidebarDrag))
        let offset: CGFloat = sidebarOpen ? width : 0
        let detailWidth = min(408, max(280, size.width - offset - 32))
        let detailClearance = map.detail == nil ? 0 : detailWidth + 16
        return ZStack(alignment: .topLeading) {
            MapControlRail(scale: $mapScale, onRecenter: { recenterToken += 1 })
                .frame(maxWidth: .infinity, alignment: .trailing).padding(.top, size.height * 0.31)
            MapModeControls(edge: railEdge(onRight: rightRail), viewport: viewport,
                            preferredTop: max(0, (size.height + insets.top + insets.bottom) * 0.30 - insets.top),
                            bottomClearance: rightRail && preview.active ? desktopLegendHeight + 24 : 0,
                            onLocate: preview.active && preview.mode == .region ? { locate(compact: false) } : nil,
                            onLocatorConfig: openLocatorPanel)
                .padding(.leading, offset + 16)
                .padding(.trailing, rightRail ? 16 + 24 + 12 : 0)
            if sidebarOpen {
                DesktopSidebar(columns: width >= 700 ? 4 : width >= 400 ? 3 : 2)
                    .frame(width: width, height: size.height + insets.bottom)
                    .background { GeometryReader { proxy in Color.clear.preference(key: LayerRailBounds.self, value: [proxy.frame(in: .global)]) } }
                    .frame(height: size.height, alignment: .top)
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
                    .frame(maxWidth: min(336, max(64, size.width - 32 - (map.detail == nil ? 0 : detailWidth + 28))))
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { desktopLegendHeight = $0 }
                    .background { GeometryReader { proxy in Color.clear.preference(key: LayerRailBounds.self, value: [proxy.frame(in: .global)]) } }
                    .padding(.trailing, map.detail == nil ? 16 : detailWidth + 28).padding(.bottom, 16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            }
            DesktopFilterList(availableWidth: max(0, size.width - offset - 32 - detailClearance))
                .padding(.leading, offset + 16).padding(.bottom, 16)
                .frame(maxHeight: .infinity, alignment: .bottom)
            if map.detail != nil {
                FloatingPointDetail(width: detailWidth, maximumHeight: size.height * 0.8)
                    .padding(16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            }
        }
    }
    private func mobileInterface(size: CGSize, insets: EdgeInsets, viewport: CGRect, rightRail: Bool) -> some View {
        ZStack(alignment: .topLeading) {
            MapModeControls(edge: railEdge(onRight: rightRail), viewport: viewport,
                            preferredTop: max(0, (size.height + insets.top + insets.bottom) * 0.29 - insets.top),
                            bottomClearance: max(0, SearchMetrics.collapsedHeight + min(insets.bottom + 8, 28) - insets.bottom + 12),
                            onLocate: openLocatorPanel,
                            enabled: !showingFilters)
                .padding(.horizontal, 16)
            MobileDrawer(bottomInset: insets.bottom, viewportHeight: size.height + insets.top + insets.bottom)
                .ignoresSafeArea(.container, edges: .bottom)
        }
    }
    private func layerCanvas(trackerHUD: CGSize, appearance: MapChromePresentation) -> some View {
        ZStack {
            if preview.mode == .dial {
                DialMetalView(pack: preview.dialPack, generation: preview.dialGeneration, saved: preview.dialPose,
                              resetToken: preview.resetToken, zoomStep: preview.zoomStep, language: map.language,
                              onPose: preview.saveDialPose(_:), onPresented: preview.dialPresented(_:),
                              onError: preview.dialFailed(_:),
                              onPortal: { preview.portal(region: $0, area: $1, level: $2, map: map) },
                              onBenchmarkSwitch: { map.selectRegion($0) })
            } else {
                MapBackground(overdragged: false)
                LayerMetalView(scenes: preview.scenes, mode: preview.mode, floor: preview.floor,
                               resetToken: preview.resetToken, showsLandmarks: preview.showsLandmarks,
                               playsMotion: preview.playsMotion, normalizeElevation: preview.normalizeElevation,
                               hiddenFacilities: preview.hiddenFacilities, elevationSlice: preview.elevationSlice,
                               focusPointID: preview.focusPointID, zoomStep: preview.zoomStep, hudObstacles: layerRailBounds,
                               trackerSample: locator.binding == preview.trackerSampleBinding ? preview.trackerSample : nil,
                               trackerView: locator.trackerView, trackerHUD: trackerHUD,
                               onTrackerPreference: { locator.orbitPreference = $0 },
                               canTravel: preview.validTravel(_:),
                               onInteraction: { preview.handleInteraction($0, map: map, locator: locator) },
                               travel: preview.travel, onTravel: { portal in
                                   preview.detachLocator(locator)
                                   preview.travel(through: portal)
                               },
                               onArrival: { preview.finishTravel($0, success: $1, map: map) },
                               onPortal: { preview.portal(region: $0, area: $1, level: $2, map: map) },
                               onFloor: { floor in preview.detachLocator(locator); preview.selectFloor(floor) }, onPoint: { id in
                    preview.detachLocator(locator)
                    if let point = map.catalog.points[map.region]?.first(where: { $0.id == id }) { map.clickMarker(point) }
                })
            }
            Group {
                if preview.scenes.isEmpty && preview.failed {
                    Button(LayerPreviewState.retryLabels[map.language] ?? "Retry") { preview.load() }
                } else if preview.scenes.isEmpty && preview.loading {
                    ProgressView()
                }
            }
            .modifier(appearance)
        }
        #if DEBUG
        .overlay(alignment: .topLeading) {
            if LaunchOptions.layerFixture, let level = fixturePresentedLevel {
                Color.clear.frame(width: 1, height: 1)
                    .accessibilityElement()
                    .accessibilityIdentifier("layers.fixture.presented")
                    .accessibilityLabel(Text(verbatim: level))
                    .accessibilityValue(Text(verbatim: String(describing: locator.viewMode)))
                    .allowsHitTesting(false)
            }
        }
        #endif
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            OEMResources.cache.removeAllObjects()
            MapCoverage.releaseCache()
            Task { await DialSceneStore.bundled.clear() }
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
        let showsDetail = map.detail != nil && preview.mode == .region
        let detailHeight = proxy.size.height * 0.42
        return ZStack(alignment: .topLeading) {
            MapModeControls(edge: railEdge(onRight: rightRail), viewport: viewport,
                            preferredTop: max(0, (proxy.size.height + inset.top + inset.bottom) * 0.25 - inset.top),
                            bottomClearance: showsDetail ? detailHeight + 96 : 64,
                            onLocate: preview.mode == .region ? { locate(compact: true) } : nil,
                            onLocatorConfig: openLocatorPanel, locatorExpanded: expandingLocator,
                            onDismissLocator: { expandingLocator = false })
                .padding(.horizontal, 16)
            VStack(spacing: 8) {
                if showsDetail {
                    FloatingPointDetail(width: min(408, max(1, proxy.size.width - 32)),
                                        maximumHeight: detailHeight)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                legend(compact: true).frame(maxWidth: 256)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { compactLegendBounds = $0 }
                    .background { GeometryReader { proxy in Color.clear.preference(key: LayerRailBounds.self, value: [proxy.frame(in: .global)]) } }
            }
            .padding(.horizontal, 16).padding(.bottom, max(0, 16 - inset.bottom))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
    }

    private var presentedContent: some View {
        let sheet = rootModals.hosted(.sheet)
        let cover = rootModals.hosted(.returningCover)
        return mapContent
        .background(Color.black)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { authWindowHeight = $0 }
        .environment(map)
        .environment(preview)
        .environment(account)
        .environment(auth)
        .environment(sync)
        .environment(locator)
        .environment(notifications)
        .environment(\.locale, Locale(identifier: map.language))
        .environment(\.layoutDirection, map.layoutDirection)
        .background(Appearance(scheme: map.colorScheme).frame(width: 0, height: 0))
        .animation(OEMMotion.standard, value: map.interfaceVisible)
        .sheet(item: rootBinding(.sheet, hosted: sheet), onDismiss: { if let sheet { rootDidDismiss(sheet) } }) { _ in
            modalEnvironment(rootSheet)
        }
        .fullScreenCover(item: rootBinding(.returningCover, hosted: cover), onDismiss: { if let cover { rootDidDismiss(cover) } }) { _ in
            modalEnvironment(ReturningAuthView(regularWidth: false, availableHeight: authWindowHeight))
        }
        .onChange(of: requestedRootModal, initial: true) { synchronizeRootModal() }
        .alert(map.ui("app.error.title"), isPresented: Binding(get: { linkError != nil }, set: { if !$0 { linkError = nil } })) {
            Button(map.ui("common.close")) { linkError = nil }
        } message: { Text(linkError ?? "") }
        .onOpenURL { handleLink($0) }
        .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in if let url = activity.webpageURL { handleLink(url) } }
    }

    private func modalEnvironment<Panel: View>(_ panel: Panel) -> some View {
        panel
            .environment(map)
            .environment(preview)
            .environment(account)
            .environment(auth)
            .environment(sync)
            .environment(locator)
            .environment(notifications)
            .environment(\.locale, Locale(identifier: map.language))
            .environment(\.layoutDirection, map.layoutDirection)
            .preferredColorScheme(map.colorScheme)
    }

    @ViewBuilder private var rootSheet: some View {
        switch auth.activePresentation {
        case .returningWelcome:
            ReturningAuthView(regularWidth: horizontalSizeClass == .regular, availableHeight: authWindowHeight)
                .presentationDetents([.large])
                .presentationDragIndicator(.hidden)
                .presentationCornerRadius(34)
        case let .authSheet(step):
            AuthSheetView(step: step, regularWidth: horizontalSizeClass == .regular,
                          availableHeight: authWindowHeight, close: auth.dismiss)
                .id(auth.flowID)
        case .profile:
            AppPanels(panel: .account).interactiveDismissDisabled(account.busy)
        case nil:
            if let panel = map.panel, panel != .account {
                AppPanels(panel: panel).id(panel)
            }
        }
    }

    private var requestedRootModal: RootModal.Request? {
        if auth.activePresentation == .returningWelcome, horizontalSizeClass != .regular {
            return .returningCover(auth.presentationToken)
        }
        if auth.activePresentation != nil { return .authSheet(auth.presentationToken) }
        if let panel = map.panel, panel != .account { return .panel }
        return nil
    }

    private func rootBinding(_ kind: RootModal.Kind, hosted: RootModal?) -> Binding<RootModal?> {
        Binding(get: { rootModals.active?.request.kind == kind ? rootModals.active : nil },
                set: { if $0 == nil, let hosted { dismissRootModal(hosted) } })
    }

    private func synchronizeRootModal() {
        rootModals.synchronize(with: requestedRootModal)
    }

    private func dismissRootModal(_ modal: RootModal) {
        guard rootModals.beginDismissal(modal) else { return }
        guard requestedRootModal == modal.request else { return }
        if modal.request == .panel { map.panel = nil }
        else { auth.dismiss() }
    }

    private func rootDidDismiss(_ modal: RootModal) {
        dismissRootModal(modal)
        guard rootModals.finishDismissal(modal) else { return }
        synchronizeRootModal()
    }

    private func handleLink(_ url: URL) {
        guard !offlinePanelFixture else { return }
        if url.scheme == "com.terraonline.oemios", url.host == "auth", url.path == "/callback" { return }
        if let token = AppLink.passwordResetToken(url.absoluteString) {
            map.panel = nil
            auth.openReset(token: token)
            return
        }
        guard let destination = AppLink.resolve(url, catalog: map.catalog, defaultRegion: map.region) else {
            linkError = map.ui("app.link.invalid")
            return
        }
        if let language = destination.language, Localization.bundled.catalogs[language] != nil { map.language = language }
        for filter in destination.filters ?? [] { map.setSelected(filter, selected: true) }
        preview.close()
        auth.dismiss()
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

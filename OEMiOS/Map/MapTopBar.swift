import SwiftUI

struct MapTopBar: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(MapState.self) private var map
    @Environment(NotificationsState.self) private var notifications
    @State private var expanded = false

    private let actions = [
        TopBarAction(asset: "login", label: "headbar.auth", panel: .account),
        TopBarAction(asset: "hideUI", label: "headbar.hideUI"),
        TopBarAction(asset: "group", label: "headbar.notification", panel: .notifications),
        TopBarAction(asset: "darkmode", label: "headbar.darkmode"),
        TopBarAction(asset: "i18n", label: "headbar.language", panel: .language),
        TopBarAction(asset: "announce", label: "headbar.announcement", panel: .announcements),
        TopBarAction(asset: "settings", label: "headbar.settings", panel: .settings),
    ]

    var body: some View {
        Group {
        if !map.interfaceVisible {
            Button { withAnimation(OEMMotion.standard) { map.interfaceVisible = true } } label: {
                OEMAssetImage(name: "hideUI", template: true).scaledToFit().frame(width: 28, height: 28)
                    .foregroundStyle(OEMPalette.accent).frame(width: 48, height: 48)
            }.buttonStyle(.plain).oemGlass(in: Circle(), interactive: true).accessibilityLabel(map.ui("app.map.show"))
        } else if horizontalSizeClass == .regular {
            desktopBar
        } else {
            mobileBar
        }
        }
    }

    private var desktopBar: some View {
        HStack(spacing: 8) {
            ForEach(actions) { action in
                TopBarButton(action: action, size: 40)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .oemGlass(in: Capsule(), interactive: true, tint: .black.opacity(0.14))
        .shadow(color: OEMPalette.panelShadow, radius: 8, y: 3)
    }

    private var mobileBar: some View {
        OEMGlassEffectContainer(spacing: 8) {
            if expanded {
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(48), spacing: 4), count: 3), spacing: 4) {
                    ForEach(Array(actions.prefix(2))) { action in
                        TopBarButton(action: action, size: 48)
                    }
                    mobileToggle
                    ForEach(Array(actions.dropFirst(2))) { action in
                        TopBarButton(action: action, size: 48)
                    }
                }
                .padding(12)
                .frame(width: 176)
                .oemGlass(in: RoundedRectangle(cornerRadius: 36), interactive: true, tint: .black.opacity(0.06), clear: true, softening: 0.18)
                .shadow(color: OEMPalette.panelShadow, radius: 8, y: 3)
                .background(OutsideTap(active: true) { withAnimation(OEMMotion.standard) { expanded = false } })
            } else {
                mobileToggle.modifier(MobileMapControlShell())
                    .overlay(alignment: .topTrailing) {
                        if notifications.unread.total > 0 { Circle().fill(OEMPalette.accent).frame(width: 9, height: 9).offset(x: -3, y: 3).allowsHitTesting(false) }
                    }
            }
        }
    }

    private var mobileToggle: some View {
        Button {
            withAnimation(OEMMotion.standard) { expanded.toggle() }
        } label: {
            OEMAssetImage(name: "close", template: true)
                .foregroundStyle(expanded ? OEMPalette.accent : OEMPalette.paper)
                .scaledToFit().frame(width: expanded ? 32 : MobileMapControlMetrics.toolbarIcon, height: expanded ? 32 : MobileMapControlMetrics.toolbarIcon)
                .shadow(color: .black.opacity(0.55), radius: 1, y: 1)
                .rotationEffect(.degrees(expanded ? 0 : 135))
                .frame(width: expanded ? 48 : MobileMapControlMetrics.diameter, height: expanded ? 48 : MobileMapControlMetrics.diameter)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(expanded ? map.ui("app.map.collapseTools") : map.ui("app.map.expandTools"))
    }

}

// Floating toolbar shell and hit diameter.
enum MobileMapControlMetrics {
    static let diameter: CGFloat = 56
    static let toolbarIcon: CGFloat = 28
}

struct MobileMapControlShell: ViewModifier {
    func body(content: Content) -> some View {
        content
            .frame(width: MobileMapControlMetrics.diameter, height: MobileMapControlMetrics.diameter)
            .oemGlass(in: Circle(), interactive: true, tint: .black.opacity(0.06), clear: true, softening: 0.18)
            .shadow(color: OEMPalette.panelShadow, radius: 8, y: 3)
    }
}

private struct TopBarAction: Identifiable {
    let asset: String
    let label: String
    var panel: AppPanel? = nil
    var id: String { asset }
}

private struct TopBarButton: View {
    @Environment(MapState.self) private var map
    @Environment(NotificationsState.self) private var notifications
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false
    @State private var themeAngle = 0.0
    let action: TopBarAction
    let size: CGFloat

    var body: some View {
        Button {
            if action.asset == "darkmode" {
                map.theme = scheme == .dark ? "light" : "dark"
            } else {
                withAnimation(OEMMotion.standard) {
                    if action.asset == "hideUI" { map.interfaceVisible = false }
                    else { map.panel = action.panel }
                }
            }
        } label: {
            OEMAssetImage(name: action.asset, template: true)
                .foregroundStyle(hovered ? OEMPalette.accent : scheme == .dark ? Color(red: 242 / 255, green: 242 / 255, blue: 235 / 255) : OEMPalette.paper)
                .scaledToFit()
                .frame(width: 32, height: 32)
                .shadow(color: .black.opacity(0.6), radius: 2.5)
                .rotation3DEffect(.degrees(themeAngle), axis: (x: 2, y: 1, z: 0))
                .frame(width: size, height: size)

        }
        .overlay(alignment: .topTrailing) {
            if action.asset == "group", notifications.unread.total > 0 {
                Text(notifications.unread.total > 99 ? "99+" : String(notifications.unread.total))
                    .font(.system(size: 9, weight: .bold)).foregroundStyle(OEMPalette.ink)
                    .padding(3).background(OEMPalette.accent, in: Capsule()).allowsHitTesting(false)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(map.ui(action.label))
        .help(map.ui(action.label))
        .onHover { hovered = $0 }
        .onAppear { if action.asset == "darkmode" { themeAngle = (map.colorScheme ?? scheme) == .dark ? 180 : 0 } }
        .onChange(of: scheme) { _, value in
            guard action.asset == "darkmode" else { return }
            DispatchQueue.main.async {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.45)) {
                    themeAngle = value == .dark ? 180 : 0
                }
            }
        }
    }
}

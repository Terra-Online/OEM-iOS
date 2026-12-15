import SwiftUI

struct MapTopBar: View {
    let preferredScheme: ColorScheme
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
                let compact = horizontalSizeClass != .regular
                let diameter = compact ? RailMetrics.width : 48
                Button { withAnimation(OEMMotion.standard) { map.interfaceVisible = true } } label: {
                    OEMAssetImage(name: "hideUI", template: true).scaledToFit().frame(width: 28, height: 28)
                        .foregroundStyle(compact ? Color.white : OEMPalette.accent)
                        .shadow(color: compact ? OEMPalette.panelShadow : .clear, radius: 1.5, y: 0.75)
                        .frame(width: diameter, height: diameter).contentShape(Circle())
                }
                .buttonStyle(.plain)
                .oemGlass(in: Circle(), interactive: true, tint: compact ? toolTint : nil, clear: compact)
                .accessibilityLabel(map.ui("app.map.show"))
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
                TopBarButton(action: action, compact: false, preferredScheme: preferredScheme)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .oemGlass(in: Capsule(), interactive: true, tint: .black.opacity(0.14))
        .shadow(color: OEMPalette.panelShadow, radius: 8, y: 3)
    }

    private let toolTint = Color.black.opacity(0.26)

    private var mobileBar: some View {
        // Keep one toggle mounted so the original circular cutout rotates between + and ×.
        Grid(horizontalSpacing: 0, verticalSpacing: 0) {
            GridRow {
                if expanded { toolButtons(actions.prefix(2)) }
                Button {
                    withAnimation(OEMMotion.standard) { expanded.toggle() }
                } label: {
                    OEMAssetImage(name: "close", template: true)
                        .scaledToFit().frame(width: 24, height: 24)
                        .foregroundStyle(.white)
                        .rotationEffect(.degrees(expanded ? 0 : 135))
                        .frame(width: RailMetrics.width, height: RailMetrics.width)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("map.tool.toggle")
                .accessibilityLabel(map.ui(expanded ? "app.map.collapseTools" : "app.map.expandTools"))
            }
            if expanded {
                GridRow { toolButtons(actions.dropFirst(2).prefix(3)) }
                GridRow { toolButtons(actions.dropFirst(5)) }
            }
        }
        // Keep the glyph edges legible across both shaded terrain and bright markers.
        .shadow(color: .black.opacity(0.60), radius: 1.25)
        .shadow(color: .black.opacity(0.24), radius: 1.5, y: 0.75)
        .padding(expanded ? 6 : 0)
        .background {
            // Keep accessibility and hit testing on the eight individual buttons.
            Color.clear
                .oemGlass(in: RoundedRectangle(cornerRadius: expanded ? 28 : RailMetrics.width / 2, style: .circular),
                          tint: toolTint, clear: true)
                .shadow(color: .black.opacity(expanded ? 0.22 : 0.14), radius: expanded ? 7 : 3, y: expanded ? 3 : 1.5)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .overlay(alignment: .topTrailing) {
            if !expanded && notifications.unread.total > 0 {
                Circle().fill(OEMPalette.accent).frame(width: 9, height: 9)
                    .offset(x: -1, y: 1).allowsHitTesting(false)
            }
        }
        .background(OutsideTap(active: expanded) { withAnimation(OEMMotion.standard) { expanded = false } })
    }

    private func toolButtons(_ items: ArraySlice<TopBarAction>) -> some View {
        ForEach(items) { action in
            TopBarButton(action: action, compact: true, preferredScheme: preferredScheme)
        }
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
    @Environment(AccountState.self) private var account
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false
    @State private var themeAngle = 0.0
    let action: TopBarAction
    let compact: Bool
    let preferredScheme: ColorScheme

    private var label: String {
        if action.panel == .account, account.user != nil { return map.ui("headbar.profile") }
        if action.asset == "darkmode", preferredScheme == .dark { return map.ui("headbar.lightmode") }
        return map.ui(action.label)
    }

    var body: some View {
        let size: CGFloat = compact ? RailMetrics.width : 40
        let icon: CGFloat = compact ? (action.asset == "login" ? 24 : 28) : 32
        let desktopInk = scheme == .dark ? Color(red: 242 / 255, green: 242 / 255, blue: 235 / 255) : OEMPalette.paper
        let desktopColor = hovered ? OEMPalette.accent : desktopInk
        Button {
            if action.asset == "darkmode" {
                map.theme = preferredScheme == .dark ? "light" : "dark"
            } else {
                withAnimation(OEMMotion.standard) {
                    if action.asset == "hideUI" { map.interfaceVisible = false }
                    else { map.panel = action.panel }
                }
            }
        } label: {
            OEMAssetImage(name: action.asset, template: true)
                .foregroundStyle(compact ? Color.white : desktopColor)
                .scaledToFit().frame(width: icon, height: icon)
                .rotation3DEffect(.degrees(themeAngle), axis: (x: 2, y: 1, z: 0))
                .shadow(color: compact ? .clear : .black.opacity(0.6), radius: 2.5)
                .frame(width: size, height: size)
                .contentShape(Rectangle())
        }
        .overlay(alignment: .topTrailing) {
            if action.asset == "group", notifications.unread.total > 0 {
                Text(notifications.unread.total > 99 ? "99+" : String(notifications.unread.total))
                    .font(.system(size: 9, weight: .bold)).foregroundStyle(OEMPalette.ink)
                    .padding(3).background(OEMPalette.accent, in: Capsule()).allowsHitTesting(false)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityIdentifier("map.tool." + action.id)
        .help(label)
        .onHover { hovered = $0 }
        .onAppear { if action.asset == "darkmode" { themeAngle = preferredScheme == .dark ? 180 : 0 } }
        .onChange(of: preferredScheme) { _, value in
            guard action.asset == "darkmode" else { return }
            DispatchQueue.main.async {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.45)) {
                    themeAngle = value == .dark ? 180 : 0
                }
            }
        }
    }
}

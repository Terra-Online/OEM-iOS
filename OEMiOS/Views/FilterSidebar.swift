import SwiftUI

struct FilterSidebar: View {
    let close: () -> Void
    @Environment(MapState.self) private var map

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 8.8) {
                // Main-map point search must not hide category choices on
                // this independent filter page.
                SidebarContent(columns: 3, query: "")
                AccountCard()
            }
            // The NEW badge extends above its category; keep its shadow inside
            // the resting content area while allowing scrolling beneath the bar.
            .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 16)
        }
        .scrollDismissesKeyboard(.interactively)
        .scrollClipDisabled()
        .nativeScrollEdges(edges: .top)
        .nativeScrollBar(edge: .top) {
            HStack(spacing: 12) {
                Text(OEMType.text(map.ui("markFilter.title"), size: 20, locale: map.language))
                Spacer(minLength: 0)
                FilterSidebarButton(showingFilters: true, action: close)
            }
            .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(OEMPalette.text)
        .background { Color(uiColor: .systemGroupedBackground).ignoresSafeArea() }
    }
}

struct FilterSidebarButton: View {
    let showingFilters: Bool
    let action: () -> Void
    @Environment(MapState.self) private var map

    var body: some View {
        Button(action: action) {
            Image(systemName: showingFilters ? "xmark" : "line.3.horizontal")
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(Color(uiColor: RailMetrics.normalInk))
                .frame(width: RailMetrics.width, height: RailMetrics.width)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .oemGlass(in: Circle(), interactive: true)
        .accessibilityLabel(map.ui(showingFilters ? "common.close" : "markFilter.title"))
    }
}

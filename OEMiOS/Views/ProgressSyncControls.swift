import SwiftUI

struct ProgressSyncControls: View {
    @Environment(MapState.self) private var map
    @Environment(AccountState.self) private var account
    @Environment(ProgressSync.self) private var sync
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button { Task { await sync.synchronize(map: map, account: account) } } label: {
                HStack {
                    Text(map.ui("sync.now"))
                    Spacer()
                    if sync.busy { ProgressView().controlSize(.small) }
                }.padding(12).background(OEMPalette.selection, in: RoundedRectangle(cornerRadius: 3))
            }.disabled(sync.busy || account.user == nil || account.user?.needsProfileSetup == true)
            if let conflict = sync.conflict {
                VStack(alignment: .leading, spacing: 12) {
                    Text(map.ui("sync.conflict.title")).font(OEMType.body(map.language, size: 18))
                    HStack(alignment: .top, spacing: 12) {
                        sourceCard(map.ui("sync.conflict.local"), snapshot: conflict.local)
                        sourceCard(remoteLabel(conflict), snapshot: conflict.remote)
                    }
                    if let date = conflict.remoteUpdatedAt {
                        Text(map.ui("sync.conflict.updatedAt") + ": " + Date(timeIntervalSince1970: Double(date) / 1000).formatted(date: .abbreviated, time: .shortened))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    choice(.local, map.ui("sync.conflict.keepA", ["label": map.ui("sync.conflict.local")]))
                    choice(.cloud, map.ui("sync.conflict.keepB", ["label": remoteLabel(conflict)]))
                    choice(.merge, map.ui("sync.conflict.merge", ["count": String(conflict.mergedCount)]))
                }.padding(12).background(OEMPalette.selection.opacity(0.6), in: RoundedRectangle(cornerRadius: 3))
            }
            if !sync.status.isEmpty { Text(sync.status).font(.footnote).foregroundStyle(sync.error == nil ? OEMPalette.text : .red) }
            if sync.error != nil && sync.conflict == nil {
                Button(map.ui("sync.now")) { Task { await sync.synchronize(map: map, account: account) } }.disabled(sync.busy)
            }
            Button(map.ui("idcard.profile.importOfficial")) { Task { await sync.importOfficial(map: map, account: account) } }
                .disabled(sync.busy || account.user == nil || account.user?.needsProfileSetup == true)
        }.buttonStyle(.plain).foregroundStyle(OEMPalette.text)
    }
    private func remoteLabel(_ conflict: ProgressSync.Conflict) -> String {
        map.ui(conflict.source == .official ? "sync.conflict.official" : "sync.conflict.oemDb")
    }
    private func sourceCard(_ label: String, snapshot: ProgressSync.Snapshot) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(OEMType.body(map.language, size: 16))
            Text(map.ui("sync.conflict.total") + ": " + String(snapshot.points.count)).font(.caption)
            Text((map.messages.game["markerType.category.archives"] ?? "Archives") + ": " + String(snapshot.archives.count)).font(.caption)
            ForEach(map.catalog.regions.keys.sorted(), id: \.self) { region in
                let count = (map.catalog.points[region] ?? []).filter { snapshot.points.contains($0.id) }.count
                let code = ["Valley_4": "VL", "Wuling": "WL", "Dijiang": "DJ", "Weekraid_1": "ES"][region] ?? region
                Text((map.messages.region[code + ".main"] ?? region) + ": " + String(count)).font(.caption2).foregroundStyle(.secondary)
            }
        }.frame(maxWidth: .infinity, alignment: .topLeading)
    }
    private func choice(_ value: ProgressSync.Choice, _ label: String) -> some View {
        Button { Task { await sync.resolve(value, map: map, account: account) } } label: {
            Text(label).frame(maxWidth: .infinity, alignment: .leading).padding(10)
                .background(OEMPalette.panel, in: RoundedRectangle(cornerRadius: 3))
                .overlay(alignment: .leading) { Rectangle().fill(value == .merge ? OEMPalette.accent : OEMPalette.muted).frame(width: 3) }
        }.disabled(sync.busy)
    }
}

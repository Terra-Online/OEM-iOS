import SwiftUI

struct ProgressSyncControls: View {
    @Environment(MapState.self) private var map
    @Environment(AccountState.self) private var account
    @Environment(LocatorState.self) private var locator
    @Environment(ProgressSync.self) private var sync

    var body: some View {
        Section {
            Toggle(map.ui("app.sync.automatic"), isOn: Binding(
                get: { sync.automaticSync(for: account) },
                set: { sync.setAutomaticSync($0, map: map, account: account) }
            ))
            .disabled(!canSync)
            Button {
                Task { await sync.synchronize(map: map, account: account) }
            } label: {
                HStack {
                    Label(map.ui("sync.now"), systemImage: "arrow.clockwise")
                    Spacer()
                    if sync.busy { ProgressView().controlSize(.small) }
                }
            }
            .disabled(!canSync || sync.busy || sync.conflict != nil)
            Button {
                Task { await sync.importOfficial(map: map, account: account, locator: locator) }
            } label: {
                Label(map.ui("idcard.profile.importOfficial"), systemImage: "square.and.arrow.down")
            }
            .disabled(!canSync || sync.busy)
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if !sync.status.isEmpty {
                    Text(sync.status).foregroundStyle(sync.error == nil ? Color.secondary : Color.red)
                }
                if let date = sync.lastSyncedAt {
                    LabeledContent(map.ui("app.sync.lastSynced"), value: relativeTime(date))
                }
            }
        }
        #if DEBUG
        .id("progress-sync")
        #endif

        if let conflict = sync.conflict {
            let local = map.ui("sync.conflict.local")
            let remote = map.ui(conflict.source == .official ? "sync.conflict.official" : "sync.conflict.oemDb")
            Section(map.ui("sync.conflict.title")) {
                summary(local, snapshot: conflict.local)
                summary(remote, snapshot: conflict.remote)
                if let date = conflict.remoteUpdatedAt {
                    LabeledContent(map.ui("sync.conflict.updatedAt"),
                                   value: relativeTime(Date(timeIntervalSince1970: Double(date) / 1000)))
                }
                DisclosureGroup(map.ui("sync.conflict.region")) {
                    ForEach(map.catalog.regions.keys.sorted(), id: \.self) { region in
                        let points = map.catalog.points[region] ?? []
                        let localCount = points.filter { conflict.local.points.contains($0.id) }.count
                        let remoteCount = points.filter { conflict.remote.points.contains($0.id) }.count
                        let code = ["Valley_4": "VL", "Wuling": "WL", "Dijiang": "DJ", "Weekraid_1": "ES"][region] ?? region
                        VStack(alignment: .leading, spacing: 4) {
                            Text(map.messages.region[code + ".main"] ?? region)
                            count(local, localCount)
                            count(remote, remoteCount)
                        }
                    }
                }
                choice(.merge, map.ui("sync.conflict.merge", ["count": String(conflict.mergedCount)]))
                choice(.local, map.ui("sync.conflict.keepA", ["label": local]))
                choice(.cloud, map.ui("sync.conflict.keepB", ["label": remote]))
            }
            #if DEBUG
            .id("progress-conflict")
            #endif
        }
    }

    private var canSync: Bool { account.user?.needsProfileSetup == false }

    private func relativeTime(_ date: Date) -> String {
        var now = Date()
        #if DEBUG
        if LaunchOptions.stage5Panel != nil { now = LaunchOptions.fixtureNow }
        #endif
        return NotificationFormatting.formatRelativeTime(from: date, now: now, locale: map.language)
    }

    private func count(_ label: String, _ value: Int) -> some View {
        LabeledContent(label, value: value.formatted(.number.locale(Locale(identifier: map.language))))
            .monospacedDigit()
    }

    private func summary(_ label: String, snapshot: ProgressSync.Snapshot) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.headline)
            count(map.ui("sync.conflict.total"), snapshot.points.count)
            count(map.messages.game["markerType.category.archives"] ?? "Archives", snapshot.archives.count)
        }
    }

    private func choice(_ value: ProgressSync.Choice, _ label: String) -> some View {
        Button(label) { Task { await sync.resolve(value, map: map, account: account) } }
            .disabled(!canSync || sync.busy)
    }
}

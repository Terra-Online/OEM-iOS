import SwiftUI

struct NotificationsPanel: View {
    @Environment(AccountState.self) private var account
    @Environment(MapState.self) private var map
    @Environment(NotificationsState.self) private var notifications
    @State private var category = "system"
    @State private var expanded = Set<String>()
    var body: some View {
        let expected = account.sessionID
        let currentCategory = category
        List {
            if account.user == nil {
                Button(map.ui("notification.guest", ["account": map.ui("notification.account")])) { map.panel = .account }
            } else {
                Picker(map.ui("notification.title"), selection: $category) {
                    Text(map.ui("notification.tabs.system") + " (\(notifications.unread.system))").tag("system")
                    Text(map.ui("notification.tabs.community") + " (\(notifications.unread.community))").tag("community")
                }.pickerStyle(.segmented)
                Button(map.ui("notification.markAllRead")) {
                    Task { await notifications.markRead(ids: nil, category: currentCategory, account: account, expected: expected) }
                }.disabled((category == "system" ? notifications.unread.system : notifications.unread.community) == 0)
                ForEach(notifications.items) { item in
                    if item.isMultiMsg == true, let children = item.messages, !children.isEmpty {
                        DisclosureGroup(isExpanded: Binding(get: { expanded.contains(item.id) }, set: { if $0 { expanded.insert(item.id) } else { expanded.remove(item.id) } })) {
                            ForEach(children) { row($0) }
                        } label: { content(item) }
                        .onAppear { if item.readAt == nil { notifications.markVisible(item.id, account: account, expected: expected) } }
                    } else { row(item) }
                }
                if notifications.loading { ProgressView() }
                else if notifications.nextCursor != nil {
                    Button(map.ui("notification.loadMore")) { Task { await notifications.load(category: currentCategory, more: true, account: account, expected: expected) } }
                } else if notifications.items.isEmpty {
                    Text(map.ui(notifications.error == nil ? "notification.empty" : "notification.loadError"))
                }
            }
            Section(map.ui("notification.support")) {
                Link("Discord", destination: URL(string: "https://discord.gg/SJCEjH9hmr")!)
                Link("GitHub", destination: URL(string: "https://github.com/Terra-Online/Atlos/issues")!)
            }
        }.navigationTitle(map.ui("notification.title"))
            .task(id: currentCategory + expected.uuidString) {
                guard expected == account.sessionID, !Task.isCancelled else { return }
                expanded = []
                await notifications.load(category: currentCategory, account: account, expected: expected)
            }
            .refreshable { await notifications.load(category: currentCategory, account: account, expected: expected) }
    }
    private func row(_ item: OEMAPI.Notification) -> some View {
        let expected = account.sessionID
        let currentCategory = item.category
        return Button {
            guard expected == account.sessionID else { return }
            Task { await notifications.markRead(ids: [item.id], category: currentCategory, account: account, expected: expected) }
            guard let marker = item.target.markerId else { return }
            let kind = item.payload?.kind ?? (item.category == "community" ? "comment" : "")
            let target = (item.target.submissionId ?? item.target.parentSubmissionId).flatMap { id in
                ContentTarget.Kind(rawValue: kind).map { ContentTarget(kind: $0, id: id, snapshotID: item.target.snapshotId ?? item.payload?.snapshotId) }
            }
            if map.openMarker(marker, content: target) { map.panel = nil }
        } label: { content(item) }
        .buttonStyle(.plain)
        .onAppear { if item.readAt == nil { notifications.markVisible(item.id, account: account, expected: expected) } }
    }
    private func content(_ item: OEMAPI.Notification) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Circle().fill(item.readAt == nil ? OEMPalette.accent : .clear).frame(width: 6, height: 6).padding(.top, 6)
            VStack(alignment: .leading, spacing: 6) {
                OEMRichText(html: message(item))
                Text(item.createdAt).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
    private func message(_ item: OEMAPI.Notification) -> String {
        let names = ["system.submission.approved": "approved", "system.submission.needs_review": "needsReview", "system.remove_request.resolved": "removeResolved", "community.comment.reply": "reply", "community.comment.vote": "vote"]
        let name = item.isMultiMsg == true ? "multiple" : names[item.type] ?? "needsReview"
        let kind = item.payload?.kind ?? "submission"
        let subject = map.ui("notification.subject." + kind)
        let type = item.target.poiType ?? map.catalog.points.values.joined().first(where: { $0.id == item.target.markerId })?.type
        let point = map.catalog.items.first(where: { $0.id == type }).map { map.title($0) } ?? ""
        return map.ui("notification.types." + name, ["kind": kind, "subject": subject, "subjectCap": subject.prefix(1).uppercased(with: Locale(identifier: map.language)) + subject.dropFirst(), "point": point, "hasPoint": point.isEmpty ? "no" : "yes", "count": String(max(1, item.payload?.messageCount ?? item.messages?.count ?? 1))])
    }
}

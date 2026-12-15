import SwiftUI

struct NotificationsPanel: View {
    let close: () -> Void

    @Environment(AccountState.self) private var account
    @Environment(AuthFlowCoordinator.self) private var auth
    @Environment(MapState.self) private var map
    @Environment(NotificationsState.self) private var notifications
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var expanded: Set<String> = []
    @State private var visibility = NotificationVisibility()
    @Namespace private var listSpace

    private var isGuest: Bool {
        #if DEBUG
        if let fixture = notifications.fixtureMode { return fixture == .guest }
        #endif
        return account.user == nil
    }

    private var observesVisibility: Bool {
        scenePhase == .active && !isGuest && !notifications.suspended && !notifications.markingAll
    }

    var body: some View {
        let expected = account.sessionID
        NavigationStack {
            VStack(spacing: 0) {
                tabs
                GeometryReader { proxy in
                    let bounds = CGRect(origin: .zero, size: proxy.size)
                    inboxList(expected: expected)
                        .coordinateSpace(name: listSpace)
                        .onPreferenceChange(NotificationFrames.self) { next in
                            visibility.frames = next
                            updateVisibility(next, viewport: bounds, expected: expected)
                        }
                        .onChange(of: bounds) { _, next in
                            visibility.reset()
                            updateVisibility(visibility.frames, viewport: next, expected: expected)
                        }
                        .onChange(of: observesVisibility) { _, active in
                            if active { updateVisibility(visibility.frames, viewport: bounds, expected: expected) }
                            else { visibility.reset() }
                        }
                }
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle(map.ui("notification.title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        Task { await notifications.markAllRead(account: account, expected: expected) }
                    } label: {
                        if notifications.markingAll { ProgressView() }
                        else { Image(systemName: "checkmark.circle") }
                    }
                    .accessibilityLabel(map.ui("notification.markAllRead"))
                    .disabled(isGuest || notifications.unread.total == 0 || notifications.markingAll)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    PanelCloseButton(label: map.ui("common.close"), action: close)
                }
            }
        }
        .task(id: expected) {
            await notifications.syncAndLoad(account: account, expected: expected)
            #if DEBUG
            if notifications.fixtureMode == .expanded {
                expanded = Set(NotificationCardGrouping.groupCards(notifications.items)
                    .filter { $0.item.isMultiMsg == true }.map(\.id))
            }
            #endif
        }
        .onChange(of: expected) {
            visibility.reset()
            visibility.frames = [:]
            expanded = []
        }
        .onDisappear { visibility.reset() }
    }

    private var tabs: some View {
        Picker(map.ui("notification.title"), selection: Binding(
            get: { notifications.category },
            set: { next in
                visibility.reset()
                visibility.frames = [:]
                notifications.category = next
            }
        )) {
            ForEach(NotificationCategory.allCases) { category in
                let label = map.ui("notification.tabs." + category.rawValue)
                let count = category == .community ? notifications.unread.community : notifications.unread.system
                Text(count > 0 ? "\(label) (\(count))" : label).tag(category)
            }
        }
        .pickerStyle(.segmented)
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
    }

    private func inboxList(expected: UUID) -> some View {
        let category = notifications.category
        let cards = NotificationCardGrouping.groupCards(notifications.items)
        return List {
            if isGuest {
                ContentUnavailableView {
                    Label(map.ui("notification.title"), systemImage: "bell.badge")
                } description: {
                    Text(map.ui("notification.guest", ["account": map.ui("notification.account")]))
                } actions: {
                    Button(map.ui("notification.account")) {
                        map.panel = nil
                        auth.openAccount()
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else if cards.isEmpty {
                if notifications.loading {
                    ProgressView(map.ui("common.loading"))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                } else if notifications.error != nil {
                    ContentUnavailableView {
                        Label(map.ui("notification.loadError"), systemImage: "exclamationmark.circle")
                    } actions: {
                        Button(map.ui("userHub.retry")) {
                            Task { await notifications.load(category: category.rawValue, account: account, expected: expected) }
                        }
                        .buttonStyle(.bordered)
                    }
                } else {
                    ContentUnavailableView(map.ui("notification.empty"), systemImage: "bell.slash")
                }
            } else {
                Section {
                    ForEach(cards) { card in
                        cardRow(card, expected: expected)
                    }
                }
            }
            if !isGuest, let cursor = notifications.nextCursor, notifications.error == nil || notifications.appendFailed {
                pagination(category: category, cursor: cursor, expected: expected)
            } else if !isGuest, !cards.isEmpty, notifications.error != nil {
                Button(map.ui("userHub.retry")) {
                    Task { await notifications.load(category: category.rawValue, account: account, expected: expected) }
                }
            }
            SupportChannelsSection()
        }
        .listStyle(.insetGrouped)
        .softScrollEdges(edges: .top)
        .id(category)
        .refreshable { await notifications.syncAndLoad(account: account, expected: expected) }
    }

    private func pagination(category: NotificationCategory, cursor: String, expected: UUID) -> some View {
        VStack {
            if notifications.loadingMore {
                ProgressView(map.ui("notification.loadMore"))
            } else {
                Button(map.ui(notifications.error == nil ? "notification.loadMore" : "userHub.retry")) {
                    Task { await notifications.load(category: category.rawValue, more: true, account: account, expected: expected) }
                }
            }
        }
        .frame(maxWidth: .infinity)
        .task(id: notifications.loading ? nil : cursor) {
            guard !notifications.loading, notifications.error == nil else { return }
            await notifications.load(category: category.rawValue, more: true, account: account, expected: expected)
        }
    }

    private func cardRow(_ card: NotificationCardItem, expected: UUID) -> some View {
        let item = card.item
        let expanded = expanded.contains(card.id)
        let message = formatted(item)
        return HStack(alignment: .top, spacing: 12) {
            badgeView(for: item)
            VStack(alignment: .leading, spacing: 10) {
                if item.isMultiMsg == true {
                    Button {
                        consume(card, expected: expected)
                        visibility.reset()
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                            if expanded { self.expanded.remove(card.id) }
                            else { self.expanded.insert(card.id) }
                        }
                    } label: {
                        headerLabel(item, message: message, chevron: "chevron.down", rotated: expanded)
                    }
                    .buttonStyle(.plain)
                } else if message.canNavigateSubject {
                    Button {
                        consume(card, expected: expected)
                        openMarker(item)
                    } label: {
                        headerLabel(item, message: message, chevron: "chevron.right")
                    }
                    .buttonStyle(.plain)
                } else {
                    headerLabel(item, message: message)
                        .environment(\.openURL, OpenURLAction { url in
                            guard url == message.feedbackURL else { return .discarded }
                            consume(card, expected: expected)
                            return .systemAction
                        })
                }

                if item.isMultiMsg == true, expanded {
                    VStack(alignment: .leading, spacing: 0) {
                        if let children = item.messages, !children.isEmpty {
                            ForEach(Array(children.enumerated()), id: \.element.id) { index, child in
                                if index > 0 {
                                    Divider().padding(.leading, 12)
                                }
                                childRow(child, card: card, expected: expected)
                            }
                        } else {
                            Text(map.ui("notification.noDetails"))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 10)
                        }
                    }
                    .background(Color(uiColor: .tertiarySystemFill),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 4)
        .background {
            if item.readAt == nil {
                GeometryReader { proxy in
                    Color.clear.preference(key: NotificationFrames.self, value: [card.id: proxy.frame(in: .named(listSpace))])
                }
            }
        }
        .swipeActions(edge: .trailing) {
            if item.readAt == nil {
                Button {
                    consume(card, expected: expected)
                } label: {
                    Label(map.ui("app.notification.markRead"), systemImage: "checkmark")
                }
                .tint(.blue)
                .disabled(notifications.markingAll)
            }
        }
    }

    private func badgeView(for item: OEMAPI.Notification) -> some View {
        let (symbol, tint, size) = badge(for: item.type)
        return Image(systemName: symbol)
            .resizable()
            .scaledToFit()
            .fontWeight(.semibold)
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .frame(width: 32, height: 32)
            .background(tint.opacity(0.14), in: Circle())
            .overlay(alignment: .topLeading) {
                if item.readAt == nil {
                    Circle()
                        .fill(Color.blue)
                        .frame(width: 9, height: 9)
                        .overlay {
                            Circle().stroke(Color(uiColor: .secondarySystemGroupedBackground), lineWidth: 1.75)
                        }
                        .offset(x: -1, y: -1)
                }
            }
            .accessibilityHidden(true)
    }

    private func headerLabel(_ item: OEMAPI.Notification, message: FormattedNotification,
                             chevron: String? = nil, rotated: Bool = false) -> some View {
        HStack(alignment: .top, spacing: 8) {
            messageLabel(item, message: message, isChild: false)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let chevron {
                let image = Image(systemName: chevron)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(chevron == "chevron.down" ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
                    .padding(.top, 3)
                    .accessibilityHidden(true)
                if chevron == "chevron.down" {
                    image.rotationEffect(.degrees(rotated ? 180 : 0))
                } else {
                    image.flipsForRightToLeftLayoutDirection(true)
                }
            } else if let url = message.feedbackURL {
                Link(destination: url) {
                    Image(systemName: "arrow.up.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .flipsForRightToLeftLayoutDirection(true)
                        .padding(.top, 3)
                }
                .accessibilityLabel(message.segments.first { $0.role == .replyLink(url) }?.text ?? url.host() ?? "Discord")
            }
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func childRow(_ child: OEMAPI.Notification, card: NotificationCardItem, expected: UUID) -> some View {
        let content = messageLabel(child, message: formatted(child), isChild: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        if child.target.markerId != nil {
            Button {
                consume(card, expected: expected)
                openMarker(child)
            } label: {
                HStack(alignment: .top, spacing: 8) {
                    content
                    Image(systemName: "chevron.right")
                        .flipsForRightToLeftLayoutDirection(true)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .padding(.top, 3)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else {
            content
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
        }
    }

    private func messageLabel(_ item: OEMAPI.Notification, message: FormattedNotification, isChild: Bool) -> some View {
        VStack(alignment: .leading, spacing: isChild ? 3 : 5) {
            Text(attributedTitle(message, isChild: isChild))
                .font(isChild ? .footnote : .subheadline)
                .foregroundStyle(isChild ? .secondary : .primary)
                .fixedSize(horizontal: false, vertical: true)
            if let quote = message.quoteBody {
                Text(verbatim: quote)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 8)
                    .background(alignment: .leading) {
                        Capsule().fill(.quaternary).frame(width: 2)
                    }
            }
            let time = NotificationFormatting.formatRelativeTime(from: item.createdAt, now: now, locale: map.language)
            if !time.isEmpty {
                Text(time)
                    .font(isChild ? .caption2 : .caption)
                    .monospacedDigit()
                    .foregroundStyle(isChild ? .tertiary : .secondary)
            }
        }
    }

    private var now: Date {
        #if DEBUG
        if notifications.isFixture { return notifications.fixtureNow }
        #endif
        return Date()
    }

    private func attributedTitle(_ message: FormattedNotification, isChild: Bool) -> AttributedString {
        var title = AttributedString()
        let baseFont: Font = isChild ? .footnote : .subheadline
        let subjectFont: Font = isChild ? .footnote.weight(.medium) : .subheadline.weight(.semibold)
        let ticketFont: Font = isChild ? .footnote.monospaced().weight(.semibold) : .subheadline.monospaced().weight(.bold)
        for segment in message.segments {
            var run = AttributedString(segment.text)
            switch segment.role {
            case .plain: break
            case .subject:
                run.font = subjectFont
                if message.canNavigateSubject { run.foregroundColor = .accentColor }
                else if isChild { run.foregroundColor = .primary }
            case .point, .author: run.foregroundColor = .secondary
            case .ticket: run.font = ticketFont
            case .replyLink(let url):
                run.link = url
                run.font = baseFont.weight(.semibold)
            }
            title += run
        }
        return title
    }

    private func formatted(_ item: OEMAPI.Notification) -> FormattedNotification {
        let point = NotificationFormatting.pointLabel(for: item, locale: map.language) { id in
            for (region, points) in map.catalog.points {
                if let point = points.first(where: { $0.id == id }) {
                    return .init(type: point.type, region: region, subregion: point.subregion)
                }
            }
            return nil
        } typeName: { type in
            map.messages.game["markerType.key." + type]
        } isArchive: { type in
            map.catalog.items.first { $0.id == type }?.category == "archives"
        } areaName: { region, subregion in
            guard let area = map.catalog.regions[region]?.areas?.first(where: { $0.id == subregion }) else { return nil }
            let title = map.subregionTitle(area, in: region)
            return title == area.name ? nil : title
        }
        return NotificationFormatting.formatMessage(item, point: point, locale: map.language, ui: map.messages.ui)
    }

    private func badge(for type: String) -> (symbol: String, tint: Color, size: CGFloat) {
        // The wider reply symbol needs more room to match the weight of the filled circles.
        switch type {
        case "system.submission.approved": return ("checkmark.circle.fill", .green, 15)
        case "system.submission.needs_review": return ("clock.fill", .orange, 15)
        case "system.remove_request.resolved": return ("checkmark.seal.fill", .gray, 16.5)
        case "community.comment.reply": return ("bubble.left.and.bubble.right.fill", .blue, 17.5)
        case "community.comment.vote": return ("hand.thumbsup.fill", .indigo, 16.5)
        default: return ("text.bubble.fill", .teal, 15)
        }
    }

    private func consume(_ card: NotificationCardItem, expected: UUID) {
        guard expected == account.sessionID, card.item.readAt == nil,
              let category = NotificationCategory(rawValue: card.item.category) else { return }
        notifications.consume(card.memberIDs, category: category, account: account, expected: expected)
    }

    private func openMarker(_ item: OEMAPI.Notification) {
        guard let marker = item.target.markerId else { return }
        let submission = item.target.submissionId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let kind = item.payload?.kind.flatMap(ContentTarget.Kind.init(rawValue:))
        let target: ContentTarget?
        if let submission, !submission.isEmpty, let kind {
            target = ContentTarget(kind: kind, id: submission, snapshotID: item.target.snapshotId ?? item.payload?.snapshotId)
        } else { target = nil }
        if map.openMarker(marker, content: target) { close() }
    }

    private func updateVisibility(_ frames: [String: CGRect], viewport: CGRect, expected: UUID) {
        guard observesVisibility, expected == account.sessionID else { return }
        let category = notifications.category
        visibility.update(frames, viewport: viewport) { id in
            guard observesVisibility, category == notifications.category, expected == account.sessionID else { return }
            if let card = NotificationCardGrouping.groupCards(notifications.items).first(where: { $0.id == id }) {
                consume(card, expected: expected)
            }
        }
    }
}

private struct NotificationFrames: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

@MainActor private final class NotificationVisibility {
    private enum Edge { case above, below }

    private struct Traversal {
        var enteredFrom: Edge?
        var intersected = false

        mutating func record(_ edge: Edge?) -> Bool {
            if let edge {
                if intersected, let enteredFrom, enteredFrom != edge { return true }
                enteredFrom = edge
                intersected = false
            } else if enteredFrom != nil {
                intersected = true
            }
            return false
        }
    }

    private var previous: [String: CGRect] = [:]
    var frames: [String: CGRect] = [:]
    private var dwell: [String: Task<Void, Never>] = [:]
    private var traversals: [String: Traversal] = [:]

    func update(_ frames: [String: CGRect], viewport: CGRect, onRead: @escaping (String) -> Void) {
        guard !viewport.isEmpty else { reset(); return }
        func edge(_ frame: CGRect) -> Edge? {
            if frame.maxY <= viewport.minY { return .above }
            if frame.minY >= viewport.maxY { return .below }
            return nil
        }

        // List recycles cells at the viewport edges. A shared displacement across
        // the surviving cells lets us recover edge crossings for recycled rows.
        let displacements = frames.compactMap { id, frame in previous[id].map { frame.minY - $0.minY } }
        let displacement = displacements.first.flatMap { first in
            displacements.allSatisfy { abs($0 - first) < 1 } ? first : nil
        }
        var reads: Set<String> = []

        for (id, oldFrame) in previous where frames[id] == nil {
            dwell.removeValue(forKey: id)?.cancel()
            if let displacement, var traversal = traversals[id],
               let leaving = edge(oldFrame.offsetBy(dx: 0, dy: displacement)), traversal.record(leaving) {
                reads.insert(id)
            }
            traversals.removeValue(forKey: id)
        }

        for (id, frame) in frames {
            var traversal = traversals[id] ?? Traversal()
            if previous[id] == nil, let displacement {
                traversal.enteredFrom = edge(frame.offsetBy(dx: 0, dy: -displacement))
            }
            if traversal.record(edge(frame)) {
                reads.insert(id)
                dwell.removeValue(forKey: id)?.cancel()
                continue
            }
            traversals[id] = traversal
            let overlap = viewport.intersection(frame)
            guard frame.width > 0, frame.height > 0, !overlap.isNull,
                  overlap.width * overlap.height >= frame.width * frame.height * 0.5 else {
                dwell.removeValue(forKey: id)?.cancel()
                continue
            }
            if dwell[id] == nil {
                dwell[id] = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    self?.dwell.removeValue(forKey: id)
                    onRead(id)
                }
            }
        }
        previous = frames
        for id in reads { onRead(id) }
    }

    func reset() {
        for timer in dwell.values { timer.cancel() }
        dwell = [:]
        traversals = [:]
        previous = [:]
    }
}

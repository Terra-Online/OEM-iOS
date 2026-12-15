import Foundation
import Observation

extension OEMAPI {
    struct Notification: Decodable, Identifiable, Sendable {
        struct Target: Decodable, Sendable {
            var markerId: String? = nil
            var poiType: String? = nil
            var submissionId: String? = nil
            var parentSubmissionId: String? = nil
            var snapshotId: String? = nil
            var poiHash: String? = nil

            init(markerId: String? = nil, poiType: String? = nil, submissionId: String? = nil,
                 parentSubmissionId: String? = nil, snapshotId: String? = nil, poiHash: String? = nil) {
                self.markerId = markerId
                self.poiType = poiType
                self.submissionId = submissionId
                self.parentSubmissionId = parentSubmissionId
                self.snapshotId = snapshotId
                self.poiHash = poiHash
            }

            init(from decoder: Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                self.init(markerId: values.nonblank(.markerId), poiType: values.nonblank(.poiType),
                          submissionId: values.nonblank(.submissionId), parentSubmissionId: values.nonblank(.parentSubmissionId),
                          snapshotId: values.nonblank(.snapshotId), poiHash: values.nonblank(.poiHash))
            }

            private enum CodingKeys: String, CodingKey {
                case markerId, poiType, submissionId, parentSubmissionId, snapshotId, poiHash
            }
        }

        struct Payload: Decodable, Sendable {
            struct FeedbackReply: Decodable, Sendable {
                let ticket: String
                let guildId: String
                let threadId: String
                let messageId: String
                let authorName: String
                let body: String

                var discordURL: URL? { URL(string: "https://discord.com/channels/\(guildId)/\(threadId)/\(messageId)") }

                init(from decoder: Decoder) throws {
                    let values = try decoder.container(keyedBy: CodingKeys.self)
                    ticket = try values.decode(String.self, forKey: .ticket)
                    guildId = try values.decode(String.self, forKey: .guildId)
                    threadId = try values.decode(String.self, forKey: .threadId)
                    messageId = try values.decode(String.self, forKey: .messageId)
                    authorName = try values.decode(String.self, forKey: .authorName)
                    body = try values.decode(String.self, forKey: .body)
                    guard ticket.range(of: #"\A(?:OEMFB-A[0-9]{3,}|#[0-9A-F]{16})\z"#, options: .regularExpression) != nil,
                          [guildId, threadId, messageId].allSatisfy({
                              (17...20).contains($0.utf8.count) && $0.utf8.allSatisfy { (48...57).contains($0) }
                          }) else {
                        throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid feedback reply identifiers"))
                    }
                }

                private enum CodingKeys: String, CodingKey {
                    case ticket, guildId, threadId, messageId, authorName, body
                }
            }

            var kind: String? = nil
            var messageCount: Int? = nil
            var snapshotId: String? = nil
            var feedbackReply: FeedbackReply? = nil

            init(kind: String? = nil) { self.kind = kind }

            init(from decoder: Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                let rawKind = values.nonblank(.kind)
                kind = rawKind == "comment" || rawKind == "image" ? rawKind : nil
                messageCount = values.count(.messageCount).map { max(0, $0) }
                snapshotId = values.nonblank(.snapshotId)
                feedbackReply = try? values.decode(FeedbackReply.self, forKey: .feedbackReply)
            }

            private enum CodingKeys: String, CodingKey { case kind, messageCount, snapshotId, feedbackReply }
        }

        var id: String
        let type: String
        let createdAt: String
        let projectedAt: String?
        var readAt: String?
        var target: Target
        let payload: Payload?
        var isMultiMsg: Bool?
        var messages: [Notification]?
        var category: String { type.hasPrefix("community.") ? "community" : "system" }

        init(id: String, type: String, createdAt: String, projectedAt: String? = nil, readAt: String? = nil,
             target: Target = Target(), payload: Payload = Payload(), isMultiMsg: Bool = false, messages: [Notification] = []) {
            self.id = id
            self.type = type
            self.createdAt = createdAt
            self.projectedAt = projectedAt
            self.readAt = readAt
            self.target = target
            self.payload = payload
            self.isMultiMsg = isMultiMsg
            self.messages = messages
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            let payload = (try? values.decode(Payload.self, forKey: .payload)) ?? Payload()
            guard let id = values.nonblank(.id), let type = values.nonblank(.type), let createdAt = values.nonblank(.createdAt),
                  Self.types.contains(type), type != "community.feedback.reply" || payload.feedbackReply != nil else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid notification"))
            }
            self.init(id: id, type: type, createdAt: createdAt, projectedAt: values.nonblank(.projectedAt),
                      readAt: values.nonblank(.readAt), target: (try? values.decode(Target.self, forKey: .target)) ?? Target(),
                      payload: payload, isMultiMsg: (try? values.decode(Bool.self, forKey: .isMultiMsg)) == true,
                      messages: values.notifications(.messages))
        }

        private static let types: Set<String> = [
            "system.submission.approved", "system.submission.needs_review", "system.remove_request.resolved",
            "community.comment.reply", "community.comment.vote", "community.feedback.reply"
        ]

        private enum CodingKeys: String, CodingKey {
            case id, type, createdAt, projectedAt, readAt, target, payload, isMultiMsg, messages
        }
    }

    struct Unread: Decodable, Sendable {
        var system: Int
        var community: Int
        var total: Int
        static let empty = Self(system: 0, community: 0, total: 0)

        init(system: Int, community: Int, total: Int) {
            self.system = system
            self.community = community
            self.total = total
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            system = max(0, values.count(.system) ?? 0)
            community = max(0, values.count(.community) ?? 0)
            let (sum, overflow) = system.addingReportingOverflow(community)
            total = values.count(.total, rejectNegative: true) ?? (overflow ? Int.max : sum)
        }

        private enum CodingKeys: String, CodingKey { case system, community, total }
    }

    struct Notifications: Decodable, Sendable {
        let items: [Notification]
        let nextCursor: String?
        let unread: Unread?

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            items = values.notifications(.items)
            nextCursor = values.nonblank(.nextCursor)
            unread = try? values.decode(Unread.self, forKey: .unread)
        }

        private enum CodingKeys: String, CodingKey { case items, nextCursor, unread }
    }

    struct NotificationReceipt: Decodable, Sendable { let unread: Unread }
}

private struct LossyNotification: Decodable {
    let value: OEMAPI.Notification?
    init(from decoder: Decoder) throws { value = try? OEMAPI.Notification(from: decoder) }
}

private extension KeyedDecodingContainer {
    func nonblank(_ key: Key) -> String? {
        guard let value = try? decode(String.self, forKey: key),
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return value
    }

    func count(_ key: Key, rejectNegative: Bool = false) -> Int? {
        if let value = try? decode(Int.self, forKey: key) { return rejectNegative && value < 0 ? nil : value }
        let number = (try? decode(Double.self, forKey: key)) ??
            nonblank(key).flatMap { Double($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        guard let number, number.isFinite, !rejectNegative || number >= 0 else { return nil }
        return Int(exactly: number.rounded(.towardZero))
    }

    func notifications(_ key: Key) -> [OEMAPI.Notification] {
        (try? decode([LossyNotification].self, forKey: key))?.compactMap(\.value) ?? []
    }
}

enum NotificationCategory: String, CaseIterable, Identifiable, Decodable, Sendable {
    case community, system
    var id: String { rawValue }
}

@MainActor @Observable final class NotificationsState {
    private struct Feed {
        var rawItems: [OEMAPI.Notification] = []
        var nextCursor: String?
        var loading: Bool { firstPage != nil }
        var loadingMore: Bool { appendPage != nil }
        var error: String?
        var appendFailed = false
        var firstPage: UUID?
        var appendPage: UUID?
        var changes: [Change] = []
        var completedCursors: Set<String> = []
    }

    private struct Stamp: Equatable {
        let createdAt: String
        let projectedAt: String?

        init(_ item: OEMAPI.Notification) {
            createdAt = item.createdAt
            projectedAt = item.projectedAt
        }
    }

    private enum Change {
        case upsert(OEMAPI.Notification)
        case read(ids: [String]?, at: String)
        case snapshotRead([String: Stamp], at: String)

        @MainActor func apply(to items: [OEMAPI.Notification], category: NotificationCategory) -> [OEMAPI.Notification] {
            switch self {
            case .upsert(let item): return [item] + items.filter { $0.id != item.id }
            case .read(let ids, let at):
                return applyingRead(items, category: category.rawValue, ids: ids, readAt: at)
            case .snapshotRead(let originals, let at):
                return items.map { item in
                    guard item.category == category.rawValue, originals[item.id] == Stamp(item) else { return item }
                    var copy = item
                    copy.readAt = item.readAt ?? at
                    copy.messages = item.messages.map { apply(to: $0, category: category) }
                    return copy
                }
            }
        }
    }

    var category: NotificationCategory = .community
    private(set) var unread = OEMAPI.Unread.empty
    private(set) var markingAll = false
    private(set) var suspended = false
    private var feeds: [NotificationCategory: Feed] = [:]
    private var owner: UUID?
    private var revision = 0
    private var syncToken: UUID?
    private var allReadToken: UUID?
    private var liveGeneration = UUID()
    private var live: Task<Void, Never>?
    private var socket: URLSessionWebSocketTask?
    private var queued: [NotificationCategory: Set<String>] = [:]
    private var optimistic: [NotificationCategory: [String: Stamp]] = [:]
    private var batchTimer: Task<Void, Never>?
    private var drain: Task<Void, Never>?
    private var drainToken: UUID?

    var items: [OEMAPI.Notification] { feeds[category]?.rawItems ?? [] }
    var nextCursor: String? { feeds[category]?.nextCursor }
    var loading: Bool { syncToken != nil || feeds[category]?.loading == true }
    var loadingMore: Bool { feeds[category]?.loadingMore == true }
    var error: String? { feeds[category]?.error }
    var appendFailed: Bool { feeds[category]?.appendFailed == true }

    func stop() {
        guard !isFixture else { return }
        suspend()
        owner = nil
        revision += 1
        batchTimer?.cancel()
        batchTimer = nil
        drain?.cancel()
        drain = nil
        drainToken = nil
        syncToken = nil
        allReadToken = nil
        markingAll = false
        queued = [:]
        optimistic = [:]
        feeds = [:]
        unread = .empty
        category = .community
        suspended = false
    }

    func suspend() {
        suspended = true
        liveGeneration = UUID()
        live?.cancel()
        live = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
    }

    func resume(account: AccountState, panelOpen: Bool) {
        suspended = false
        guard !isFixture else { return }
        start(account: account)
        if panelOpen {
            let expected = account.sessionID
            Task { await syncAndLoad(account: account, expected: expected) }
        }
    }

    // URLSession reports a rejected WebSocket upgrade as a transport error.
    // Only a concrete HTTP response establishes that authentication failed.
    private static func unauthorized(_ error: Error, response: URLResponse? = nil) -> Bool {
        let status = (error as? OEMAPI.Failure)?.status
            ?? (response as? HTTPURLResponse)?.statusCode
            ?? ((error as NSError).userInfo["NSHTTPURLResponse"] as? HTTPURLResponse)?.statusCode
        return status == 401 || status == 403
    }

    func start(account: AccountState) {
        guard !isFixture else { return }
        let session = account.sessionID
        guard prepare(account, session), !suspended, live == nil else { return }
        let generation = UUID()
        liveGeneration = generation
        live = Task { [weak self] in
            guard let self else { return }
            defer {
                if liveGeneration == generation { live = nil; socket = nil }
            }
            let initialRevision = revision
            do {
                let receipt: OEMAPI.NotificationReceipt = try await account.withSession(expected: session) {
                    try await OEMAPI.request("notify/v1/unread-count")
                }
                guard liveIsCurrent(account, session, generation) else { return }
                if revision == initialRevision { unread = receipt.unread }
            } catch {
                guard liveIsCurrent(account, session, generation) else { return }
                if Self.unauthorized(error) {
                    await account.revalidateSession(unauthorized: session)
                    return
                }
            }

            var attempt = 0
            while liveIsCurrent(account, session, generation) {
                do {
                    var url = URLComponents(url: OEMAPI.base.appendingPathComponent("notify/v1/live"), resolvingAgainstBaseURL: false)!
                    url.scheme = url.scheme == "https" ? "wss" : "ws"
                    url.queryItems = [URLQueryItem(name: "clientId", value: UUID().uuidString)]
                    let request = try await account.withSession(expected: session) {
                        try await OEMAPI.authenticatedRequest(url: url.url!)
                    }
                    guard liveIsCurrent(account, session, generation) else { return }
                    let connection = OEMAPI.session.webSocketTask(with: request)
                    socket = connection
                    connection.resume()
                    let pulse = NotificationHeartbeat(socket: connection) { token in
                        guard self.liveIsCurrent(account, session, generation) else { throw CancellationError() }
                        try await account.withSession(expected: session) {
                            try await connection.send(.string(token))
                        }
                    }
                    let heartbeat = Task { await pulse.run() }
                    defer { heartbeat.cancel(); connection.cancel(with: .goingAway, reason: nil) }
                    var changedSinceConnect = false

                    while liveIsCurrent(account, session, generation) {
                        let raw = try await account.withSession(expected: session) {
                            try await connection.receive()
                        }
                        guard liveIsCurrent(account, session, generation) else { return }
                        let data: Data
                        switch raw {
                        case .string(let value):
                            if let acknowledged = await pulse.acknowledge(value) {
                                if acknowledged >= 2 { attempt = 0 }
                                continue
                            }
                            data = Data(value.utf8)
                        case .data(let bytes): data = bytes
                        @unknown default: continue
                        }
                        guard liveIsCurrent(account, session, generation),
                              let event = try? JSONDecoder().decode(Event.self, from: data) else { continue }
                        switch event.event {
                        case "notification.ready":
                            if !changedSinceConnect {
                                if let counts = event.unread { unread = counts }
                            }
                        case "notification.upserted":
                            guard let item = event.notification, let category = NotificationCategory(rawValue: item.category) else { continue }
                            optimistic[category]?.removeValue(forKey: item.id)
                            queued[category]?.remove(item.id)
                            apply(.upsert(item), category: category)
                            changedSinceConnect = true
                        case "notification.read":
                            guard let category = event.category, let readAt = event.readAt, Self.parseDate(readAt) != nil else { continue }
                            apply(.read(ids: event.ids, at: readAt), category: category)
                            changedSinceConnect = true
                        default: continue
                        }
                        if event.event != "notification.ready" {
                            if let counts = event.unread { unread = counts }
                        }
                        revision += 1
                    }
                } catch {
                    guard liveIsCurrent(account, session, generation) else { return }
                    if Self.unauthorized(error, response: socket?.response) {
                        await account.revalidateSession(unauthorized: session)
                        return
                    }
                }

                let delay = min(30, pow(2, Double(attempt))) * Double.random(in: 0.75...1.25)
                attempt = min(attempt + 1, 5)
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
        }
    }

    private func valid(_ account: AccountState, _ session: UUID) -> Bool {
        !Task.isCancelled && owner == session && account.sessionID == session && account.user != nil
    }

    private func prepare(_ account: AccountState, _ session: UUID) -> Bool {
        guard !Task.isCancelled, account.sessionID == session, account.user != nil else { return false }
        if owner != session {
            let wasSuspended = suspended
            stop()
            suspended = wasSuspended
            owner = session
        }
        return true
    }

    private func liveIsCurrent(_ account: AccountState, _ session: UUID, _ generation: UUID) -> Bool {
        valid(account, session) && liveGeneration == generation
    }

    func syncAndLoad(account: AccountState, expected: UUID) async {
        guard !isFixture, prepare(account, expected), syncToken == nil else { return }
        let token = UUID()
        syncToken = token
        defer { if syncToken == token { syncToken = nil } }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.syncInbox(account: account, expected: expected) }
            group.addTask { try? await Task.sleep(for: .seconds(5)) }
            await group.next()
            group.cancelAll()
        }
        guard valid(account, expected), syncToken == token else { return }
        async let community: Void = load(category: "community", account: account, expected: expected)
        async let system: Void = load(category: "system", account: account, expected: expected)
        _ = await (community, system)
    }

    private struct SyncReceipt: Decodable {}

    private func syncInbox(account: AccountState, expected: UUID) async {
        let _: SyncReceipt? = try? await account.withSession(expected: expected) {
            try await OEMAPI.request("notify/v1/sync", method: "POST", body: [:])
        }
    }

    func load(category nextCategory: String, more: Bool = false, account: AccountState, expected: UUID) async {
        guard let category = NotificationCategory(rawValue: nextCategory), !Task.isCancelled else { return }
        #if DEBUG
        if isFixture {
            if more { await loadFixturePage(category) }
            return
        }
        #endif
        guard prepare(account, expected) else { return }
        var feed = feeds[category] ?? Feed()
        guard !feed.loading, !feed.loadingMore else { return }
        let cursor = more ? feed.nextCursor : nil
        if more {
            guard let cursor, !feed.completedCursors.contains(cursor) else { return }
        }
        let token = UUID()
        let initialRevision = revision
        feed.firstPage = more ? nil : token
        feed.appendPage = more ? token : nil
        feed.error = nil
        feed.appendFailed = false
        feed.changes = []
        feeds[category] = feed

        defer {
            if var current = feeds[category], (more ? current.appendPage : current.firstPage) == token {
                current.firstPage = nil
                current.appendPage = nil
                current.changes = []
                feeds[category] = current
            }
        }

        do {
            var query = [URLQueryItem(name: "limit", value: "20")]
            if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
            let response: OEMAPI.Notifications = try await account.withSession(expected: expected) {
                try await OEMAPI.request("notify/v1/\(category.rawValue)/messages", query: query)
            }
            guard valid(account, expected), var current = feeds[category],
                  (more ? current.appendPage : current.firstPage) == token else { return }
            var seen = Set<String>()
            let incoming = response.items.filter { $0.category == nextCategory }
            let byID = Dictionary(current.rawItems.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let preserved = incoming.map { item in
                guard item.readAt == nil, optimistic[category]?[item.id] == Stamp(item),
                      let prior = byID[item.id], Stamp(prior) == Stamp(item), prior.readAt != nil else { return item }
                return prior
            }
            let combined = (more ? current.rawItems : []) + preserved
            let replayed = current.changes.reduce(combined.filter { seen.insert($0.id).inserted }) {
                $1.apply(to: $0, category: category)
            }
            current.rawItems = Self.sorted(replayed)
            if let cursor { current.completedCursors.insert(cursor) }
            else { current.completedCursors = [] }
            current.nextCursor = response.nextCursor.flatMap { current.completedCursors.contains($0) ? nil : $0 }
            feeds[category] = current
            if revision == initialRevision, let counts = response.unread { unread = counts }
        } catch {
            if valid(account, expected), (more ? feeds[category]?.appendPage : feeds[category]?.firstPage) == token {
                feeds[category]?.error = error.localizedDescription
                feeds[category]?.appendFailed = more
            }
        }
    }

    private static func sorted(_ items: [OEMAPI.Notification]) -> [OEMAPI.Notification] {
        items.map { (item: $0, date: parseDate($0.createdAt) ?? Date(timeIntervalSince1970: 0)) }
            .sorted { $0.date > $1.date }.map(\.item)
    }

    private func apply(_ change: Change, category: NotificationCategory) {
        var feed = feeds[category] ?? Feed()
        feed.rawItems = Self.sorted(change.apply(to: feed.rawItems, category: category))
        if feed.loading || feed.loadingMore { feed.changes.append(change) }
        feeds[category] = feed
    }

    func markVisible(_ id: String, account: AccountState, expected: UUID) {
        consume([id], category: category, account: account, expected: expected)
    }

    func consume(_ ids: [String], category: NotificationCategory, account: AccountState, expected: UUID) {
        guard !markingAll, !suspended, !ids.isEmpty else { return }
        #if DEBUG
        if isFixture {
            apply(.read(ids: ids, at: Self.timestamp(fixtureNow)), category: category)
            updateFixtureUnread()
            return
        }
        #endif
        guard valid(account, expected) else { return }

        let unsuppressed = Set(ids.filter { optimistic[category]?[$0] == nil })
        let stamps = (feeds[category]?.rawItems ?? []).filter { unsuppressed.contains($0.id) && $0.readAt == nil }
        for item in stamps { optimistic[category, default: [:]][item.id] = Stamp(item) }
        guard !unsuppressed.isEmpty else { return }
        let at = Self.timestamp(Date())
        apply(.read(ids: Array(unsuppressed), at: at), category: category)
        queued[category, default: []].formUnion(unsuppressed)

        guard batchTimer == nil, drain == nil else { return }
        batchTimer = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            await self?.flush(account: account, expected: expected)
        }
    }

    func flush(account: AccountState, expected: UUID) async {
        guard valid(account, expected) else { return }
        if let drain { await drain.value; return }
        batchTimer?.cancel()
        batchTimer = nil
        let token = UUID()
        drainToken = token
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if drainToken == token { drain = nil; drainToken = nil }
            }
            while valid(account, expected),
                  let category = NotificationCategory.allCases.first(where: { self.queued[$0]?.isEmpty == false }) {
                let ids = Array((queued[category] ?? []).prefix(100))
                queued[category]?.subtract(ids)
                await sendRead(ids: ids, category: category, account: account, expected: expected)
                guard valid(account, expected) else { return }
                let remaining = queued[category] ?? []
                for id in ids where !remaining.contains(id) { optimistic[category]?.removeValue(forKey: id) }
            }
        }
        drain = task
        await task.value
    }

    func markRead(ids: [String]?, category targetCategory: String, account: AccountState, expected: UUID) async {
        guard let category = NotificationCategory(rawValue: targetCategory), !markingAll, !isFixture,
              prepare(account, expected) else { return }
        if let ids {
            guard !ids.isEmpty else { return }
            queued[category, default: []].formUnion(ids)
            await flush(account: account, expected: expected)
        } else {
            await flush(account: account, expected: expected)
            guard valid(account, expected), !markingAll else { return }
            await sendRead(ids: nil, category: category, account: account, expected: expected)
        }
    }

    private func sendRead(ids: [String]?, category: NotificationCategory, account: AccountState,
                          expected: UUID, snapshot: [String: Stamp]? = nil) async {
        let initialRevision = revision
        let at = Self.timestamp(Date())
        do {
            let receipt: OEMAPI.NotificationReceipt = try await account.withSession(expected: expected) {
                if let ids {
                    return try await OEMAPI.post("notify/v1/\(category.rawValue)/messages/read", payload: ["ids": ids])
                }
                return try await OEMAPI.request("notify/v1/\(category.rawValue)/read-all", method: "POST", body: [:])
            }
            guard valid(account, expected) else { return }
            if revision == initialRevision { unread = receipt.unread }
            revision += 1
            if let snapshot { apply(.snapshotRead(snapshot, at: at), category: category) }
            else { apply(.read(ids: ids, at: at), category: category) }
        } catch {
            // The next page refresh reconciles optimistic reads after a transport failure.
        }
    }

    func markAllRead(account: AccountState, expected: UUID) async {
        guard !markingAll, unread.total > 0 else { return }
        #if DEBUG
        if isFixture {
            fixtureMarkedAll = true
            for category in NotificationCategory.allCases {
                apply(.read(ids: nil, at: Self.timestamp(fixtureNow)), category: category)
            }
            updateFixtureUnread()
            return
        }
        #endif
        guard prepare(account, expected) else { return }
        let token = UUID()
        allReadToken = token
        markingAll = true
        defer {
            if allReadToken == token { markingAll = false; allReadToken = nil }
        }

        var originals: [NotificationCategory: [String: Stamp]] = [:]
        func record(_ items: [OEMAPI.Notification], category: NotificationCategory) {
            for item in items {
                originals[category, default: [:]][item.id] = Stamp(item)
                record(item.messages ?? [], category: category)
            }
        }
        for category in NotificationCategory.allCases {
            record(feeds[category]?.rawItems ?? [], category: category)
        }

        await flush(account: account, expected: expected)
        for category in NotificationCategory.allCases {
            guard valid(account, expected), allReadToken == token else { return }
            await sendRead(ids: nil, category: category, account: account, expected: expected,
                           snapshot: originals[category] ?? [:])
        }

        guard valid(account, expected), allReadToken == token else { return }
        let initialRevision = revision
        do {
            let receipt: OEMAPI.NotificationReceipt = try await account.withSession(expected: expected) {
                try await OEMAPI.request("notify/v1/unread-count")
            }
            guard valid(account, expected), allReadToken == token, revision == initialRevision else { return }
            unread = receipt.unread
            revision += 1
        } catch {
            if valid(account, expected), allReadToken == token, Self.unauthorized(error) {
                await account.revalidateSession(unauthorized: expected)
            }
        }
    }

    private static func timestamp(_ date: Date) -> String {
        Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(date)
    }

    static func applyingRead(_ items: [OEMAPI.Notification], category: String, ids: [String]?, readAt: String) -> [OEMAPI.Notification] {
        guard let cutoff = parseDate(readAt) else { return items }
        let selected = ids.map(Set.init)
        return items.map { item in
            guard item.category == category, selected?.contains(item.id) ?? true,
                  let created = parseDate(item.createdAt), created <= cutoff,
                  let projected = parseDate(item.projectedAt ?? item.createdAt), projected <= cutoff else { return item }
            var copy = item
            copy.readAt = item.readAt ?? readAt
            copy.messages = item.messages.map { applyingRead($0, category: category, ids: nil, readAt: readAt) }
            return copy
        }
    }

    nonisolated static func parseDate(_ value: String) -> Date? {
        let raw = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        if raw.utf8.allSatisfy({ (48...57).contains($0) }) {
            guard let number = Double(raw), number.isFinite else { return nil }
            let seconds = number < 1e12 ? number : number / 1000
            return seconds <= 8.64e12 ? Date(timeIntervalSince1970: seconds) : nil
        }
        guard raw.range(of: #"^\d{4}-\d{2}-\d{2}(?:[Tt ]\d{2}:\d{2}(?::\d{2}(?:\.\d+)?)?(?:[zZ]|[+-]\d{2}:?\d{2})?)?$"#,
                        options: .regularExpression) != nil else { return nil }
        var iso = raw.uppercased().replacingOccurrences(of: " ", with: "T")
        if iso.count == 10 { iso += "T00:00:00" }
        if iso.range(of: #"(?:Z|[+-][0-9]{2}:?[0-9]{2})$"#, options: .regularExpression) == nil { iso += "Z" }
        iso = iso.replacingOccurrences(of: #"^(.*T[0-9]{2}:[0-9]{2})(Z|[+-].*)$"#, with: "$1:00$2", options: .regularExpression)
        let style = Date.ISO8601FormatStyle(includingFractionalSeconds: iso.contains("."))
        return try? style.parse(iso)
    }

    private struct Event: Decodable {
        let event: String
        let unread: OEMAPI.Unread?
        let notification: OEMAPI.Notification?
        let category: NotificationCategory?
        let ids: [String]?
        let readAt: String?

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            event = try values.decode(String.self, forKey: .event)
            unread = try? values.decode(OEMAPI.Unread.self, forKey: .unread)
            notification = try? values.decode(OEMAPI.Notification.self, forKey: .notification)
            category = try? values.decode(NotificationCategory.self, forKey: .category)
            readAt = values.nonblank(.readAt)
            if event == "notification.read", try !values.decodeNil(forKey: .ids) {
                let ids = try values.decode([String].self, forKey: .ids)
                guard ids.count <= 100 else {
                    throw DecodingError.dataCorruptedError(forKey: .ids, in: values, debugDescription: "Too many read IDs")
                }
                self.ids = ids
            } else { ids = nil }
        }

        private enum CodingKeys: String, CodingKey { case event, unread, notification, category, ids, readAt }
    }

    var isFixture: Bool {
        #if DEBUG
        fixtureMode != nil
        #else
        false
        #endif
    }

    #if DEBUG
    private(set) var fixtureMode: NotificationsFixtureMode?
    let fixtureNow = Date(timeIntervalSince1970: 1_797_000_000)
    private var fixtureMarkedAll = false

    func installFixture(_ mode: NotificationsFixtureMode) {
        stop()
        fixtureMode = mode
        fixtureMarkedAll = false
        let community = NotificationCategory.community
        let system = NotificationCategory.system
        feeds = [community: Feed(), system: Feed()]
        switch mode {
        case .guest, .empty: break
        case .loading: feeds[community]?.firstPage = UUID()
        case .error: feeds[community]?.error = "Fixture error"
        case .feedback:
            if let item = try? JSONDecoder().decode(OEMAPI.Notification.self, from: Data("""
                {"id":"feedback","type":"community.feedback.reply","createdAt":"1796999820","payload":{"feedbackReply":{"ticket":"OEMFB-A123","guildId":"123456789012345678","threadId":"123456789012345679","messageId":"123456789012345680","authorName":"OEM Support","body":"Thanks for reporting this. We’ve updated the marker."}}}
                """.utf8)) {
                feeds[community]?.rawItems = [item]
            }
        case .mixed, .expanded, .paging:
            let vote = "community.comment.vote"
            let reply = "community.comment.reply"
            let first = fixtureItem(1, type: vote, marker: "23400250001")
            let second = fixtureItem(2, type: vote, marker: "23400250001")
            let third = fixtureItem(3, type: reply, marker: "2100420143")
            var legacy = fixtureItem(4, type: reply, marker: nil)
            legacy.isMultiMsg = true
            if mode == .paging {
                let rows = (3...15).map { fixtureItem($0, type: reply, marker: "2100420143") }
                feeds[community]?.rawItems = [first] + rows
            } else {
                feeds[community]?.rawItems = [first, second, third, legacy]
            }
            feeds[system]?.rawItems = [
                fixtureItem(5, type: "system.submission.approved", marker: "22800040280"),
                fixtureItem(6, type: "system.submission.needs_review", marker: "2100420143"),
                fixtureItem(7, type: "system.remove_request.resolved", marker: nil)
            ]
            if mode == .paging { feeds[community]?.nextCursor = "fixture-page-2" }
        }
        updateFixtureUnread()
    }

    private func fixtureItem(_ index: Int, type: String, marker: String?) -> OEMAPI.Notification {
        let offset: Int
        switch index {
        case 1: offset = 25
        case 2: offset = 300
        case 3: offset = 7200
        case 4: offset = 90_000
        case 5: offset = 300
        case 6: offset = 90_000
        case 7: offset = 14 * 86_400
        case 16: offset = 600
        default: offset = index * 300
        }
        let time = String(Int(fixtureNow.timeIntervalSince1970) - offset)
        return OEMAPI.Notification(id: "fixture-\(index)", type: type, createdAt: time, projectedAt: time,
                                   readAt: index == 2 ? time : nil,
                                   target: .init(markerId: marker, submissionId: marker.map { "submission-\($0)" }),
                                   payload: .init(kind: type.hasPrefix("system.") ? "image" : "comment"))
    }

    private func loadFixturePage(_ category: NotificationCategory) async {
        guard fixtureMode == .paging, feeds[category]?.nextCursor != nil, feeds[category]?.loadingMore == false else { return }
        let token = UUID()
        feeds[category]?.appendPage = token
        defer { if feeds[category]?.appendPage == token { feeds[category]?.appendPage = nil } }
        do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
        guard feeds[category]?.appendPage == token else { return }
        let older = (16...32).map { index in
            fixtureItem(index, type: index == 16 ? "community.comment.vote" : "community.comment.reply",
                        marker: index == 16 ? "23400250001" : "2100420143")
        }
        feeds[category]?.rawItems.append(contentsOf: older)
        feeds[category]?.nextCursor = nil
        if fixtureMarkedAll { apply(.read(ids: nil, at: Self.timestamp(fixtureNow)), category: category) }
        updateFixtureUnread()
    }

    private func updateFixtureUnread() {
        let community = feeds[.community]?.rawItems.filter { $0.readAt == nil }.count ?? 0
        let system = feeds[.system]?.rawItems.filter { $0.readAt == nil }.count ?? 0
        unread = .init(system: system, community: community, total: community + system)
    }
    #endif
}

#if DEBUG
enum NotificationsFixtureMode: String {
    case guest, empty, loading, error, mixed, expanded, paging, feedback
}
#endif

private actor NotificationHeartbeat {
    let socket: URLSessionWebSocketTask
    private let send: @MainActor @Sendable (String) async throws -> Void
    private var pending: String?
    private var misses = 0
    private var acknowledged = 0
    private var useNonce = false

    init(socket: URLSessionWebSocketTask, send: @escaping @MainActor @Sendable (String) async throws -> Void) {
        self.socket = socket
        self.send = send
    }

    func acknowledge(_ value: String) -> Int? {
        guard value == pending else { return nil }
        pending = nil
        misses = 0
        acknowledged += 1
        return acknowledged
    }

    func run() async {
        let clock = ContinuousClock()
        var next = clock.now.advanced(by: .seconds(50))
        do {
            while !Task.isCancelled {
                try await clock.sleep(until: next)
                next = next.advanced(by: .seconds(50))
                let token = useNonce ? Self.nonce() : "OEMping1"
                pending = token
                try await send(token)
                try await Task.sleep(for: .seconds(15))
                if pending == token {
                    pending = nil
                    acknowledged = 0
                    misses += 1
                    useNonce = true
                    if misses >= 2 { socket.cancel(with: .goingAway, reason: nil); return }
                }
            }
        } catch {
            if !Task.isCancelled { socket.cancel(with: .goingAway, reason: nil) }
        }
    }

    private static func nonce() -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
        let token = String((0..<8).compactMap { _ in alphabet.randomElement() })
        return token == "OEMping1" ? nonce() : token
    }
}

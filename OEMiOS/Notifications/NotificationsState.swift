import Foundation
import Observation

extension OEMAPI {
    struct Notification: Decodable, Identifiable {
        struct Target: Decodable {
            let markerId: String?; let poiType: String?; let submissionId: String?
            let parentSubmissionId: String?; let snapshotId: String?
        }
        struct Payload: Decodable { let kind: String?; let messageCount: Int?; let snapshotId: String? }
        let id: String; let type: String; let createdAt: String
        var readAt: String?
        let target: Target; let payload: Payload?; let isMultiMsg: Bool?
        var messages: [Notification]?
        var category: String { type.hasPrefix("community.") ? "community" : "system" }
    }
    struct Unread: Decodable {
        var system: Int; var community: Int; var total: Int
        static let empty = Self(system: 0, community: 0, total: 0)
    }
    struct Notifications: Decodable { let items: [Notification]; let nextCursor: String?; let unread: Unread? }
    struct NotificationReceipt: Decodable { let unread: Unread }
}

@MainActor @Observable final class NotificationsState {
    private(set) var unread = OEMAPI.Unread.empty
    private(set) var items: [OEMAPI.Notification] = []
    private(set) var category = "system"
    private(set) var nextCursor: String?
    private(set) var loading = false
    var error: String?
    private var owner: UUID?
    private var request = UUID()
    private var revision = 0
    private var live: Task<Void, Never>?
    private var socket: URLSessionWebSocketTask?
    private var visible = Set<String>()
    private var flush: Task<Void, Never>?

    func stop() {
        owner = nil; request = UUID(); revision += 1
        flush?.cancel(); flush = nil; visible = []
        live?.cancel(); live = nil; socket?.cancel(with: .goingAway, reason: nil); socket = nil
        items = []; nextCursor = nil; unread = .empty; loading = false; error = nil
    }
    func start(account: AccountState) {
        guard account.user != nil else { stop(); return }
        guard owner != account.sessionID || live == nil else { return }
        stop(); let session = account.sessionID; owner = session
        live = Task { [weak self] in
            guard let self else { return }
            defer { if owner == session && !Task.isCancelled { live = nil; socket = nil } }
            var attempt = 0
            while valid(account, session) && !Task.isCancelled {
                do {
                    let receipt: OEMAPI.NotificationReceipt = try await account.withSession(expected: session) {
                        try await OEMAPI.request("notify/v1/unread-count")
                    }
                    guard valid(account, session), !Task.isCancelled else { return }
                    unread = receipt.unread
                    var url = URLComponents(url: OEMAPI.base.appendingPathComponent("notify/v1/live"), resolvingAgainstBaseURL: false)!
                    url.scheme = url.scheme == "https" ? "wss" : "ws"
                    url.queryItems = [URLQueryItem(name: "clientId", value: UUID().uuidString)]
                    let request = try await account.withSession(expected: session) {
                        await OEMAPI.authenticatedRequest(url: url.url!)
                    }
                    guard valid(account, session), !Task.isCancelled else { return }
                    let connection = OEMAPI.session.webSocketTask(with: request)
                    socket = connection; connection.resume()
                    var changedSinceConnect = false
                    let pulse = NotificationHeartbeat(socket: connection)
                    let heartbeat = Task { await pulse.run() }
                    defer { heartbeat.cancel(); connection.cancel(with: .goingAway, reason: nil) }
                    while valid(account, session), !Task.isCancelled {
                        let raw = try await connection.receive()
                        guard valid(account, session), !Task.isCancelled else { return }
                        let data: Data
                        switch raw {
                        case .string(let text):
                            if await pulse.acknowledge(text) { attempt = 0; continue }
                            data = Data(text.utf8)
                        case .data(let bytes): data = bytes
                        @unknown default: continue
                        }
                        guard let event = try? JSONDecoder().decode(Event.self, from: data) else { continue }
                        if event.event == "notification.ready" {
                            if !changedSinceConnect, let counts = event.unread { unread = counts }
                        } else if event.event == "notification.upserted", let item = event.notification {
                            changedSinceConnect = true; revision += 1
                            if let counts = event.unread { unread = counts }
                            if item.category == category {
                                items.removeAll { $0.id == item.id }; items.insert(item, at: 0)
                            }
                        } else if event.event == "notification.read", let eventCategory = event.category,
                                  ["system", "community"].contains(eventCategory), let readAt = event.readAt,
                                  Self.date(readAt) != nil {
                            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], object.keys.contains("ids"), (event.ids?.count ?? 0) <= 100 else { continue }
                            changedSinceConnect = true; revision += 1
                            if let counts = event.unread { unread = counts }
                            items = Self.applyingRead(items, category: eventCategory, ids: event.ids, readAt: readAt)
                        }
                    }
                } catch {
                    guard valid(account, session), !Task.isCancelled else { return }
                    self.error = error.localizedDescription
                    if let failure = error as? OEMAPI.Failure, [401, 403].contains(failure.status ?? 0) { return }
                }
                attempt += 1
                do { try await Task.sleep(for: .seconds(min(30, pow(2, Double(min(attempt, 5)))))) } catch { return }
            }
        }
    }
    private func valid(_ account: AccountState, _ session: UUID) -> Bool {
        owner == session && account.sessionID == session && account.user != nil
    }
    func load(category nextCategory: String, more: Bool = false, account: AccountState, expected: UUID) async {
        guard expected == account.sessionID, !Task.isCancelled else { return }
        guard ["system", "community"].contains(nextCategory), account.user != nil else { return }
        if owner != account.sessionID { start(account: account) }
        let session = expected, token = UUID(), initialRevision = revision
        request = token; loading = true; error = nil
        if category != nextCategory { flush?.cancel(); flush = nil; visible = []; category = nextCategory; items = []; nextCursor = nil }
        let cursor = more ? nextCursor : nil
        defer { if request == token { loading = false } }
        do {
            var query = [URLQueryItem(name: "limit", value: "20")]
            if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
            let response: OEMAPI.Notifications = try await account.withSession(expected: session) {
                try await OEMAPI.request("notify/v1/\(nextCategory)/messages", query: query)
            }
            guard valid(account, session), request == token, !Task.isCancelled else { return }
            // A live event during the request is newer than this HTTP snapshot.
            if initialRevision != revision { await load(category: nextCategory, account: account, expected: session); return }
            let existing = Set(more ? items.map(\.id) : [])
            items = (more ? items : []) + response.items.filter { !existing.contains($0.id) }
            nextCursor = response.nextCursor
            if let counts = response.unread { unread = counts }
        } catch { if valid(account, session), request == token, !Task.isCancelled { self.error = error.localizedDescription } }
    }
    func markVisible(_ id: String, account: AccountState, expected: UUID) {
        guard valid(account, expected), !Task.isCancelled else { return }
        visible.insert(id)
        guard flush == nil else { return }
        let currentCategory = category, session = expected
        flush = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            guard let self else { return }
            let ids = Array(visible); visible = []; flush = nil
            guard valid(account, session), category == currentCategory else { return }
            await markRead(ids: ids, category: currentCategory, account: account, expected: session)
        }
    }
    func markRead(ids: [String]?, category targetCategory: String, account: AccountState, expected: UUID) async {
        guard expected == account.sessionID, !Task.isCancelled else { return }
        guard account.user != nil else { return }
        if let ids, ids.count > 100 {
            let batchOwner = expected
            for offset in stride(from: 0, to: ids.count, by: 100) {
                guard valid(account, batchOwner), !Task.isCancelled else { return }
                await markRead(ids: Array(ids[offset..<min(ids.count, offset + 100)]), category: targetCategory, account: account, expected: batchOwner)
            }
            return
        }
        let session = expected, initialRevision = revision
        let cutoff = ISO8601DateFormatter().string(from: Date())
        do {
            let receipt: OEMAPI.NotificationReceipt
            if let ids {
                guard !ids.isEmpty else { return }
                receipt = try await account.withSession(expected: session) {
                    try await OEMAPI.post("notify/v1/\(targetCategory)/messages/read", payload: ["ids": Array(Set(ids)).prefix(100).map { $0 }])
                }
            } else {
                receipt = try await account.withSession(expected: session) {
                    try await OEMAPI.request("notify/v1/\(targetCategory)/read-all", method: "POST", body: [:])
                }
            }
            guard valid(account, session), !Task.isCancelled else { return }
            // A newer live frame may already include another notification/read operation.
            if revision == initialRevision { unread = receipt.unread }
            revision += 1
            items = Self.applyingRead(items, category: targetCategory, ids: ids, readAt: cutoff)
        } catch { if valid(account, session) { self.error = error.localizedDescription } }
    }
    static func applyingRead(_ items: [OEMAPI.Notification], category: String, ids: [String]?, readAt: String) -> [OEMAPI.Notification] {
        guard let cutoff = date(readAt) else { return items }
        let selected = ids.map(Set.init)
        return items.map { item in
            guard item.category == category, selected?.contains(item.id) ?? true,
                  let created = date(item.createdAt), created <= cutoff else { return item }
            var copy = item; copy.readAt = item.readAt ?? readAt
            copy.messages = item.messages.map { applyingRead($0, category: category, ids: nil, readAt: readAt) }
            return copy
        }
    }
    private static func date(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions.insert(.withFractionalSeconds)
        if let date = formatter.date(from: value) { return date }
        let sql = DateFormatter(); sql.locale = Locale(identifier: "en_US_POSIX"); sql.timeZone = TimeZone(secondsFromGMT: 0); sql.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return sql.date(from: value)
    }
    private struct Event: Decodable {
        let event: String; let unread: OEMAPI.Unread?; let notification: OEMAPI.Notification?
        let category: String?; let ids: [String]?; let readAt: String?
    }
}

private actor NotificationHeartbeat {
    let socket: URLSessionWebSocketTask
    private var pending: String?
    private var misses = 0
    private var acknowledged = 0
    private var useNonce = false
    init(socket: URLSessionWebSocketTask) { self.socket = socket }
    func acknowledge(_ value: String) -> Bool {
        guard value == pending else { return false }
        pending = nil; misses = 0; acknowledged += 1; return true
    }
    func run() async {
        do {
            var delay = 50.0
            while !Task.isCancelled {
                try await Task.sleep(for: .seconds(delay))
                delay = 35 // Fifteen-second acknowledgement window completes the 50s cadence.
                let token = useNonce ? String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)) : "OEMping1"
                pending = token
                try await socket.send(.string(token))
                try await Task.sleep(for: .seconds(15))
                if pending == token {
                    pending = nil; misses += 1; useNonce = true
                    if misses >= 2 { socket.cancel(with: .goingAway, reason: nil); return }
                }
            }
        } catch { if !Task.isCancelled { socket.cancel(with: .goingAway, reason: nil) } }
    }
}

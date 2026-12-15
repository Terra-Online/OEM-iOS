import Foundation
import Observation

/// Submission identities own reports; edits always name the observed snapshot.
enum CommunityService {
    @MainActor static func withAccess<T>(account: AccountState, session: UUID, authenticated: Bool, operation: () async throws -> T) async throws -> T {
        guard account.sessionID == session, !Task.isCancelled else { throw CancellationError() }
        #if DEBUG
        if LaunchOptions.pointDetailFixture != nil { return try await operation() }
        #endif
        if authenticated { return try await account.withSession(expected: session, operation: operation) }
        return try await OEMAPI.withAnonymous(operation: operation)
    }
    static var readScope: String {
        #if DEBUG
        return "test"
        #else
        return "prod"
        #endif
    }
    static func translationLanguage(_ locale: String) -> String {
        let languages = ["en-us": "en", "zh-cn": "zh-CN", "zh-hk": "zh-TW", "zh-tw": "zh-TW", "ja-jp": "ja", "ko-kr": "ko", "ru-ru": "ru", "es-es": "es", "fr-fr": "fr", "de-de": "de", "it-it": "it", "pt-br": "pt", "id-id": "id", "ar-sa": "ar", "ms-my": "ms", "pl-pl": "pl", "sv-se": "sv", "th-th": "th", "vi-vn": "vi", "el-gr": "el", "hi-in": "hi", "uk-ua": "uk", "tr-tr": "tr"]
        let trimmed = locale.trimmingCharacters(in: .whitespacesAndNewlines)
        return languages[trimmed.lowercased()] ?? trimmed
    }
    static let maximumUploadBytes = 15 * 1024 * 1024
    static let uploadMIMETypes = ["image/jpeg", "image/png", "image/webp", "image/avif", "image/heic", "image/heif"]
    static func request<T: Decodable>(_ path: String, method: String = "GET", body: [String: String]? = nil, query: [URLQueryItem] = []) async throws -> T {
        #if DEBUG
        if let fixture = LaunchOptions.pointDetailFixture {
            let data = try await PointDetailTransport.response(path, method: method, body: body, query: query, fixture: fixture)
            return try JSONDecoder().decode(T.self, from: data)
        }
        #endif
        return try await OEMAPI.request(path, method: method, body: body, query: query)
    }

    @discardableResult static func upload(point: Catalog.Point, data: Data, mime: String, filename: String) async throws -> OEMAPI.SubmissionReceipt {
        guard data.count > 0, data.count <= maximumUploadBytes else { throw OEMAPI.Failure(message: "app.upload.size") }
        guard uploadMIMETypes.contains(mime.lowercased()) else { throw OEMAPI.Failure(message: "app.upload.type") }
        #if DEBUG
        if LaunchOptions.pointDetailFixture != nil {
            return try await request("uploads/v1/images", method: "POST")
        }
        #endif
        let boundary = "OEM-" + UUID().uuidString
        var body = Data()
        func append(_ text: String) { body.append(Data(text.utf8)) }
        for (key, value) in [("markerId", point.id), ("poiHash", point.token ?? point.id), ("poiType", point.type)] {
            append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(key)\"\r\n\r\n\(value)\r\n")
        }
        let safeName = filename.replacingOccurrences(of: "\"", with: "_").replacingOccurrences(of: "\r", with: "_").replacingOccurrences(of: "\n", with: "_")
        append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(safeName)\"\r\nContent-Type: \(mime)\r\n\r\n")
        body.append(data)
        append("\r\n--\(boundary)--\r\n")
        var request = URLRequest(url: OEMAPI.base.appendingPathComponent("uploads/v1/images"))
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        request.timeoutInterval = 120
        return try await OEMAPI.send(request)
    }
    @discardableResult static func comment(point: Catalog.Point, content: String, parentID: String? = nil) async throws -> OEMAPI.SubmissionReceipt {
        var body = ["markerId": point.id, "poiHash": point.token ?? point.id, "poiType": point.type, "content": content]
        body["parentId"] = parentID
        return try await request("uploads/v1/comments", method: "POST", body: body)
    }
    @discardableResult static func edit(id: String, snapshotID: String, content: String) async throws -> OEMAPI.SubmissionReceipt {
        return try await request("uploads/v1/comments/\(id)/edit", method: "POST", body: ["parentSnapshotId": snapshotID, "content": content])
    }
    static func action(kind: String, id: String, action: String) async throws {
        guard ["images", "comments"].contains(kind), ["upvote", "downvote", "unvote", "flag", "unflag", "delete"].contains(action) else { return }
        let suffix = action == "delete" ? "" : "/" + action
        let _: OEMAPI.Empty = try await request("uploads/v1/\(kind)/\(id)\(suffix)", method: action == "delete" ? "DELETE" : "POST")
    }
    static func merge<T: Identifiable>(_ old: [T], _ incoming: [T], partial: Bool) -> [T] where T.ID: Hashable {
        guard partial else { return incoming }
        let replacements = Dictionary(incoming.map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
        let oldIDs = Set(old.map(\.id))
        return old.map { replacements[$0.id] ?? $0 } + incoming.filter { !oldIDs.contains($0.id) }
    }
}

#if DEBUG
/// In-memory responses use the production decoder and the regular state reconciliation.
@MainActor private enum PointDetailTransport {
    typealias Row = [String: Any]

    private static let editableID = "fixture-route"
    private static var snapshot = "route-1"
    private static var editedContent: String?
    private static var deleted: Set<String> = []
    private static var flags: Set<String> = []
    private static var votes: [String: Int] = [:]
    private static var newImages: [Row] = []
    private static var newComments: [Row] = []

    private static let viewer: Row = ["nickname": "Navigator", "publicUid": "100001AB", "avatar": 4]
    private static let visitor: Row = ["nickname": "Ridgewalker", "publicUid": "fixture-visitor", "avatar": 8]

    static func response(_ path: String, method: String, body: [String: String]?, query: [URLQueryItem],
                         fixture: LaunchOptions.PointDetailFixture) throws -> Data {
        let locale = LaunchOptions.panelLanguage ?? "en-US"
        let includeMine = query.contains { $0.name == "includeMine" && $0.value == "1" }
        let marker = query.first { $0.name == "markerId" }?.value
        let parts = Array(path.split(separator: "/").dropFirst(2)).map(String.init)
        if method != "GET" { return try json(write(parts, body: body ?? [:], fixture: fixture)) }
        if let marker, marker != LaunchOptions.detailPointID {
            let empty: Row = ["items": []]
            switch parts {
            case ["images"]: return try json(includeMine ? ["images": empty, "mine": empty] : empty)
            case ["comments"], ["comments", "mine"]: return try json(empty)
            default: throw notFound(parts)
            }
        }

        let images = fixture == .errors ? [] : publicImages()
        let mine = (images.filter { ($0["author"] as? Row)?["publicUid"] as? String == "100001AB" } +
                    [image("fixture-review-image", asset: "landscape", status: "pending_audit", author: viewer)] + newImages).filter { surviving($0) }
        let comments = LaunchOptions.pointDetailEmptyComments ? [] : commentRows(locale: locale)
        switch parts {
        case ["images"]:
            let batch: Row = ["items": images, "partial": fixture == .errors]
            guard includeMine else { return try json(batch) }
            let publicSection: Row = fixture == .errors
                ? ["error": ["message": "app.community.partialImages", "code": "READ_FAILED", "status": 503]]
                : batch
            return try json(["images": publicSection, "mine": ["items": fixture == .errors ? [] : mine]])
        case ["comments"]:
            return try json(["items": comments, "partial": fixture == .errors])
        case ["comments", "mine"]:
            let seeded = LaunchOptions.pointDetailEmptyComments ? [] : comments.filter { $0["id"] as? String == editableID } + [
                comment("fixture-review-comment", content: localized("There is another route from the north.", "北边还有一条路。", locale),
                        author: viewer, status: "pending_audit")
            ]
            return try json(["items": (seeded + newComments).filter { surviving($0) }])
        default:
            if parts.count == 2 {
                if parts[0] == "images", let item = images.first(where: { $0["id"] as? String == parts[1] }) {
                    return try json(["item": item])
                }
                if parts[0] == "comments", let path = commentPath(parts[1], in: comments), let last = path.last {
                    let replies = flatComments(last["replies"] as? [Row] ?? [])
                    return try json(["item": ["targetId": parts[1], "path": path.map(contextNode), "replies": replies,
                                                "repliesTruncated": false]])
                }
            }
            throw notFound(parts)
        }
    }

    private static func notFound(_ parts: [String]) -> OEMAPI.Failure {
        if parts.first == "images" { return .init(message: "Image not found.", status: 404, code: "NOT_FOUND") }
        return .init(message: "Comment not found.", status: 404, code: "COMMENT_NOT_FOUND")
    }

    private static func contextNode(_ row: Row) -> Row {
        var node = row
        node["replies"] = [Row]()
        return node
    }

    private static func flatComments(_ rows: [Row]) -> [Row] {
        rows.flatMap { [contextNode($0)] + flatComments($0["replies"] as? [Row] ?? []) }
    }

    private static func write(_ parts: [String], body: [String: String], fixture: LaunchOptions.PointDetailFixture) throws -> Row {
        let content = body["content"] ?? ""
        if parts == ["comments", editableID, "edit"] {
            if fixture == .conflict && snapshot == "route-1" { snapshot = "route-2" }
            guard body["parentSnapshotId"] == snapshot else {
                throw OEMAPI.Failure(message: "detail.comments.editConflict", status: 409, code: "COMMENT_EDIT_CONFLICT")
            }
            editedContent = content
            snapshot = UUID().uuidString
            return receipt(editableID, status: "active", snapshot: snapshot)
        }
        if parts.count == 1 {
            let id = "fixture-" + UUID().uuidString
            if parts == ["images"] {
                newImages.append(image(id, asset: "landscape", status: "pending_audit", author: viewer))
            } else if parts == ["comments"] {
                var pending = comment(id, content: content, author: viewer, status: "pending_audit")
                pending["parentId"] = body["parentId"]
                newComments.append(pending)
            }
            return receipt(id, status: "pending_audit", snapshot: id + "-snapshot")
        }
        if parts.count == 2 { deleted.insert(parts[1]) }
        if parts.count == 3 {
            let id = parts[1]
            switch parts[2] {
            case "flag": flags.insert(id)
            case "unflag": flags.remove(id)
            case "upvote": votes[id] = votes[id] == 1 ? 0 : 1
            case "downvote": votes[id] = votes[id] == -1 ? 0 : -1
            case "unvote": votes[id] = 0
            default: break
            }
        }
        return [:]
    }

    static func translation(comment: OEMAPI.Comment, targetLanguage: String) -> OEMAPI.Translations {
        .init(items: [.init(commentId: comment.id, snapshotId: comment.snapshotId,
                           translatedContent: localized("The path continues along the ridge.", "沿着山脊继续前进。", targetLanguage),
                           sourceLanguage: targetLanguage.hasPrefix("zh") ? "en" : "zh-CN",
                           targetLanguage: targetLanguage, error: nil)])
    }

    private static func publicImages() -> [Row] {
        [
            image("fixture-landscape", asset: "landscape", status: "active", author: visitor),
            image(LaunchOptions.detailImageID, asset: "portrait", status: "active", author: viewer)
        ].filter { surviving($0) }
    }

    private static func commentRows(locale: String) -> [Row] {
        let isChinese = locale.hasPrefix("zh")
        let latest = snapshot == "route-1" ? localized("Take the lower trail to the entrance.", "走下方小路可以到达入口。", locale)
            : localized("Take the lower trail after crossing the bridge.", "过桥后走下方小路。", locale)
        var deep = comment(LaunchOptions.detailCommentID, content: localized("The trail is still open from the east.", "东边的小路仍然可以通行。", locale), author: visitor)
        deep["parentId"] = "fixture-placeholder"
        deep["depth"] = 2
        let hidden: Row = ["id": "fixture-placeholder", "type": "placeholder", "markerId": LaunchOptions.detailPointID,
                           "parentId": editableID, "depth": 1, "replyCount": 1, "replies": [deep]]
        var translated = comment("fixture-translation", content: "沿着山脊继续前进。", author: visitor)
        translated["translatedContent"] = isChinese ? "沿着山脊继续前进。" : "Continue along the ridge."
        translated["content"] = isChinese ? "Continue along the ridge." : "沿着山脊继续前进。"
        translated["translationSourceLanguage"] = isChinese ? "en" : "zh-CN"
        let spoiler = localized("||[Hidden route](https://example.com/route)||\n[||Shortcut||](https://example.com/shortcut)\n[Field notes](https://example.com/notes)",
                                "||[隐藏路线](https://example.com/route)||\n[||捷径||](https://example.com/shortcut)\n[考察笔记](https://example.com/notes)", locale)
        return [
            comment(editableID, content: editedContent ?? latest, author: viewer, snapshotID: snapshot, replies: [hidden]),
            translated,
            comment("fixture-spoiler", content: spoiler, author: visitor)
        ].filter { surviving($0) }
    }

    private static func comment(_ id: String, content: String, author: Row, status: String = "active",
                                snapshotID: String? = nil, replies: [Row] = []) -> Row {
        ["id": id, "type": "comment", "markerId": LaunchOptions.detailPointID, "snapshotId": snapshotID ?? id + "-snapshot",
         "parentId": NSNull(), "depth": 0, "replyCount": replies.count,
         "content": content, "author": author, "createdAt": fixtureDate, "replies": replies.filter { surviving($0) },
         "viewerVote": votes[id] ?? 0, "score": 4 + (votes[id] ?? 0), "flagged": flags.contains(id), "status": status]
    }

    private static func image(_ id: String, asset: String, status: String, author: Row) -> Row {
        ["id": id, "markerId": LaunchOptions.detailPointID, "url": "fixture://" + asset, "content": NSNull(),
         "snapshotId": id + "-snapshot", "author": author, "createdAt": fixtureDate, "status": status,
         "upvoted": votes[id] == 1, "upvoteCount": 7 + (votes[id] ?? 0), "flagged": flags.contains(id)]
    }

    private static var fixtureDate: String {
        ISO8601DateFormatter().string(from: LaunchOptions.fixtureNow.addingTimeInterval(-7200))
    }

    private static func commentPath(_ id: String, in rows: [Row]) -> [Row]? {
        for row in rows {
            if row["id"] as? String == id { return [row] }
            if let path = commentPath(id, in: row["replies"] as? [Row] ?? []) { return [row] + path }
        }
        return nil
    }

    private static func surviving(_ row: Row) -> Bool {
        guard let id = row["id"] as? String else { return false }
        return !deleted.contains(id)
    }

    private static func receipt(_ id: String, status: String, snapshot: String) -> Row {
        ["submission": ["id": id, "status": status, "snapshotId": snapshot]]
    }

    private static func json(_ data: Row) throws -> Data { try JSONSerialization.data(withJSONObject: data) }

    private static func localized(_ english: String, _ chinese: String, _ locale: String) -> String {
        locale.hasPrefix("zh") ? chinese : english
    }
}
#endif

struct CommentEditConflict {
    private let id: String
    private let snapshotID: String?
    var latest: OEMAPI.Comment?

    init(editing: OEMAPI.Comment) {
        id = editing.id
        snapshotID = editing.snapshotId
    }

    func matches(_ editing: OEMAPI.Comment?) -> Bool {
        editing?.id == id && editing?.snapshotId == snapshotID
    }

    func accepts(_ comment: OEMAPI.Comment) -> Bool {
        comment.id == id && !comment.isPlaceholder && comment.snapshotId != nil
            && comment.snapshotId != snapshotID && ["active", "flagged"].contains(comment.status ?? "")
    }
}

@MainActor @Observable final class CommunityState {
    private(set) var images: [OEMAPI.PointImage] = []
    private(set) var mine: [OEMAPI.PointImage] = []
    private(set) var comments: [OEMAPI.Comment] = []
    private(set) var ownComments: [OEMAPI.Comment] = []
    private(set) var focusedImage: OEMAPI.PointImage?
    var imageFeed: [OEMAPI.PointImage] {
        if let focusedImage, !images.contains(where: { $0.id == focusedImage.id }) { return images + [focusedImage] }
        return images
    }
    private(set) var focusedID: String?
    private var revealID = UUID()
    private var focusTarget: ContentTarget?
    private(set) var loading = false
    private(set) var busy = false
    var imageError: String?
    var commentError: String?
    private struct OperationFeedback {
        let id: UUID
        var message: String?
    }
    private var operationFeedback: [ContentTarget.Kind: OperationFeedback] = [:]
    private(set) var editConflict: CommentEditConflict?
    var notice: String?
    private var pointID: String?
    private var sessionID: UUID?
    private var revision = UUID()
    private var work: Task<Void, Never>?
    private var reading: Task<Void, Never>?
    private var actionID = UUID()
    private var translations: [String: OEMAPI.Translation] = [:]
    private var translationVisibility: [String: (snapshot: String?, hidden: Bool)] = [:]
    private var translationTasks: [String: Task<Void, Never>] = [:]
    private var translationOwners: [String: UUID] = [:]
    private(set) var translating: Set<String> = []

    func isBound(to point: Catalog.Point, account: AccountState) -> Bool { pointID == point.id && sessionID == account.sessionID }
    func cancel() { translationTasks.values.forEach { $0.cancel() }; translationTasks = [:]; translationOwners = [:]; translations = [:]; translating = []; reading?.cancel(); reading = nil; revealID = UUID(); actionID = UUID(); work?.cancel(); work = nil; revision = UUID(); busy = false; loading = false }
    func load(point: Catalog.Point, account: AccountState, expected: UUID? = nil) async {
        let session = expected ?? account.sessionID
        guard !Task.isCancelled, account.sessionID == session else { return }
        if pointID != point.id || sessionID != session {
            cancel(); images = []; mine = []; comments = []; ownComments = []
            operationFeedback = [:]; translationVisibility = [:]; editConflict = nil; clearFocus()
        }
        pointID = point.id; sessionID = session
        reading?.cancel()
        let authenticated = account.user != nil
        let task = Task { await fetch(point: point, account: account, session: session, authenticated: authenticated) }
        reading = task
        await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
        if let focusTarget, focusTarget.kind == .image, !task.isCancelled, !Task.isCancelled, pointID == point.id, account.sessionID == session {
            await reveal(focusTarget, point: point, account: account)
        }
    }
    private func fetch(point: Catalog.Point, account: AccountState, session: UUID, authenticated: Bool) async {
        guard !Task.isCancelled, account.sessionID == session, sessionID == session, pointID == point.id else { return }
        let request = UUID(); revision = request
        loading = true; imageError = nil; commentError = nil
        defer { if revision == request && account.sessionID == session { loading = false } }
        let query = [URLQueryItem(name: "markerId", value: point.id), URLQueryItem(name: "scope", value: CommunityService.readScope)]
        // Bayes serves current eligibility for a single detail. This view excludes publicOnly.
        async let imageRead: Void = readImages(query: query + [.init(name: "view", value: "detail"), .init(name: "limit", value: "24")],
                                               authenticated: authenticated, account: account, session: session, request: request)
        async let commentRead: Void = readComments(query: query + [.init(name: "limit", value: "50"), .init(name: "replyLimit", value: "10")],
                                                   authenticated: authenticated, account: account, session: session, request: request)
        _ = await (imageRead, commentRead)
    }
    private func owns(_ request: UUID, _ session: UUID, _ account: AccountState) -> Bool { revision == request && sessionID == session && account.sessionID == session && !Task.isCancelled }
    private func readImages(query: [URLQueryItem], authenticated: Bool, account: AccountState, session: UUID, request: UUID) async {
        do {
            if authenticated {
                let result: OEMAPI.ImageSections = try await CommunityService.withAccess(account: account, session: session, authenticated: true) {
                    try await CommunityService.request("uploads/v1/images", query: query + [URLQueryItem(name: "includeMine", value: "1")])
                }
                guard owns(request, session, account) else { return }
                switch result.images {
                case .data(let data): images = CommunityService.merge(images, data.items ?? [], partial: data.partial == true); if data.partial == true { imageError = "app.community.partialImages" }
                case .failure(let error): imageError = error.message
                }
                switch result.mine {
                case .data(let data): mine = data.items ?? []
                case .failure(let error): imageError = [imageError, error.message].compactMap { $0 }.joined(separator: "\n")
                }
            } else {
                let data: OEMAPI.Batch<OEMAPI.PointImage> = try await CommunityService.withAccess(account: account, session: session, authenticated: false) {
                    try await CommunityService.request("uploads/v1/images", query: query)
                }
                guard owns(request, session, account) else { return }
                images = CommunityService.merge(images, data.items ?? [], partial: data.partial == true)
                if data.partial == true { imageError = "app.community.partialImages" }
            }
        } catch let failure as OEMAPI.Failure where authenticated && (failure.status == 401 || failure.status == 403) {
            guard owns(request, session, account) else { return }
            images = []; mine = []; focusedImage = nil
            await readImages(query: query, authenticated: false, account: account, session: session, request: request)
        } catch { if owns(request, session, account), !(error is CancellationError), (error as? URLError)?.code != .cancelled { imageError = error.localizedDescription } }
    }
    private func readComments(query: [URLQueryItem], authenticated: Bool, account: AccountState, session: UUID, request: UUID) async {
        do {
            let data: OEMAPI.Batch<OEMAPI.Comment> = try await CommunityService.withAccess(account: account, session: session, authenticated: authenticated) { try await CommunityService.request("uploads/v1/comments", query: query + (authenticated ? [] : [URLQueryItem(name: "publicOnly", value: "1")])) }
            guard owns(request, session, account) else { return }
            comments = CommunityService.merge(comments, data.items ?? [], partial: data.partial == true)
            if let focusedID, OEMAPI.Comment.find(focusedID, in: comments)?.canFocusFromLink != true {
                self.focusedID = nil
            }
            if data.partial == true { commentError = "app.community.partialComments" }
        } catch { if owns(request, session, account), !(error is CancellationError), (error as? URLError)?.code != .cancelled { commentError = error.localizedDescription } }
        if authenticated {
            do {
                let data: OEMAPI.Batch<OEMAPI.Comment> = try await CommunityService.withAccess(account: account, session: session, authenticated: true) {
                    try await CommunityService.request("uploads/v1/comments/mine", query: query.filter { $0.name != "replyLimit" })
                }
                guard owns(request, session, account) else { return }
                ownComments = data.items ?? []
            } catch { if owns(request, session, account), !(error is CancellationError), (error as? URLError)?.code != .cancelled { commentError = [commentError, error.localizedDescription].compactMap { $0 }.joined(separator: "\n") } }
        }
    }
    func clearFocus() { revealID = UUID(); focusTarget = nil; focusedImage = nil; focusedID = nil; notice = nil }
    func hasFocus(matching target: ContentTarget) -> Bool { focusTarget == target && focusedID == target.id }

    func reveal(_ target: ContentTarget, point: Catalog.Point, account: AccountState) async {
        guard pointID == point.id, sessionID == account.sessionID, !Task.isCancelled else { return }
        let session = account.sessionID
        let authenticated = account.user != nil
        if focusTarget != target { clearFocus() }
        focusTarget = target
        let request = UUID(); revealID = request
        if target.kind == .comment {
            await revealComment(target.id, marker: point.id, account: account, session: session,
                                authenticated: authenticated, request: request)
            return
        }
        let query = [URLQueryItem(name: "markerId", value: point.id), URLQueryItem(name: "scope", value: CommunityService.readScope)]
        do {
            if let available = (images + mine).first(where: { $0.id == target.id }) {
                focusedImage = available
                notice = target.snapshotID.flatMap { available.snapshotId == $0 ? nil : "app.community.updatedImage" }
                return
            }
            let response: OEMAPI.ImageItem = try await CommunityService.withAccess(account: account, session: session, authenticated: authenticated) {
                try await CommunityService.request("uploads/v1/images/\(target.id)", query: query)
            }
            guard revealID == request, account.sessionID == session, pointID == point.id, !Task.isCancelled else { return }
            guard response.item.markerId == point.id else { throw OEMAPI.Failure(message: "app.community.wrongImage") }
            focusedImage = response.item
            notice = target.snapshotID.flatMap { response.item.snapshotId == $0 ? nil : "app.community.updatedImage" }
        } catch {
            if revealID == request, account.sessionID == session, pointID == point.id, !Task.isCancelled,
               !(error is CancellationError), (error as? URLError)?.code != .cancelled {
                notice = error.localizedDescription
            }
        }
    }

    private func revealComment(_ id: String, marker: String, account: AccountState, session: UUID,
                               authenticated: Bool, request: UUID) async {
        focusedID = nil
        await reading?.value
        guard revealID == request, account.sessionID == session, pointID == marker, !Task.isCancelled else { return }
        if let comment = OEMAPI.Comment.find(id, in: comments), comment.markerId == marker {
            if comment.canFocusFromLink { focusedID = id }
            return
        }

        let feedRevision = revision
        let query = [URLQueryItem(name: "markerId", value: marker)]
        // Like Atlos, an unavailable link leaves the marker's Comments tab open.
        let response: OEMAPI.CommentContext? = try? await CommunityService.withAccess(account: account, session: session, authenticated: authenticated) {
            try await CommunityService.request("uploads/v1/comments/\(id)", query: query)
        }
        guard revealID == request, pointID == marker, owns(feedRevision, session, account),
              let merged = response?.item.merging(into: comments, markerID: marker, targetID: id),
              let comment = OEMAPI.Comment.find(id, in: merged) else { return }
        comments = merged
        if comment.canFocusFromLink { focusedID = id }
    }
    func toggleTranslation(_ comment: OEMAPI.Comment) {
        translationVisibility[comment.id] = (comment.snapshotId, comment.showsTranslation)
    }

    func translated(_ nodes: [OEMAPI.Comment], language: String) -> [OEMAPI.Comment] {
        guard !translations.isEmpty || !translating.isEmpty || !translationVisibility.isEmpty else { return nodes }
        return nodes.map { original in
            var node = original
            node.replies = translated(node.replies, language: language)
            if let translation = translations[node.id], translation.snapshotId == node.snapshotId, CommunityService.translationLanguage(translation.targetLanguage).caseInsensitiveCompare(CommunityService.translationLanguage(language)) == .orderedSame {
                node.translatedContent = translation.translatedContent
                node.translationSourceLanguage = translation.sourceLanguage
                node.translationStatus = translation.error == nil ? nil : "failed"
            }
            if translating.contains(node.id) { node.translationStatus = "translating" }
            if let visibility = translationVisibility[node.id], visibility.snapshot == node.snapshotId {
                node.translationHidden = visibility.hidden
            }
            return node
        }
    }
    func operationMessage(in area: ContentTarget.Kind) -> String? { operationFeedback[area]?.message }

    func clearOperationMessage(in area: ContentTarget.Kind) { operationFeedback[area] = nil }

    func clearEditConflict() { editConflict = nil }

    private func beginOperation(in area: ContentTarget.Kind) -> UUID {
        let id = UUID()
        operationFeedback[area] = OperationFeedback(id: id)
        return id
    }

    private func report(_ message: String, in area: ContentTarget.Kind, for id: UUID) {
        guard operationFeedback[area]?.id == id else { return }
        operationFeedback[area]?.message = message
    }

    func translate(_ comment: OEMAPI.Comment, language: String, account: AccountState) {
        guard !comment.isPlaceholder, comment.snapshotId != nil, !translating.contains(comment.id) else { return }
        let session = account.sessionID; let marker = pointID; let authenticated = account.user != nil
        let request = beginOperation(in: .comment)
        translationOwners[comment.id] = request
        translating.insert(comment.id)
        translationTasks[comment.id] = Task {
            guard translationOwners[comment.id] == request, account.sessionID == session, pointID == marker, !Task.isCancelled else { return }
            defer { if translationOwners[comment.id] == request, account.sessionID == session, pointID == marker { translating.remove(comment.id); translationTasks[comment.id] = nil } }
            do {
                struct Request: Encodable { let commentIds: [String]; let targetLanguage: String; let cachedOnly: Bool }
                let targetLanguage = CommunityService.translationLanguage(language)
                let response: OEMAPI.Translations = try await CommunityService.withAccess(account: account, session: session, authenticated: authenticated) {
                    #if DEBUG
                    if LaunchOptions.pointDetailFixture != nil {
                        return PointDetailTransport.translation(comment: comment, targetLanguage: targetLanguage)
                    }
                    #endif
                    return try await OEMAPI.post("uploads/v1/comments/translations", payload: Request(commentIds: [comment.id], targetLanguage: targetLanguage, cachedOnly: !authenticated))
                }
                guard translationOwners[comment.id] == request, account.sessionID == session, pointID == marker, !Task.isCancelled else { return }
                guard let result = response.items.first(where: { $0.commentId == comment.id && $0.snapshotId == comment.snapshotId }) else {
                    report("app.community.translationUnavailable", in: .comment, for: request)
                    return
                }
                if let error = result.error { report(error, in: .comment, for: request) }
                translations[comment.id] = result
            } catch {
                if translationOwners[comment.id] == request, account.sessionID == session, pointID == marker,
                   !Task.isCancelled, !(error is CancellationError), (error as? URLError)?.code != .cancelled {
                    report(error.localizedDescription, in: .comment, for: request)
                }
            }
        }
    }
    func perform(point: Catalog.Point, account: AccountState, area: ContentTarget.Kind = .comment,
                 editing: OEMAPI.Comment? = nil, onSuccess: @escaping @MainActor () -> Void = {},
                 errorMessage: @escaping @MainActor (Error) -> String = { $0.localizedDescription },
                 operation: @escaping @MainActor () async throws -> Void) {
        guard !busy, account.user != nil, isBound(to: point, account: account) else { return }
        let session = account.sessionID
        let marker = point.id
        let action = beginOperation(in: area)
        actionID = action
        busy = true
        work = Task {
            guard actionID == action, account.sessionID == session, pointID == marker, !Task.isCancelled else { return }
            defer { if actionID == action && account.sessionID == session && pointID == marker { busy = false } }
            do {
                try await CommunityService.withAccess(account: account, session: session, authenticated: true, operation: operation)
                guard actionID == action, account.sessionID == session, pointID == marker, !Task.isCancelled else { return }
                onSuccess()
                await load(point: point, account: account)
            } catch {
                guard actionID == action, account.sessionID == session, pointID == marker, !Task.isCancelled, !(error is CancellationError), (error as? URLError)?.code != .cancelled else { return }
                let failure = error as? OEMAPI.Failure
                if let editing, failure?.status == 409, failure?.code == "COMMENT_EDIT_CONFLICT" {
                    editConflict = CommentEditConflict(editing: editing)
                    report("detail.comments.editConflict", in: area, for: action)
                } else {
                    report(errorMessage(error), in: area, for: action)
                }
                // A vote is a toggle: reconcile after an uncertain response, never auto-repeat it.
                await load(point: point, account: account)
                if let editing, var conflict = editConflict, conflict.matches(editing), actionID == action {
                    conflict.latest = await latestEditableComment(for: editing.id, conflict: conflict, point: point, account: account, session: session)
                    guard actionID == action, sessionID == session, account.sessionID == session,
                          pointID == marker, !Task.isCancelled else { return }
                    editConflict = conflict
                }
            }
        }
    }

    private func latestEditableComment(for id: String, conflict: CommentEditConflict, point: Catalog.Point,
                                       account: AccountState, session: UUID) async -> OEMAPI.Comment? {
        func find(in nodes: [OEMAPI.Comment]) -> OEMAPI.Comment? {
            for node in nodes {
                if conflict.accepts(node) { return node }
                if let match = find(in: node.replies) { return match }
            }
            return nil
        }
        if let match = find(in: comments) ?? find(in: ownComments) { return match }

        let query = [URLQueryItem(name: "markerId", value: point.id), URLQueryItem(name: "scope", value: CommunityService.readScope)]
        // The context endpoint looks up the current public snapshot independently of list limits.
        let response: OEMAPI.CommentContext? = try? await CommunityService.withAccess(account: account, session: session, authenticated: true) {
            try await CommunityService.request("uploads/v1/comments/\(id)", query: query)
        }
        guard let context = response?.item, context.targetId == id,
              let latest = context.path.last, latest.markerId == point.id, conflict.accepts(latest) else { return nil }
        return latest
    }
}

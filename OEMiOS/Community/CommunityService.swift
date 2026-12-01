import Foundation
import Observation

/// Submission identities own reports; edits always name the observed snapshot.
enum CommunityService {
    @MainActor static func withAccess<T>(account: AccountState, session: UUID, authenticated: Bool, operation: () async throws -> T) async throws -> T {
        guard account.sessionID == session, !Task.isCancelled else { throw CancellationError() }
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
    @discardableResult static func upload(point: Catalog.Point, data: Data, mime: String, filename: String, caption: String) async throws -> OEMAPI.SubmissionReceipt {
        guard data.count > 0, data.count <= maximumUploadBytes else { throw OEMAPI.Failure(message: "app.upload.size") }
        guard ["image/jpeg", "image/png", "image/webp", "image/avif", "image/heic", "image/heif"].contains(mime.lowercased()) else { throw OEMAPI.Failure(message: "app.upload.type") }
        let boundary = "OEM-" + UUID().uuidString
        var body = Data()
        func append(_ text: String) { body.append(Data(text.utf8)) }
        for (key, value) in [("markerId", point.id), ("poiHash", point.token ?? point.id), ("poiType", point.type), ("content", caption)] {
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
        return try await OEMAPI.request("uploads/v1/comments", method: "POST", body: body)
    }
    @discardableResult static func edit(id: String, snapshotID: String, content: String) async throws -> OEMAPI.SubmissionReceipt {
        return try await OEMAPI.request("uploads/v1/comments/\(id)/edit", method: "POST", body: ["parentSnapshotId": snapshotID, "content": content])
    }
    static func action(kind: String, id: String, action: String) async throws {
        guard ["images", "comments"].contains(kind), ["upvote", "downvote", "unvote", "flag", "unflag", "delete"].contains(action) else { return }
        let suffix = action == "delete" ? "" : "/" + action
        let _: OEMAPI.Empty = try await OEMAPI.request("uploads/v1/\(kind)/\(id)\(suffix)", method: action == "delete" ? "DELETE" : "POST")
    }
    static func merge<T: Identifiable>(_ old: [T], _ incoming: [T], partial: Bool) -> [T] where T.ID: Hashable {
        guard partial else { return incoming }
        let replacements = Dictionary(incoming.map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
        let oldIDs = Set(old.map(\.id))
        return old.map { replacements[$0.id] ?? $0 } + incoming.filter { !oldIDs.contains($0.id) }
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
    private(set) var focusedComments: [OEMAPI.Comment]?
    private(set) var focusedID: String?
    private(set) var contextTruncated = false
    private var revealID = UUID()
    private var focusTarget: ContentTarget?
    private(set) var loading = false
    private(set) var busy = false
    var imageError: String?
    var commentError: String?
    var operationError: String?
    var notice: String?
    private var pointID: String?
    private var sessionID: UUID?
    private var revision = UUID()
    private var work: Task<Void, Never>?
    private var reading: Task<Void, Never>?
    private var actionID = UUID()
    private var translations: [String: OEMAPI.Translation] = [:]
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
            operationError = nil; notice = nil; clearFocus()
        }
        pointID = point.id; sessionID = session
        reading?.cancel()
        let authenticated = account.user != nil
        let task = Task { await fetch(point: point, account: account, session: session, authenticated: authenticated) }
        reading = task
        await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
        if let focusTarget, !task.isCancelled, !Task.isCancelled, pointID == point.id, account.sessionID == session {
            await reveal(focusTarget, point: point, account: account)
        }
    }
    private func fetch(point: Catalog.Point, account: AccountState, session: UUID, authenticated: Bool) async {
        guard !Task.isCancelled, account.sessionID == session, sessionID == session, pointID == point.id else { return }
        let request = UUID(); revision = request
        loading = true; imageError = nil; commentError = nil
        defer { if revision == request && account.sessionID == session { loading = false } }
        let query = [URLQueryItem(name: "markerId", value: point.id), URLQueryItem(name: "scope", value: CommunityService.readScope), URLQueryItem(name: "limit", value: "24")]
        async let imageRead: Void = readImages(query: query, authenticated: authenticated, account: account, session: session, request: request)
        async let commentRead: Void = readComments(query: [URLQueryItem(name: "markerId", value: point.id), URLQueryItem(name: "scope", value: CommunityService.readScope), URLQueryItem(name: "limit", value: "50"), URLQueryItem(name: "replyLimit", value: "10")], authenticated: authenticated, account: account, session: session, request: request)
        _ = await (imageRead, commentRead)
    }
    private func owns(_ request: UUID, _ session: UUID, _ account: AccountState) -> Bool { revision == request && sessionID == session && account.sessionID == session && !Task.isCancelled }
    private func readImages(query: [URLQueryItem], authenticated: Bool, account: AccountState, session: UUID, request: UUID) async {
        do {
            if authenticated {
                let result: OEMAPI.ImageSections = try await account.withSession(expected: session) { try await OEMAPI.request("uploads/v1/images", query: query + [URLQueryItem(name: "includeMine", value: "1")]) }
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
                let data: OEMAPI.Batch<OEMAPI.PointImage> = try await OEMAPI.withAnonymous { try await OEMAPI.request("uploads/v1/images", query: query + [URLQueryItem(name: "publicOnly", value: "1")]) }
                guard owns(request, session, account) else { return }
                images = CommunityService.merge(images, data.items ?? [], partial: data.partial == true)
                if data.partial == true { imageError = "app.community.partialImages" }
            }
        } catch { if owns(request, session, account), !(error is CancellationError), (error as? URLError)?.code != .cancelled { imageError = error.localizedDescription } }
    }
    private func readComments(query: [URLQueryItem], authenticated: Bool, account: AccountState, session: UUID, request: UUID) async {
        do {
            let data: OEMAPI.Batch<OEMAPI.Comment> = try await CommunityService.withAccess(account: account, session: session, authenticated: authenticated) { try await OEMAPI.request("uploads/v1/comments", query: query + (authenticated ? [] : [URLQueryItem(name: "publicOnly", value: "1")])) }
            guard owns(request, session, account) else { return }
            comments = CommunityService.merge(comments, data.items ?? [], partial: data.partial == true)
            if data.partial == true { commentError = "app.community.partialComments" }
        } catch { if owns(request, session, account), !(error is CancellationError), (error as? URLError)?.code != .cancelled { commentError = error.localizedDescription } }
        if authenticated {
            do {
                let data: OEMAPI.Batch<OEMAPI.Comment> = try await account.withSession(expected: session) { try await OEMAPI.request("uploads/v1/comments/mine", query: query.filter { $0.name != "replyLimit" }) }
                guard owns(request, session, account) else { return }
                ownComments = data.items ?? []
            } catch { if owns(request, session, account), !(error is CancellationError), (error as? URLError)?.code != .cancelled { commentError = [commentError, error.localizedDescription].compactMap { $0 }.joined(separator: "\n") } }
        }
    }
    func clearFocus() { revealID = UUID(); focusTarget = nil; focusedImage = nil; focusedComments = nil; focusedID = nil; contextTruncated = false }
    func reveal(_ target: ContentTarget, point: Catalog.Point, account: AccountState) async {
        guard pointID == point.id, sessionID == account.sessionID else { return }
        let session = account.sessionID
        let authenticated = account.user != nil
        focusTarget = target
        let request = UUID(); revealID = request
        let query = [URLQueryItem(name: "markerId", value: point.id), URLQueryItem(name: "scope", value: CommunityService.readScope)]
        do {
            if target.kind == .image {
                if let available = (images + mine).first(where: { $0.id == target.id }) {
                    focusedImage = available
                    if let snapshot = target.snapshotID, available.snapshotId != snapshot { notice = "app.community.updatedImage" }
                    return
                }
                let response: OEMAPI.ImageItem = try await CommunityService.withAccess(account: account, session: session, authenticated: authenticated) { try await OEMAPI.request("uploads/v1/images/\(target.id)", query: query + (authenticated ? [] : [URLQueryItem(name: "publicOnly", value: "1")])) }
                guard revealID == request, account.sessionID == session, pointID == point.id, !Task.isCancelled else { return }
                guard response.item.markerId == point.id else { throw OEMAPI.Failure(message: "app.community.wrongImage") }
                focusedImage = response.item
                if let snapshot = target.snapshotID, response.item.snapshotId != snapshot { notice = "app.community.updatedImage" }
            } else {
                let response: OEMAPI.CommentContext = try await CommunityService.withAccess(account: account, session: session, authenticated: authenticated) { try await OEMAPI.request("uploads/v1/comments/\(target.id)", query: query + (authenticated ? [] : [URLQueryItem(name: "publicOnly", value: "1")])) }
                guard revealID == request, account.sessionID == session, pointID == point.id, !Task.isCancelled else { return }
                guard response.item.targetId == target.id, response.item.path.allSatisfy({ $0.markerId == point.id }) else { throw OEMAPI.Failure(message: "app.community.wrongComment") }
                var branch = response.item.replies
                for var node in response.item.path.reversed() { node.replies = branch; branch = [node] }
                focusedComments = branch; focusedID = target.id; contextTruncated = response.item.repliesTruncated
                if let snapshot = target.snapshotID, response.item.path.last?.snapshotId != snapshot { notice = "app.community.updatedComment" }
            }
        } catch {
            if revealID == request, account.sessionID == session, pointID == point.id, !Task.isCancelled, !(error is CancellationError) { operationError = error.localizedDescription }
        }
    }
    func translated(_ nodes: [OEMAPI.Comment], language: String) -> [OEMAPI.Comment] {
        nodes.map { original in
            var node = original
            node.replies = translated(node.replies, language: language)
            if let translation = translations[node.id], translation.snapshotId == node.snapshotId, CommunityService.translationLanguage(translation.targetLanguage).caseInsensitiveCompare(CommunityService.translationLanguage(language)) == .orderedSame {
                node.translatedContent = translation.translatedContent
                node.translationSourceLanguage = translation.sourceLanguage
                node.translationStatus = translation.error == nil ? nil : "failed"
            }
            if translating.contains(node.id) { node.translationStatus = "translating" }
            return node
        }
    }
    func translate(_ comment: OEMAPI.Comment, language: String, account: AccountState) {
        guard !comment.isPlaceholder, comment.snapshotId != nil, !translating.contains(comment.id) else { return }
        let session = account.sessionID; let marker = pointID; let authenticated = account.user != nil
        let request = UUID(); translationOwners[comment.id] = request
        translating.insert(comment.id)
        translationTasks[comment.id] = Task {
            guard translationOwners[comment.id] == request, account.sessionID == session, pointID == marker, !Task.isCancelled else { return }
            defer { if translationOwners[comment.id] == request, account.sessionID == session, pointID == marker { translating.remove(comment.id); translationTasks[comment.id] = nil } }
            do {
                struct Request: Encodable { let commentIds: [String]; let targetLanguage: String; let cachedOnly: Bool }
                let response: OEMAPI.Translations = try await CommunityService.withAccess(account: account, session: session, authenticated: authenticated) { try await OEMAPI.post("uploads/v1/comments/translations", payload: Request(commentIds: [comment.id], targetLanguage: CommunityService.translationLanguage(language), cachedOnly: !authenticated)) }
                guard translationOwners[comment.id] == request, account.sessionID == session, pointID == marker, !Task.isCancelled else { return }
                guard let result = response.items.first(where: { $0.commentId == comment.id && $0.snapshotId == comment.snapshotId }) else { operationError = "app.community.translationUnavailable"; return }
                if let error = result.error { operationError = error }
                translations[comment.id] = result
            } catch { if translationOwners[comment.id] == request, account.sessionID == session, pointID == marker, !Task.isCancelled, !(error is CancellationError) { operationError = error.localizedDescription } }
        }
    }
    func perform(point: Catalog.Point, account: AccountState, success: String, onSuccess: @escaping @MainActor () -> Void = {}, onFailure: @escaping @MainActor (Error) -> Void = { _ in }, operation: @escaping @MainActor () async throws -> Void) {
        guard !busy, account.user != nil else { return }
        let session = account.sessionID
        let marker = point.id
        let action = UUID(); actionID = action
        busy = true; operationError = nil; notice = nil
        work = Task {
            guard actionID == action, account.sessionID == session, pointID == marker, !Task.isCancelled else { return }
            defer { if actionID == action && account.sessionID == session && pointID == marker { busy = false } }
            do {
                try await account.withSession(expected: session, operation: operation)
                guard actionID == action, account.sessionID == session, pointID == marker, !Task.isCancelled else { return }
                notice = success
                onSuccess()
                await load(point: point, account: account)
            } catch {
                guard actionID == action, account.sessionID == session, pointID == marker, !Task.isCancelled, !(error is CancellationError), (error as? URLError)?.code != .cancelled else { return }
                operationError = error.localizedDescription
                onFailure(error)
                // A vote is a toggle: reconcile after an uncertain response, never auto-repeat it.
                await load(point: point, account: account)
            }
        }
    }
}

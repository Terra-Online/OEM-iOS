import SwiftUI
import UIKit
import PhotosUI
import UniformTypeIdentifiers
import ImageIO

struct PointCommunity: View {
    let point: Catalog.Point
    @Environment(AccountState.self) private var account
    @Environment(MapState.self) private var map
    @State private var state = CommunityState()
    @State private var draft = ""
    @State private var mineOnly = false
    @State private var editing: OEMAPI.Comment?
    @State private var editingConflict = false
    @State private var replying: OEMAPI.Comment?
    @State private var deletion: CommunityDeletion?
    @State private var pickingPhoto: PhotosPickerItem?
    @State private var importing = false
    @State private var selectedFile: CommunityUpload?
    @State private var caption = ""
    @State private var selectionError: String?
    @State private var operationError: String?
    @State private var duplicatePoint: String?
    private var uploadable: Bool { map.isCollectible(point) }
    private var hasImageContent: Bool {
        !(mineOnly ? state.mine : state.imageFeed).isEmpty || (uploadable && account.user != nil)
    }
    private var target: ContentTarget? { map.navigationTarget?.pointID == point.id ? map.navigationTarget?.content : nil }
    private var pageKey: String { point.id + account.sessionID.uuidString }
    private var scrollTarget: String? {
        guard let target else { return nil }
        if target.kind == .comment { return state.focusedID }
        let images = mineOnly ? state.mine : state.imageFeed
        return images.contains(where: { $0.id == target.id }) ? "point-images" : nil
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
        if state.isBound(to: point, account: account) {
        VStack(alignment: .leading, spacing: 12) {
            if state.loading { ProgressView() }
            if account.user != nil { Toggle(map.ui("app.community.mine"), isOn: $mineOnly).font(.subheadline) }
            if hasImageContent { imageContent.id("point-images") }
            VStack(alignment: .leading, spacing: 8) {
                Text(map.ui("detail.tabs.comments")).font(.title3.bold()).id("point-comments")
                if let notice = state.notice { Text(map.message(notice)).font(.footnote).foregroundStyle(.secondary) }
                commentContent
            }.padding(.top, hasImageContent ? 12 : 0)
        }
        .preference(key: BottomScrollTarget.self, value: scrollTarget)
        } else { ProgressView().frame(maxWidth: .infinity) }
        }
        .task(id: pageKey) {
            draft = ""; editing = nil; editingConflict = false; replying = nil; deletion = nil; selectedFile = nil; pickingPhoto = nil; caption = ""; mineOnly = false; duplicatePoint = nil; importing = false; selectionError = nil; operationError = nil
            await state.load(point: point, account: account)
            await reveal()
        }
        .font(.body)
        .onDisappear { state.cancel() }
        .task(id: target) { await reveal() }
        .task(id: pickingPhoto) {
            guard let photo = pickingPhoto else { return }
            let owner = account.sessionID
            do {
                guard let data = try await photo.loadTransferable(type: Data.self) else { return }
                guard account.sessionID == owner, !Task.isCancelled else { return }
                let type = photo.supportedContentTypes.first { $0.conforms(to: .image) }
                let mime = type?.preferredMIMEType ?? "image/jpeg"
                selectedFile = try CommunityUpload(data: data, mime: mime, filename: "photo." + (type?.preferredFilenameExtension ?? "jpg"))
                selectionError = nil
            } catch { if account.sessionID == owner, !Task.isCancelled { selectionError = uploadError(error) } }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.image]) { result in
            do {
                let url = try result.get()
                let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
                let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                guard size <= CommunityService.maximumUploadBytes else { throw OEMAPI.Failure(message: "", code: "fileTooLarge") }
                let type = UTType(filenameExtension: url.pathExtension)
                selectedFile = try CommunityUpload(data: Data(contentsOf: url), mime: type?.preferredMIMEType ?? "", filename: url.lastPathComponent)
                selectionError = nil
            } catch { selectionError = uploadError(error) }
        }
        .confirmationDialog(map.ui("common.delete"), isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } })) {
            if let deletion {
                Button(map.ui("common.delete"), role: .destructive) { perform { try await CommunityService.action(kind: deletion.kind, id: deletion.id, action: "delete") }; self.deletion = nil }
            }
            Button(map.ui("language.cancel"), role: .cancel) { deletion = nil }
        }
    }
    private var imageContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            let images = mineOnly ? state.mine : state.imageFeed
            if !images.isEmpty { PointImageCarousel(images: images, target: target?.kind == .image ? target : nil) { image in
                imageActions(image)
            }.id(point.id) }
            if uploadable {
                if account.user != nil {
                    HStack {
                        let photoLabel = map.ui("app.community.photos")
                        PhotosPicker(selection: $pickingPhoto, matching: .images, preferredItemEncoding: .current) { Label(photoLabel, systemImage: "photo") }
                        Button(map.ui("app.community.file")) { importing = true }
                    }.disabled(state.busy)
                    if let file = selectedFile {
                        CommunityUploadPreview(data: file.data).id(file.id)
                        Text(file.filename + " · " + ByteCountFormatter.string(fromByteCount: Int64(file.data.count), countStyle: .file)).font(.caption)
                        TextField(map.ui("app.community.caption"), text: $caption, axis: .vertical)
                        HStack {
                            Button(map.ui(state.busy ? "detail.uploading" : "detail.comments.submit")) {
                                let content = caption
                                var receipt: OEMAPI.SubmissionReceipt?
                                perform(onSuccess: { selectedFile = nil; pickingPhoto = nil; caption = ""; mineOnly = true; duplicatePoint = receipt?.duplicatePoi?.markerId }, onFailure: { error in
                                    operationError = uploadError(error) ?? map.ui("detail.errors.uploadFailed")
                                }) {
                                    receipt = try await CommunityService.upload(point: point, data: file.data, mime: file.mime, filename: file.filename, caption: content)
                                }
                            }.disabled(state.busy || caption.utf16.count > 1000)
                            Button(map.ui("language.cancel")) { selectedFile = nil; pickingPhoto = nil; caption = "" }.disabled(state.busy)
                        }
                    }
                    if let duplicatePoint {
                        Button(map.ui("app.community.point")) { _ = map.openMarker(duplicatePoint) }
                    }
                }
            }
        }
    }
    private var commentContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            if state.focusedComments != nil {
                Button(map.ui("app.community.all")) { state.clearFocus(); if map.navigationTarget?.pointID == point.id { map.navigationTarget = nil } }
            }
            let comments = state.translated(mineOnly ? state.ownComments : state.focusedComments ?? state.comments, language: map.language)
            if !comments.isEmpty {
                CommentThread(comments: comments, highlighted: state.focusedID) { comment in
                    commentActions(comment)
                }
            }
            if !state.loading && state.commentError == nil && (mineOnly ? state.ownComments : state.comments).isEmpty { OEMRichText(html: map.ui("detail.comments.emptyWithRule", ["link": map.docsURL("community-guidelines").absoluteString])) }
            if account.user != nil {
                if let current = editing ?? replying {
                    HStack {
                        Text(map.ui(editing != nil ? "detail.comments.edit" : "detail.comments.reply") + " · " + (current.author?.nickname ?? ""))
                        Spacer()
                        Button(map.ui("language.cancel")) { editing = nil; editingConflict = false; replying = nil; draft = "" }
                    }.font(.caption)
                }
                if editingConflict, let editing {
                    if let latest = CommentTree.display(state.comments, collapsed: []).map(\.comment).first(where: { $0.id == editing.id && $0.snapshotId != nil && ["active", "flagged"].contains($0.status ?? "") }) {
                        DisclosureGroup(map.ui("app.community.latest")) { CommunityContent(source: latest.content ?? "") }
                        Button(map.ui("app.community.rebase")) { self.editing = latest; editingConflict = false }
                    }
                }
                CommunityEditor(text: $draft).disabled(state.busy)
                Button(map.ui(state.busy ? "common.loading" : editing != nil ? "detail.comments.submitEdit" : "detail.comments.submit")) {
                    let content = draft
                    let edit = editing; let reply = replying
                    perform(errorKey: editing != nil ? "detail.comments.editFailed" : "detail.comments.submitFailed", onSuccess: {
                        draft = ""; editing = nil; replying = nil
                    }, onFailure: { error in
                        if (error as? OEMAPI.Failure)?.code == "COMMENT_EDIT_CONFLICT" {
                            editingConflict = true
                            operationError = map.ui("detail.comments.editConflict")
                        }
                    }) {
                        if let edit, let snapshot = edit.snapshotId { _ = try await CommunityService.edit(id: edit.id, snapshotID: snapshot, content: content) }
                        else { _ = try await CommunityService.comment(point: point, content: content, parentID: reply?.id) }
                    }
                }.disabled(state.busy || editingConflict || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || CommentInline.parse(draft).reduce(0, { $0 + $1.sourceCount }) > 500 || draft.utf16.count > 2250)
            }
        }
    }
    @ViewBuilder private func imageActions(_ image: OEMAPI.PointImage) -> some View {
        if account.user != nil {
        HStack(spacing: 14) {
            if mineOnly, let status = image.status, !["active", "flagged"].contains(status) {
                Text(CommunityStatus.label(status, map: map)).font(.caption)
            }
                if ["active", "flagged"].contains(image.status ?? "") {
                    Button { perform { try await CommunityService.action(kind: "images", id: image.id, action: image.upvoted == true ? "unvote" : "upvote") } } label: { Label(String(image.upvoteCount ?? 0), systemImage: image.upvoted == true ? "hand.thumbsup.fill" : "hand.thumbsup") }
                    Button(map.ui(image.flagged == true ? "detail.viewer.unflag" : "detail.viewer.flag")) { perform { try await CommunityService.action(kind: "images", id: image.id, action: image.flagged == true ? "unflag" : "flag") } }
                }
                if image.author?.publicUid == account.user?.uid { Button(map.ui("common.delete"), role: .destructive) { deletion = CommunityDeletion(kind: "images", id: image.id) } }
        }.font(.caption).disabled(state.busy)
        }
    }
    @ViewBuilder private func commentActions(_ comment: OEMAPI.Comment) -> some View {
        if !comment.isPlaceholder, account.user != nil {
            HStack(spacing: 12) {
                if ["active", "flagged"].contains(comment.status ?? "") {
                    Button { perform { try await CommunityService.action(kind: "comments", id: comment.id, action: "upvote") } } label: { Label(String(comment.score ?? 0), systemImage: comment.viewerVote == 1 ? "hand.thumbsup.fill" : "hand.thumbsup") }
                    Button { perform { try await CommunityService.action(kind: "comments", id: comment.id, action: "downvote") } } label: { Image(systemName: comment.viewerVote == -1 ? "hand.thumbsdown.fill" : "hand.thumbsdown") }
                    Button(map.ui("detail.comments.reply")) { replying = comment; editing = nil; editingConflict = false; draft = "" }
                    Button(map.ui("detail.comments.translate")) { state.translate(comment, language: map.language, account: account) }.disabled(state.translating.contains(comment.id))
                    Menu {
                        Button(map.ui(comment.flagged == true ? "detail.viewer.unflag" : "detail.viewer.flag")) { perform { try await CommunityService.action(kind: "comments", id: comment.id, action: comment.flagged == true ? "unflag" : "flag") } }
                        if comment.author?.publicUid == account.user?.uid || account.user?.role == "a", comment.snapshotId != nil {
                            Button(map.ui("detail.comments.edit")) { editing = comment; editingConflict = false; replying = nil; draft = comment.content ?? "" }
                        }
                        if comment.author?.publicUid == account.user?.uid { Button(map.ui("common.delete"), role: .destructive) { deletion = CommunityDeletion(kind: "comments", id: comment.id) } }
                    } label: { Image(systemName: "ellipsis") }
                } else if comment.author?.publicUid == account.user?.uid {
                    Button(map.ui("common.delete"), role: .destructive) { deletion = CommunityDeletion(kind: "comments", id: comment.id) }
                }
            }.font(.caption).disabled(state.busy)
        }
    }
    private func uploadError(_ error: Error) -> String? {
        guard let code = (error as? OEMAPI.Failure)?.code, map.messages.ui["detail.errors." + code] != nil else { return nil }
        return map.ui("detail.errors." + code)
    }
    private func perform(errorKey: String? = nil, onSuccess: @escaping @MainActor () -> Void = {}, onFailure: @escaping @MainActor (Error) -> Void = { _ in }, operation: @escaping @MainActor () async throws -> Void) {
        operationError = nil
        state.perform(point: point, account: account, success: "", onSuccess: onSuccess, onFailure: { error in
            if let errorKey { operationError = map.ui(errorKey) }
            onFailure(error)
        }, operation: operation)
    }
    private func reveal() async {
        guard let target else { state.clearFocus(); return }
        mineOnly = false
        await state.reveal(target, point: point, account: account)
    }
}

struct CommunityDeletion: Identifiable { let kind: String; let id: String }
struct CommunityUpload {
    let id = UUID()
    let data: Data
    let mime: String
    let filename: String
    init(data: Data, mime: String, filename: String) throws {
        guard data.count > 0 && data.count <= CommunityService.maximumUploadBytes else { throw OEMAPI.Failure(message: "", code: "fileTooLarge") }
        let lower = mime.lowercased()
        guard ["image/jpeg", "image/png", "image/webp", "image/avif", "image/heic", "image/heif"].contains(lower) else { throw OEMAPI.Failure(message: "", code: "unsupportedType") }
        self.data = data; self.mime = lower; self.filename = filename
    }
}

private struct CommunityUploadPreview: View {
    let data: Data
    @Environment(\.displayScale) private var displayScale
    @State private var preview: UIImage?

    var body: some View {
        ZStack {
            if let preview {
                Image(uiImage: preview).resizable().scaledToFit().frame(maxHeight: 180)
            }
        }
        .task {
            let thumbnail = await CommunityThumbnail.load(data, maxPixels: Int((240 * displayScale).rounded(.up)))
            guard !Task.isCancelled, let thumbnail else { return }
            preview = UIImage(cgImage: thumbnail.image)
        }
    }
}
@MainActor enum CommunityStatus {
    static func label(_ status: String, map: MapState) -> String {
        let key = "app.review." + status
        return map.messages.ui[key] == nil ? status : map.ui(key)
    }
}


private struct PointImageCarousel: View {
    let images: [OEMAPI.PointImage]
    var target: ContentTarget? = nil
    var actions: (OEMAPI.PointImage) -> AnyView
    init<Actions: View>(images: [OEMAPI.PointImage], target: ContentTarget? = nil, @ViewBuilder actions: @escaping (OEMAPI.PointImage) -> Actions) {
        self.images = images; self.target = target; self.actions = { AnyView(actions($0)) }
    }
    @State private var selectedID: String?
    @State private var availableWidth: CGFloat = 320
    @State private var imageSizes: [String: CGSize] = [:]
    var body: some View {
        let maximumWidth = max(1, availableWidth * 0.88)
        let leadSize = images.first.flatMap { imageSizes[$0.url] } ?? CGSize(width: 4, height: 3)
        let height = maximumWidth * leadSize.height / max(1, leadSize.width)
        ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: 10) {
                ForEach(images) { image in
                    let size = imageSizes[image.url] ?? CGSize(width: 4, height: 3)
                    let width = min(maximumWidth, height * size.width / max(1, size.height))
                    VStack(alignment: .leading, spacing: 8) {
                        CommunityRemoteImage(url: image.url, fit: false, onLoad: { size in
                            imageSizes[image.url] = size
                        }, targetPoints: max(480, maximumWidth))
                        .frame(width: width, height: height)
                        .background(.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 18))
                        .clipShape(RoundedRectangle(cornerRadius: 18))
                        actions(image)
                        if let caption = image.content, !caption.isEmpty {
                            Text(caption).font(.subheadline).fixedSize(horizontal: false, vertical: true)
                        }
                    }.frame(width: width, alignment: .leading).id(image.id)
                }
            }.scrollTargetLayout()
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { availableWidth = $0 }
        .scrollIndicators(.hidden)
        .scrollTargetBehavior(.viewAligned)
        .scrollPosition(id: $selectedID)
        .onChange(of: target, initial: true) { _, target in
            if let target, target.kind == .image, images.contains(where: { $0.id == target.id }) { selectedID = target.id }
        }
        .onChange(of: images.map(\.id)) { _, ids in
            if let target, target.kind == .image, ids.contains(target.id) { selectedID = target.id }
            else { selectedID = ImageSelection.normalize(selectedID, ids: ids) }
        }
    }

}

private enum ImageSelection {
    static func normalize(_ selected: String?, ids: [String]) -> String? {
        selected.flatMap { ids.contains($0) ? $0 : nil } ?? ids.first
    }
}

private struct CommentThread: View {
    let comments: [OEMAPI.Comment]
    var highlighted: String?
    var actions: (OEMAPI.Comment) -> AnyView
    init<Actions: View>(comments: [OEMAPI.Comment], highlighted: String? = nil, @ViewBuilder actions: @escaping (OEMAPI.Comment) -> Actions) {
        self.comments = comments; self.highlighted = highlighted; self.actions = { AnyView(actions($0)) }
    }
    @State private var collapsed: Set<String> = []
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(CommentTree.display(comments, collapsed: collapsed)) { item in
                VStack(alignment: .leading, spacing: 4) {
                    CommentRow(comment: item.comment, displayDepth: item.depth, collapsed: collapsed.contains(item.id)) {
                        if !collapsed.insert(item.id).inserted { collapsed.remove(item.id) }
                    }
                    if !item.comment.isPlaceholder { actions(item.comment).padding(.leading, item.depth > 0 ? (CGFloat(item.depth) - 0.5) * 20 + 12 : 0) }
                }.padding(4).background(highlighted == item.id ? OEMPalette.accent.opacity(0.18) : .clear).id(item.id)
            }
        }
        .onChange(of: highlighted) { _, id in
            if id != nil { collapsed.removeAll() }
        }
    }
}

private enum CommentTree {
    struct Row: Identifiable {
        let comment: OEMAPI.Comment
        let depth: Int
        var id: String { comment.id }
    }
    static func display(_ comments: [OEMAPI.Comment], collapsed: Set<String>, depth: Int = 0) -> [Row] {
        comments.flatMap { comment in
            [Row(comment: comment, depth: min(depth, 2))] +
            (collapsed.contains(comment.id) && !comment.isPlaceholder ? [] : display(comment.replies, collapsed: collapsed, depth: depth + 1))
        }
    }
}

private struct CommentRow: View {
    @Environment(MapState.self) private var map
    @Environment(\.colorScheme) private var scheme
    let comment: OEMAPI.Comment
    let displayDepth: Int
    let collapsed: Bool
    let toggleReplies: () -> Void
    @State private var translationOverride: Bool?
    private var translationVisible: Bool {
        (translationOverride ?? (comment.translationHidden != true)) && !(comment.translatedContent?.isEmpty ?? true)
    }
    private var displayText: String {
        translationVisible ? comment.translatedContent ?? "" : comment.content ?? map.ui("detail.comments.unavailable")
    }
    private var translationNote: String? {
        if comment.translationStatus == "translating" { return map.ui("detail.comments.translating") }
        if comment.translationStatus == "failed" { return map.ui("detail.comments.translateFailed") }
        guard translationVisible, let source = comment.translationSourceLanguage else { return nil }
        let locale = Locale(identifier: map.language)
        let language = locale.localizedString(forIdentifier: source) ?? source
        return map.ui("detail.comments.translatedFrom", ["language": language])
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if comment.isPlaceholder {
                Text(map.ui("detail.comments.unavailable"))
                    .font(.system(size: 14))
                    .foregroundStyle(OEMPalette.text.opacity(0.65))
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) { avatar; author; timestamp }
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) { avatar; author }
                        timestamp
                    }
                }
                CommunityContent(source: displayText)
                    .font(.system(size: 16))
                    .tracking(-0.2).fixedSize(horizontal: false, vertical: true)
                if let translationNote {
                    Text("(\(translationNote))")
                        .font(.system(size: 14).italic())
                        .foregroundStyle(OEMPalette.text.opacity(0.65))
                }
                HStack(spacing: 12) {
                    if !comment.replies.isEmpty {
                        Button(action: toggleReplies) {
                            HStack(spacing: 4) {
                                Image(systemName: collapsed ? "chevron.right" : "chevron.down").font(.system(size: 10, weight: .semibold))
                                Text("\(comment.replyCount) " + map.ui("detail.comments.reply"))
                            }
                        }.buttonStyle(.plain)
                    }
                    if !(comment.translatedContent?.isEmpty ?? true) {
                        Button(map.ui(translationVisible ? "detail.comments.showOriginal" : "detail.comments.translate")) {
                            translationOverride = !translationVisible
                        }.buttonStyle(.plain)
                    }
                }.font(.system(size: 12)).foregroundStyle(OEMPalette.text.opacity(0.7))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, displayDepth > 0 ? 12 : 0)
        .overlay(alignment: .leading) {
            if displayDepth > 0 { Rectangle().fill(OEMPalette.text.opacity(scheme == .dark ? 0.3 : 0.2)).frame(width: 2) }
        }
        .padding(.leading, displayDepth > 0 ? (CGFloat(displayDepth) - 0.5) * 20 : 0)
        .padding(.vertical, 3)
        .onChange(of: comment.snapshotId) { _, _ in translationOverride = nil }
    }
    private var avatar: some View {
        Group {
            if let index = comment.author?.avatar, let image = OEMResources.image("Source/images/avatar/avt_\(index).webp") {
                Image(uiImage: image).resizable().scaledToFill()
            } else { OEMPalette.paper }
        }.frame(width: 28, height: 28, alignment: .top).clipShape(Circle())
            .accessibilityHidden(true)
    }
    private var author: some View {
        Text(comment.author?.nickname ?? "")
            .font(.system(size: 16).weight(.medium)).tracking(-0.5)
            .lineLimit(1)
            .help(comment.author?.publicUid ?? "")
    }
    private var timestamp: some View {
        Text("· " + (comment.isReviewing ? map.ui("detail.comments.reviewing") : relativeTime))
            .font(.system(size: 14)).tracking(-0.5)
            .foregroundStyle(comment.isReviewing ? OEMPalette.accentWarm : OEMPalette.text.opacity(0.65))
            .lineLimit(1).help(comment.createdAt ?? "")
    }
    private var relativeTime: String {
        guard let raw = comment.createdAt else { return "" }
        let normalized = raw.contains("T") ? raw : raw.replacingOccurrences(of: " ", with: "T") + "Z"
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let fractional = parser.date(from: normalized)
        parser.formatOptions = [.withInternetDateTime]
        guard let date = fractional ?? parser.date(from: normalized) else { return raw }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: map.language)
        formatter.unitsStyle = .full
        // The web formatter keeps elapsed days rather than switching to months/years.
        let seconds = max(0, Int(Date().timeIntervalSince(date).rounded(.down)))
        var elapsed = DateComponents()
        if seconds < 60 { elapsed.second = -seconds }
        else if seconds < 3600 { elapsed.minute = -(seconds / 60) }
        else if seconds < 86400 { elapsed.hour = -(seconds / 3600) }
        else { elapsed.day = -(seconds / 86400) }
        return formatter.localizedString(from: elapsed)
    }
}

/// Private previews use the same account cookie owner as JSON requests.
struct CommunityRemoteImage: View {
    let url: String
    var fit = false
    var onLoad: ((CGSize) -> Void)? = nil
    var targetPoints: CGFloat = 480
    @Environment(AccountState.self) private var account
    @Environment(\.displayScale) private var displayScale
    @State private var image: UIImage?
    @State private var owner: UUID?
    @State private var failed = false
    var body: some View {
        Group {
            if owner == account.sessionID, let image { Image(uiImage: image).resizable().aspectRatio(contentMode: fit ? .fit : .fill) }
            else if failed { Color.clear }
            else { ProgressView() }
        }
        .task(id: url + account.sessionID.uuidString) {
            let session = account.sessionID
            let authenticated = account.user != nil
            image = nil; owner = session; failed = false
            guard let address = URL(string: url), ["http", "https"].contains(address.scheme?.lowercased() ?? "") else { failed = true; return }
            do {
                let (data, response) = try await CommunityService.withAccess(account: account, session: session, authenticated: authenticated) {
                    let request = authenticated ? await OEMAPI.authenticatedRequest(url: address) : URLRequest(url: address)
                    return try await OEMAPI.session.data(for: request)
                }
                guard account.sessionID == session, !Task.isCancelled else { return }
                guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode) else { failed = true; return }
                let maxPixels = Int(min(1536, (targetPoints * displayScale).rounded(.up)))
                let thumbnail = await CommunityThumbnail.load(data, maxPixels: maxPixels)
                guard account.sessionID == session, !Task.isCancelled else { return }
                guard let thumbnail else { failed = true; return }
                image = UIImage(cgImage: thumbnail.image)
                onLoad?(thumbnail.size)
            } catch { if account.sessionID == session, !Task.isCancelled, !(error is CancellationError) { failed = true } }
        }
    }
}

private struct CommunityThumbnail: Sendable {
    let image: CGImage
    let size: CGSize

    static func load(_ data: Data, maxPixels: Int) async -> Self? {
        let decoding = Task.detached(priority: .utility) { () -> Self? in
            guard !Task.isCancelled else { return nil }
            return autoreleasepool {
                guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
                      let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceShouldCacheImmediately: true,
                        kCGImageSourceThumbnailMaxPixelSize: maxPixels
                      ] as CFDictionary) else { return nil }
                // Use the oriented source size for carousel layout so rounding
                // the thumbnail dimensions cannot change the card proportions.
                let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
                let width = properties?[kCGImagePropertyPixelWidth] as? Int
                let height = properties?[kCGImagePropertyPixelHeight] as? Int
                let orientation = properties?[kCGImagePropertyOrientation] as? Int ?? 1
                let size: CGSize
                if let width, let height, (5...8).contains(orientation) {
                    size = CGSize(width: height, height: width)
                } else {
                    size = CGSize(width: width ?? image.width, height: height ?? image.height)
                }
                return Self(image: image, size: size)
            }
        }
        return await withTaskCancellationHandler {
            await decoding.value
        } onCancel: {
            decoding.cancel()
        }
    }
}

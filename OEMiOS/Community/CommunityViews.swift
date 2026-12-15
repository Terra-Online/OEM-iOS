import SwiftUI
import UIKit
import PhotosUI
import UniformTypeIdentifiers
import ImageIO

struct PointCommunity<ActionsBelowImages: View>: View {
    let point: Catalog.Point
    @Binding var tab: PointDetailTab
    @Binding var commentCount: Int
    @ViewBuilder let actionsBelowImages: () -> ActionsBelowImages
    @Environment(AccountState.self) private var account
    @Environment(AuthFlowCoordinator.self) private var auth
    @Environment(MapState.self) private var map
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.drawerContentVisible) private var drawerVisible
    @Environment(\.drawerScroll) private var composerScroll
    @State private var state = CommunityState()
    @State private var composer = PointCommentDraft()
    @State private var composerFocus: ComposerFocus?
    @State private var deletion: CommunityDeletion?
    @State private var pickingPhoto: PhotosPickerItem?
    @State private var photoOwner: PointAttachmentOwner?
    @State private var importing = false
    @State private var selectedFile: CommunityUpload?
    @State private var selectionError: String?
    @State private var duplicatePoint: String?
    private var editConflict: CommentEditConflict? {
        guard let conflict = state.editConflict, conflict.matches(composer.editing) else { return nil }
        return conflict
    }
    private var uploadable: Bool { map.isCollectible(point) }
    private var imageFeed: [OEMAPI.PointImage] {
        let publicImages = state.imageFeed
        let visibleIDs = Set(publicImages.map(\.id))
        return publicImages + state.mine.filter { !visibleIDs.contains($0.id) }
    }
    private var hasImageControls: Bool {
        state.imageError != nil
            || (uploadable && account.user != nil)
            || (target?.kind == .image && state.notice != nil)
            || state.operationMessage(in: .image) != nil
    }
    private var target: ContentTarget? { map.navigationTarget?.pointID == point.id ? map.navigationTarget?.content : nil }
    private var pageKey: PointAttachmentOwner { .init(pointID: point.id, sessionID: account.sessionID) }
    private var draftOwner: PointCommentDraft.Owner {
        .init(pointID: point.id, accountUID: account.user?.uid, sessionEpoch: account.sessionEpoch)
    }
    private var secondary: Color { contrast == .increased ? .primary : .secondary }
    private var scrollTarget: DetailScrollTarget? {
        guard var request = DetailScrollTarget(map: map), request.pointID == point.id else { return nil }
        if request.kind == ContentTarget.Kind.comment.rawValue {
            guard tab == .comments, let target, state.hasFocus(matching: target) else { return nil }
        } else {
            guard tab == .general, imageFeed.contains(where: { $0.id == request.targetID }) else { return nil }
        }
        request.readyID = request.targetID
        return request
    }

    var body: some View {
        let bound = state.isBound(to: point, account: account)
        let comments = bound ? state.translated(state.comments, language: map.language) : []
        let publicComments = CommentTree.display(comments, collapsed: []).map(\.comment).filter { !$0.isPlaceholder }
        return Group {
            if bound {
                VStack(alignment: .leading, spacing: 0) {
                    if state.loading { ProgressView() }
                    VStack(alignment: .leading, spacing: 12) {
                        if !imageFeed.isEmpty { imageGallery.id("point-images") }
                        else if target?.kind == .image { Color.clear.frame(height: 0).id("point-images") }
                        actionsBelowImages()
                        if hasImageControls { imageControls }
                        if let comment = publicComments.max(by: { ($0.score ?? 0) < ($1.score ?? 0) }) {
                            if !imageFeed.isEmpty || hasImageControls { PointDetailDivider() }
                            commentTeaser(comment, count: publicComments.count)
                        }
                    }
                    .modifier(PointDetailTabVisibility(isActive: tab == .general))
                    commentContent(comments).id("point-comments")
                        .modifier(PointDetailTabVisibility(isActive: tab == .comments))
                }
                .preference(key: BottomScrollTarget.self, value: scrollTarget)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    if tab == .general { actionsBelowImages() }
                    ProgressView().frame(maxWidth: .infinity)
                        .id(target?.kind == .image ? "point-images" : "point-comments")
                }
            }
        }
        .task(id: pageKey) {
            guard !Task.isCancelled else { return }
            composer.bind(to: draftOwner)
            composerFocus = nil
            deletion = nil; selectedFile = nil; pickingPhoto = nil; duplicatePoint = nil; importing = false; selectionError = nil
            photoOwner = nil
            #if DEBUG
            if LaunchOptions.pointDetailFixture == .populated, point.id == LaunchOptions.detailPointID,
               let data = LaunchOptions.detailImage(named: "landscape")?.jpegData(compressionQuality: 0.85) {
                selectedFile = try? CommunityUpload(data: data, mime: "image/jpeg", filename: "valley-route.jpg")
            }
            #endif
            await state.load(point: point, account: account)
        }
        .font(.body)
        .buttonStyle(.plain)
        .onDisappear {
            composerFocus = nil
            state.cancel()
        }
        .onChange(of: drawerVisible) { if !drawerVisible { composerFocus = nil } }
        .onChange(of: tab) { if tab != .comments { composerFocus = nil } }
        .onChange(of: publicComments.count, initial: true) { _, count in commentCount = count }
        .task(id: RevealRequest(page: pageKey, target: DetailScrollTarget(map: map), bound: state.isBound(to: point, account: account))) {
            await reveal()
        }
        .task(id: pickingPhoto) {
            guard let photo = pickingPhoto, let owner = photoOwner, ownsAttachment(owner) else { return }
            do {
                let data = try await photo.loadTransferable(type: Data.self)
                guard ownsAttachment(owner), pickingPhoto == photo else { return }
                guard let data else { throw OEMAPI.Failure(message: "detail.errors.uploadFailed") }
                let type = photo.supportedContentTypes.first { $0.conforms(to: .image) }
                let mime = type?.preferredMIMEType ?? "image/jpeg"
                selectedFile = try CommunityUpload(data: data, mime: mime, filename: "photo." + (type?.preferredFilenameExtension ?? "jpg"))
                selectionError = nil
            } catch {
                if ownsAttachment(owner), pickingPhoto == photo { selectionError = uploadError(error) }
            }
        }
        .confirmationDialog(map.ui("common.delete"), isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } })) {
            if let deletion {
                Button(map.ui("common.delete"), role: .destructive) {
                    perform(area: deletion.kind == "images" ? .image : .comment) {
                        try await CommunityService.action(kind: deletion.kind, id: deletion.id, action: "delete")
                    }
                    self.deletion = nil
                }
            }
            Button(map.ui("language.cancel"), role: .cancel) { deletion = nil }
        }
    }

    private struct RevealRequest: Hashable {
        let page: PointAttachmentOwner
        let target: DetailScrollTarget?
        let bound: Bool
    }

    private struct ComposerFocus: Equatable {
        let id = UUID()
        let page: PointAttachmentOwner
        let revision: Int
    }

    private func canFocusComposer(_ request: ComposerFocus) -> Bool {
        request == composerFocus && request.page == pageKey && request.revision == map.detailNavigationRevision
            && map.detail?.id == point.id && drawerVisible && tab == .comments && account.user != nil
    }

    private var editorFocus: PointCommentEditor.Focus? {
        guard let request = composerFocus, canFocusComposer(request) else { return nil }
        return .init(id: request.id, isCurrent: { canFocusComposer(request) }) {
            composerScroll?.reveal(override: DetailScrollTarget(map: map), sessionID: request.page.sessionID)
        }
    }

    private func beginComment(editing: OEMAPI.Comment? = nil, replying: OEMAPI.Comment? = nil) {
        composer = PointCommentDraft(editing: editing, replying: replying, owner: draftOwner)
        clearCommentFeedback()
        composerFocus = ComposerFocus(page: pageKey, revision: map.detailNavigationRevision)
    }

    private func ownsAttachment(_ owner: PointAttachmentOwner) -> Bool {
        owner.matches(pointID: map.detail?.id, sessionID: account.sessionID) && !Task.isCancelled
    }

    private func importFile(_ result: Result<URL, Error>, owner: PointAttachmentOwner) {
        guard ownsAttachment(owner) else { return }
        do {
            let url = try result.get()
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= CommunityService.maximumUploadBytes else { throw OEMAPI.Failure(message: "", code: "fileTooLarge") }
            let type = UTType(filenameExtension: url.pathExtension)
            selectedFile = try CommunityUpload(data: Data(contentsOf: url), mime: type?.preferredMIMEType ?? "", filename: url.lastPathComponent)
            pickingPhoto = nil
            selectionError = nil
        } catch { selectionError = uploadError(error) }
    }

    private var imageGallery: some View {
        PointImageCarousel(images: imageFeed, pointName: map.itemsByID[point.type].map { map.title($0) } ?? "",
                           target: target?.kind == .image ? DetailScrollTarget(map: map) : nil) { image in
            imageActions(image)
        }
        .id(point.id)
    }

    private var imageControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let error = state.imageError { CommunityFeedback(message: error) }
            if target?.kind == .image, let notice = state.notice { CommunityFeedback(message: notice) }
            if uploadable && account.user != nil {
                if !imageFeed.isEmpty { PointDetailDivider() }
                uploadControls
                if let selectionError { CommunityFeedback(message: selectionError) }
                if let file = selectedFile { uploadDraft(file) }
                if let duplicatePoint {
                    Button(map.ui("app.community.point")) { _ = map.openMarker(duplicatePoint) }
                        .frame(minHeight: 44)
                }
            }
            operationFeedback(in: .image)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var uploadControls: some View {
        let owner = pageKey
        let photoLabel = map.ui("app.community.photos")
        return HStack(spacing: 6) {
            PhotosPicker(selection: Binding(get: { pickingPhoto }, set: {
                guard ownsAttachment(owner) else { return }
                photoOwner = owner
                pickingPhoto = $0
                selectionError = nil
            }), matching: .images, preferredItemEncoding: .current) {
                Label(photoLabel, systemImage: "photo")
                    .font(.footnote.weight(.medium))
                    .padding(.horizontal, 12)
                    .frame(minHeight: 34)
                    .background(Color.primary.opacity(0.06), in: Capsule())
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            Button { importing = true } label: {
                Image(systemName: "doc")
                    .font(.footnote.weight(.medium))
                    .frame(width: 34, height: 34)
                    .background(Color.primary.opacity(0.06), in: Circle())
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(map.ui("app.community.file"))
            .fileImporter(isPresented: $importing, allowedContentTypes: [.image]) { result in
                importFile(result, owner: owner)
            }
        }
        .id(owner)
        .foregroundStyle(secondary)
        .disabled(state.busy)
    }

    private func uploadDraft(_ file: CommunityUpload) -> some View {
        let accent = OEMPalette.interactiveAccent(in: scheme)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                CommunityUploadPreview(data: file.data).id(file.id)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: file.filename)
                        .font(.footnote.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(Int64(file.data.count), format: .byteCount(style: .file))
                        .font(.caption)
                        .foregroundStyle(secondary)
                }
                .accessibilityElement(children: .combine)
            }
            HStack(spacing: 16) {
                Button {
                    var receipt: OEMAPI.SubmissionReceipt?
                    perform(area: .image, onSuccess: {
                        selectedFile = nil; pickingPhoto = nil
                        duplicatePoint = receipt?.duplicatePoi?.markerId
                    }, errorMessage: { uploadError($0) ?? "detail.errors.uploadFailed" }) {
                        receipt = try await CommunityService.upload(point: point, data: file.data, mime: file.mime, filename: file.filename)
                    }
                } label: {
                    Text(map.ui(state.busy ? "detail.uploading" : "app.community.upload"))
                        .fontWeight(.semibold)
                        .foregroundStyle(scheme == .dark ? Color.black : .white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .frame(minHeight: 34)
                        .background(accent, in: Capsule())
                        .communityTapTarget()
                }
                .disabled(state.busy)
                .opacity(state.busy ? 0.5 : 1)
                Button {
                    selectedFile = nil; pickingPhoto = nil
                } label: {
                    Text(map.ui("language.cancel")).communityTapTarget().foregroundStyle(secondary)
                }
                .disabled(state.busy)
            }
            .font(.subheadline)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func commentTeaser(_ comment: OEMAPI.Comment, count: Int) -> some View {
        Button {
            tab = .comments
            composerScroll?.proxy?.scrollTo("point-detail-tabs", anchor: .top)
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Text(map.ui("detail.label.comments")).font(.subheadline.weight(.semibold))
                    Text(count, format: .number)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(secondary)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.forward")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(OEMPalette.interactiveAccent(in: scheme))
                        .accessibilityHidden(true)
                }
                HStack(alignment: .top, spacing: 8) {
                    CommentAvatar(index: comment.author?.avatar)
                    VStack(alignment: .leading, spacing: 3) {
                        if let author = comment.author?.nickname {
                            Text(author).font(.footnote.weight(.semibold))
                        }
                        Text(CommentPresentation.replyPreview(comment.displayText ?? ""))
                            .font(.footnote)
                            .foregroundStyle(secondary)
                            .lineLimit(2)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
    }

    private func commentContent(_ comments: [OEMAPI.Comment]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let error = state.commentError { CommunityFeedback(message: error) }
            if !comments.isEmpty {
                CommentThread(comments: comments, highlighted: state.focusedID, revision: map.detailNavigationRevision) { comment in
                    commentActions(comment)
                }
            }
            if !state.loading && state.commentError == nil && comments.isEmpty {
                emptyCommentsRule(map.ui("detail.comments.emptyWithRule", ["link": map.docsURL("community-guidelines").absoluteString]))
            }
            commentComposer
        }
    }

    private func emptyCommentsRule(_ html: String) -> some View {
        VStack(spacing: 6) {
            WebCommentDivider()
            OEMRichText(html: html, linkColor: OEMPalette.interactiveAccent(in: scheme))
                .font(.caption)
                .foregroundStyle(secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
        }
        .padding(.vertical, 8)
    }

    private var composerContext: PointCommentEditor.Context? {
        guard let current = composer.editing ?? composer.replying else { return nil }
        return PointCommentEditor.Context(
            action: map.ui(composer.editing != nil ? "detail.comments.edit" : "detail.comments.reply"),
            author: current.author?.nickname,
            excerpt: composer.replying.map { CommentPresentation.replyPreview($0.displayText ?? "") },
            cancelLabel: map.ui("language.cancel")
        ) {
            composer.reset()
            composerFocus = nil
            clearCommentFeedback()
        }
    }

    private var commentComposer: some View {
        VStack(alignment: .leading, spacing: 8) {
            operationFeedback(in: .comment)
            if let latest = editConflict?.latest {
                DisclosureGroup {
                    CommunityContent(source: latest.content ?? "")
                } label: {
                    Text(map.ui("app.community.latest")).frame(minHeight: 44)
                }
                .tint(.primary)
                Button {
                    composer.rebase(onto: latest)
                    clearCommentFeedback()
                } label: {
                    Text(map.ui("app.community.rebase")).communityTapTarget()
                }
                .disabled(state.busy)
            }
            CommunityEditor(text: $composer.text, pointDetail: PointCommentEditor(
                placeholder: map.ui("detail.comments.placeholder"),
                focus: editorFocus,
                context: composerContext,
                submitLabel: map.ui(state.busy ? "common.loading" : composer.editing != nil ? "detail.comments.submitEdit" : "detail.comments.submit"),
                canSubmit: editConflict == nil && composer.canSubmit,
                submit: submitComment
            ))
            .disabled(state.busy)
        }
    }

    private func submitComment() {
        guard map.detail?.id == point.id, state.isBound(to: point, account: account), composer.owner == draftOwner,
              !state.busy, editConflict == nil, composer.canSubmit else { return }
        guard account.user != nil else {
            auth.openAccount()
            return
        }
        let submitted = composer
        perform(editing: submitted.editing, onSuccess: {
            composer.reset()
            composerFocus = nil
        }, errorMessage: { _ in
            submitted.editing != nil ? "detail.comments.editFailed" : "detail.comments.submitFailed"
        }) {
            if let edit = submitted.editing, let snapshot = edit.snapshotId {
                _ = try await CommunityService.edit(id: edit.id, snapshotID: snapshot, content: submitted.text)
            } else {
                _ = try await CommunityService.comment(point: point, content: submitted.text, parentID: submitted.replying?.id)
            }
        }
    }

    private func clearCommentFeedback() {
        state.clearEditConflict()
        state.clearOperationMessage(in: .comment)
    }
    @ViewBuilder private func imageActions(_ image: OEMAPI.PointImage) -> some View {
        if account.user != nil {
            let published = ["active", "flagged"].contains(image.status ?? "")
            let owned = image.author?.publicUid == account.user?.uid
            let flagLabel = map.ui(image.flagged == true ? "detail.viewer.unflag" : "detail.viewer.flag")
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    if published {
                        Button {
                            perform(area: .image) { try await CommunityService.action(kind: "images", id: image.id, action: image.upvoted == true ? "unvote" : "upvote") }
                        } label: {
                            imageVoteLabel(selected: image.upvoted == true, count: image.upvoteCount ?? 0)
                        }
                        .accessibilityLabel(map.ui("detail.viewer.upvote"))
                        .accessibilityValue(String(image.upvoteCount ?? 0))
                        .accessibilityAddTraits(image.upvoted == true ? .isSelected : [])
                    }
                    if published || owned {
                        Menu {
                            if published {
                                Button(flagLabel) {
                                    perform(area: .image) { try await CommunityService.action(kind: "images", id: image.id, action: image.flagged == true ? "unflag" : "flag") }
                                }
                            }
                            if owned { deleteButton(kind: "images", id: image.id) }
                        } label: {
                            let actions = [published ? flagLabel : nil, owned ? map.ui("common.delete") : nil]
                            overflowLabel(actions.compactMap { $0 }.joined(separator: ", "))
                        }
                    }
                }
                if owned, let status = image.status, !published {
                    Text(CommunityStatus.label(status, map: map)).font(.footnote).foregroundStyle(secondary)
                }
            }
            .disabled(state.busy)
        }
    }
    @ViewBuilder private func commentActions(_ comment: OEMAPI.Comment) -> some View {
        if !comment.isPlaceholder, account.user != nil {
            Group {
                if ["active", "flagged"].contains(comment.status ?? "") {
                    Button { perform { try await CommunityService.action(kind: "comments", id: comment.id, action: "upvote") } } label: {
                        commentVoteLabel(selected: comment.viewerVote == 1)
                    }
                    .accessibilityLabel(map.ui("detail.comments.upvote"))
                    .accessibilityAddTraits(comment.viewerVote == 1 ? .isSelected : [])
                    Button { perform { try await CommunityService.action(kind: "comments", id: comment.id, action: "downvote") } } label: {
                        commentVoteLabel(selected: comment.viewerVote == -1, downward: true)
                    }
                    .accessibilityLabel(map.ui("detail.comments.downvote"))
                    .accessibilityAddTraits(comment.viewerVote == -1 ? .isSelected : [])
                    Button {
                        beginComment(replying: comment)
                    } label: {
                        PointCommentIcon(name: "reply").pointCommentActionTarget().foregroundStyle(secondary)
                    }
                    .accessibilityLabel(map.ui("detail.comments.reply"))
                    Menu {
                        Button {
                            state.translate(comment, language: map.language, account: account)
                        } label: {
                            commentMenuTitle("detail.comments.translate", icon: "translater")
                        }
                        .disabled(state.translating.contains(comment.id))
                        Button {
                            perform { try await CommunityService.action(kind: "comments", id: comment.id, action: comment.flagged == true ? "unflag" : "flag") }
                        } label: {
                            commentMenuTitle(comment.flagged == true ? "detail.viewer.unflag" : "detail.viewer.flag", icon: "flag")
                        }
                        if comment.author?.publicUid == account.user?.uid || account.user?.role == "a", comment.snapshotId != nil {
                            Button {
                                beginComment(editing: comment)
                            } label: {
                                commentMenuTitle("detail.comments.edit", icon: "edit")
                            }
                        }
                        if comment.author?.publicUid == account.user?.uid { deleteButton(kind: "comments", id: comment.id) }
                    } label: { commentOverflowLabel }
                } else if comment.author?.publicUid == account.user?.uid {
                    Menu { deleteButton(kind: "comments", id: comment.id) } label: { commentOverflowLabel }
                }
            }.disabled(state.busy)
        }
        if comment.translatedContent?.isEmpty == false {
            Button { state.toggleTranslation(comment) } label: {
                PointCommentIcon(name: "translater").pointCommentActionTarget()
            }
            .accessibilityLabel(map.ui(comment.showsTranslation ? "detail.comments.showOriginal" : "detail.comments.translate"))
            .accessibilityAddTraits(comment.showsTranslation ? .isSelected : [])
        }
    }

    private func commentVoteLabel(selected: Bool, downward: Bool = false) -> some View {
        PointCommentIcon(name: "like")
            .rotationEffect(.degrees(downward ? 180 : 0))
            .pointCommentActionTarget()
            .foregroundStyle(selected ? OEMPalette.interactiveAccent(in: scheme) : secondary)
    }

    private var commentOverflowLabel: some View {
        Image(systemName: "ellipsis")
            .pointCommentActionTarget()
            .foregroundStyle(secondary)
            .accessibilityLabel(map.ui("detail.comments.actions"))
    }

    private func commentMenuTitle(_ key: String, icon: String) -> some View {
        Label { Text(map.ui(key)) } icon: { PointCommentIcon(name: icon) }
    }

    private func imageVoteLabel(selected: Bool, count: Int) -> some View {
        HStack(spacing: 4) {
            Image(systemName: selected ? "hand.thumbsup.fill" : "hand.thumbsup")
            Text("\(count)").font(.footnote).monospacedDigit()
        }
        .communityTapTarget()
        .foregroundStyle(selected ? Color.primary : secondary)
    }

    private func overflowLabel(_ title: String) -> some View {
        Image(systemName: "ellipsis").communityTapTarget().foregroundStyle(secondary)
            .accessibilityLabel(title)
    }

    private func deleteButton(kind: String, id: String) -> some View {
        Button(role: .destructive) {
            deletion = CommunityDeletion(kind: kind, id: id)
        } label: {
            if kind == "comments" { commentMenuTitle("common.delete", icon: "recall") }
            else { Text(map.ui("common.delete")) }
        }
    }

    private func uploadError(_ error: Error) -> String? {
        if error is CancellationError || (error as? URLError)?.code == .cancelled { return nil }
        let cocoa = error as NSError
        if cocoa.domain == NSCocoaErrorDomain && cocoa.code == NSUserCancelledError { return nil }
        if let code = (error as? OEMAPI.Failure)?.code, map.messages.ui["detail.errors." + code] != nil {
            return "detail.errors." + code
        }
        return error.localizedDescription.isEmpty ? "detail.errors.uploadFailed" : error.localizedDescription
    }
    @ViewBuilder private func operationFeedback(in area: ContentTarget.Kind) -> some View {
        if let message = state.operationMessage(in: area) { CommunityFeedback(message: message) }
    }

    private func perform(area: ContentTarget.Kind = .comment, editing: OEMAPI.Comment? = nil,
                         onSuccess: @escaping @MainActor () -> Void = {},
                         errorMessage: @escaping @MainActor (Error) -> String = { $0.localizedDescription },
                         operation: @escaping @MainActor () async throws -> Void) {
        state.perform(point: point, account: account, area: area, editing: editing, onSuccess: onSuccess,
                      errorMessage: errorMessage, operation: operation)
    }
    private func reveal() async {
        guard state.isBound(to: point, account: account), !Task.isCancelled else { return }
        guard let target else { state.clearFocus(); return }
        await state.reveal(target, point: point, account: account)
    }
}

private struct WebCommentDivider: View {
    var body: some View {
        HStack(spacing: 13) {
            Rectangle().frame(height: 1)
            Rectangle().frame(width: 5, height: 5).rotationEffect(.degrees(45))
            Rectangle().frame(height: 1)
        }
        .foregroundStyle(Color.primary.opacity(0.18))
        .padding(.horizontal, 8)
        .accessibilityHidden(true)
    }
}

private struct PointCommentDraft {
    struct Owner: Equatable {
        let pointID: String
        let accountUID: String?
        let sessionEpoch: UUID?
    }

    var text: String
    private(set) var editing: OEMAPI.Comment?
    let replying: OEMAPI.Comment?
    private(set) var owner: Owner?

    init(editing: OEMAPI.Comment? = nil, replying: OEMAPI.Comment? = nil, owner: Owner? = nil) {
        self.editing = editing
        self.replying = replying
        self.owner = owner
        text = editing?.content ?? ""
    }

    mutating func bind(to next: Owner) {
        if let owner, owner != next {
            // A guest draft can be claimed by the first account on this marker.
            let signingIn = owner.accountUID == nil && next.accountUID != nil
            if owner.pointID != next.pointID || !signingIn { reset() }
        }
        owner = next
    }

    mutating func reset() {
        self = Self(owner: owner)
    }

    var canSubmit: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && text.utf16.count <= CommentEditLimit.rawLimit && CommentInline.parse(text).reduce(0) { $0 + $1.sourceCount } <= 500
    }

    mutating func rebase(onto latest: OEMAPI.Comment) {
        editing = latest
    }
}

private struct PointAttachmentOwner: Hashable {
    let pointID: String
    let sessionID: UUID

    func matches(pointID: String?, sessionID: UUID) -> Bool {
        self.pointID == pointID && self.sessionID == sessionID
    }
}

private struct CommunityFeedback: View {
    let message: String
    @Environment(MapState.self) private var map
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let localized = map.communityMessage(message)
        if !localized.isEmpty {
            Label(localized, systemImage: "exclamationmark.circle")
                .font(.footnote)
                .foregroundStyle(contrast == .increased ? Color.primary : .secondary)
                .fixedSize(horizontal: false, vertical: true)
                .task(id: localized) { AccessibilityNotification.Announcement(localized).post() }
        }
    }
}

private extension View {
    func communityTapTarget() -> some View {
        frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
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
        guard CommunityService.uploadMIMETypes.contains(lower) else { throw OEMAPI.Failure(message: "", code: "unsupportedType") }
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
                Image(uiImage: preview).resizable().scaledToFill()
                    .frame(width: 72, height: 56)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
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
    let pointName: String
    let target: DetailScrollTarget?
    var actions: (OEMAPI.PointImage) -> AnyView
    init<Actions: View>(images: [OEMAPI.PointImage], pointName: String, target: DetailScrollTarget?,
                        @ViewBuilder actions: @escaping (OEMAPI.PointImage) -> Actions) {
        self.images = images; self.pointName = pointName; self.target = target; self.actions = { AnyView(actions($0)) }
    }
    @State private var selectedID: String?
    @State private var availableWidth: CGFloat = 0

    private struct ScrollRequest: Equatable {
        let target: DetailScrollTarget
        let viewport: CGFloat
        let ids: [String]
    }

    var body: some View {
        let width = max(1, availableWidth)
        let photoHeight = min(220, max(168, availableWidth * 9 / 16))
        let ids = images.map(\.id)
        let currentIndex = ids.firstIndex { $0 == selectedID } ?? 0
        let request = target.flatMap { target in
            availableWidth > 0 && ids.contains(target.targetID)
                ? ScrollRequest(target: target, viewport: availableWidth, ids: ids) : nil
        }
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 0) {
                    ForEach(images) { image in
                        VStack(alignment: .leading, spacing: 6) {
                            CommunityRemoteImage(url: image.url, targetPoints: max(480, width), showLoadingFill: true,
                                                 alt: image.content.flatMap { $0.isEmpty ? nil : $0 } ?? pointName)
                                .frame(width: width, height: photoHeight)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            actions(image)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(width: width, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .id(image.id)
                    }
                }.scrollTargetLayout()
            }
            .scrollIndicators(.hidden)
            .scrollTargetBehavior(.paging)
            .scrollPosition(id: $selectedID, anchor: .leading)
            .clipped()
            .overlay(alignment: .topTrailing) {
                if images.count > 1 {
                    Text("\(currentIndex + 1) / \(images.count)")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.black.opacity(0.68), in: Capsule())
                        .padding(8)
                        .allowsHitTesting(false)
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { availableWidth = $0 }
            .onChange(of: ids, initial: true) { _, ids in selectedID = ImageSelection.normalize(selectedID, ids: ids) }
            .task(id: request) {
                guard let request else { return }
                await Task.yield()
                guard !Task.isCancelled else { return }
                proxy.scrollTo(request.target.targetID, anchor: .leading)
            }
        }
    }
}

private enum ImageSelection {
    static func normalize(_ selected: String?, ids: [String]) -> String? {
        selected.flatMap { ids.contains($0) ? $0 : nil } ?? ids.first
    }
}

private struct PointCommentIcon: View {
    let name: String

    var body: some View {
        Image("Icons/\(name)")
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .frame(width: 16, height: 16)
            .accessibilityHidden(true)
    }
}

private extension View {
    func pointCommentActionTarget() -> some View {
        frame(minWidth: 34, minHeight: 44)
            .contentShape(Rectangle())
    }
}

private enum CommentThreadMetrics {
    static let rowInset: CGFloat = 4
    static let rowVerticalInset: CGFloat = 4
    static let indent: CGFloat = 18
    static let avatarSize: CGFloat = 24
}

private struct CommentThread<Actions: View>: View {
    let comments: [OEMAPI.Comment]
    let highlighted: String?
    let revision: Int
    @ViewBuilder let actions: (OEMAPI.Comment) -> Actions
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var collapsed: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            let rows = CommentTree.display(comments, collapsed: collapsed)
            ForEach(rows) { item in
                let selected = highlighted == item.id
                if item.depth == 0 && item.id != rows.first?.id {
                    PointDetailDivider()
                        .padding(.horizontal, CommentThreadMetrics.rowInset)
                        .padding(.vertical, CommentThreadMetrics.rowVerticalInset)
                }
                CommentRow(comment: item.comment, collapsed: collapsed.contains(item.id)) {
                    if !collapsed.insert(item.id).inserted { collapsed.remove(item.id) }
                } actions: {
                    actions(item.comment)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, CommentThreadMetrics.rowInset)
                .padding(.vertical, CommentThreadMetrics.rowVerticalInset)
                .background {
                    if selected {
                        RoundedRectangle(cornerRadius: 6)
                            .fill(OEMPalette.interactiveAccent(in: scheme).opacity(0.12))
                    }
                }
                .padding(.leading, CGFloat(item.depth) * CommentThreadMetrics.indent)
                .overlay {
                    PointDetailCommentGuide(row: item)
                        .stroke(Color(uiColor: contrast == .increased ? .opaqueSeparator : .separator),
                                style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                .accessibilityElement(children: .contain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .id(item.id)
            }
        }
        .onChange(of: highlighted) { _, id in
            if id != nil { collapsed.removeAll() }
        }
        .onChange(of: revision) { if highlighted != nil { collapsed.removeAll() } }
    }
}

private struct PointDetailCommentGuide: Shape {
    let row: CommentTree.Row

    func path(in rect: CGRect) -> Path {
        var path = Path()
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x, y: rect.minY + y)
        }
        func column(_ depth: Int) -> CGFloat {
            CGFloat(depth) * CommentThreadMetrics.indent + CommentThreadMetrics.rowInset + CommentThreadMetrics.avatarSize / 2
        }
        for level in row.continuationLevels {
            let x = column(level - 1)
            path.move(to: point(x, 0))
            path.addLine(to: point(x, rect.height))
        }
        if row.depth > 0 {
            let x = column(row.depth - 1)
            let joint = CommentThreadMetrics.rowVerticalInset + (row.comment.isPlaceholder ? 8 : CommentThreadMetrics.avatarSize / 2)
            let curve: CGFloat = 3
            path.move(to: point(x, 0))
            path.addLine(to: point(x, row.continuesAtDepth ? rect.height : joint - curve))
            if row.continuesAtDepth { path.move(to: point(x, joint - curve)) }
            path.addQuadCurve(to: point(x + curve, joint), control: point(x, joint))
            path.addLine(to: point(CGFloat(row.depth) * CommentThreadMetrics.indent + CommentThreadMetrics.rowInset - 2, joint))
        }
        if row.opensReplyBranch {
            let x = column(row.depth)
            let start = CommentThreadMetrics.rowVerticalInset + (row.comment.isPlaceholder ? 18 : CommentThreadMetrics.avatarSize + 2)
            path.move(to: point(x, min(start, rect.height)))
            path.addLine(to: point(x, rect.height))
        }
        return path
    }
}

private enum CommentTree {
    private static let maximumDisplayDepth = 2

    struct Row: Identifiable {
        let comment: OEMAPI.Comment
        let depth: Int
        let continuationLevels: Set<Int>
        let continuesAtDepth: Bool
        let opensReplyBranch: Bool
        var id: String { comment.id }
    }

    static func display(_ comments: [OEMAPI.Comment], collapsed: Set<String>) -> [Row] {
        rows(comments, collapsed: collapsed, depth: 0, continuing: [])
    }

    private static func rows(_ comments: [OEMAPI.Comment], collapsed: Set<String>, depth: Int,
                             continuing: Set<Int>) -> [Row] {
        let displayedDepth = min(depth, maximumDisplayDepth)
        return comments.enumerated().flatMap { index, comment in
            let hasSibling = index < comments.count - 1
            let replies = collapsed.contains(comment.id) && !comment.isPlaceholder ? [] : comment.replies
            let atDepthLimit = displayedDepth == maximumDisplayDepth
            let row = Row(comment: comment, depth: displayedDepth,
                          continuationLevels: continuing.filter { $0 < displayedDepth },
                          continuesAtDepth: hasSibling || (atDepthLimit && (continuing.contains(displayedDepth) || !replies.isEmpty)),
                          opensReplyBranch: !atDepthLimit && !replies.isEmpty)
            var nextContinuing = continuing
            if hasSibling && displayedDepth > 0 { nextContinuing.insert(displayedDepth) }
            return [row] + rows(replies, collapsed: collapsed, depth: depth + 1, continuing: nextContinuing)
        }
    }
}

private struct CommentRow<Actions: View>: View {
    @Environment(MapState.self) private var map
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.layoutDirection) private var direction
    let comment: OEMAPI.Comment
    let collapsed: Bool
    let toggleReplies: () -> Void
    @ViewBuilder let actions: () -> Actions
    private var translationNote: String? {
        if comment.translationStatus == "translating" { return map.ui("detail.comments.translating") }
        if comment.translationStatus == "failed" { return map.ui("detail.comments.translateFailed") }
        guard comment.showsTranslation, let source = comment.translationSourceLanguage else { return nil }
        let locale = Locale(identifier: map.language)
        let language = locale.localizedString(forIdentifier: source) ?? source
        return map.ui("detail.comments.translatedFrom", ["language": language])
    }
    var body: some View {
        Group {
            if comment.isPlaceholder {
                Text(map.ui("detail.comments.unavailable"))
                    .font(.footnote)
                    .foregroundStyle(secondary)
            } else {
                HStack(alignment: .top, spacing: 6) {
                    CommentAvatar(index: comment.author?.avatar)
                    VStack(alignment: .leading, spacing: 4) {
                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .firstTextBaseline, spacing: 8) { author; timestamp }
                                .fixedSize(horizontal: true, vertical: false)
                            VStack(alignment: .leading, spacing: 2) { author; timestamp }
                        }
                        CommunityContent(source: comment.displayText ?? map.ui("detail.comments.unavailable"))
                            .fixedSize(horizontal: false, vertical: true)
                        if comment.isReviewing {
                            Label(map.ui("detail.comments.reviewing"), systemImage: "clock")
                                .font(.footnote).foregroundStyle(secondary)
                        }
                        if let translationNote {
                            Text(translationNote).font(.footnote).foregroundStyle(secondary)
                        }
                        ScrollView(.horizontal) {
                            HStack(spacing: 0) {
                                replyDisclosure
                                actions()
                            }
                            .fixedSize(horizontal: true, vertical: false)
                        }
                        .scrollIndicators(.hidden)
                        .scrollBounceBehavior(.basedOnSize)
                        .font(.footnote)
                        .foregroundStyle(secondary)
                    }
                }
            }
        }
    }

    private var secondary: Color { contrast == .increased ? .primary : .secondary }

    @ViewBuilder private var replyDisclosure: some View {
        if !comment.replies.isEmpty {
            Button(action: toggleReplies) {
                HStack(spacing: 4) {
                    PointCommentIcon(name: "prev")
                        .rotationEffect(.degrees(collapsed ? (direction == .leftToRight ? 180 : 0) : -90))
                    Text(comment.replyCount, format: .number).monospacedDigit()
                }
                .pointCommentActionTarget()
            }
            .accessibilityLabel(map.ui("detail.comments.reply"))
            .accessibilityValue(Text(comment.replyCount, format: .number))
            .accessibilityHint(map.ui(collapsed ? "common.expand" : "common.collapse"))
        }
    }

    private var author: some View {
        Text(comment.author?.nickname ?? "")
            .font(.subheadline.weight(.semibold))
            .help(comment.author?.publicUid ?? "")
    }
    @ViewBuilder private var timestamp: some View {
        let time = relativeTime
        if !time.isEmpty {
            Text(time).font(.footnote).foregroundStyle(secondary).help(comment.createdAt ?? "")
        }
    }
    private var relativeTime: String {
        guard let raw = comment.createdAt else { return "" }
        #if DEBUG
        let now = LaunchOptions.pointDetailFixture != nil ? LaunchOptions.fixtureNow : Date()
        #else
        let now = Date()
        #endif
        return NotificationFormatting.formatRelativeTime(from: raw, now: now, locale: map.language)
    }
}

private struct CommentAvatar: View {
    let index: Int?

    var body: some View {
        Group {
            if let index, let image = OEMResources.image("Source/images/avatar/avt_\(index).webp") {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Color(uiColor: .tertiarySystemFill)
            }
        }
        .frame(width: CommentThreadMetrics.avatarSize, height: CommentThreadMetrics.avatarSize, alignment: .top)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }
}

/// Private previews use the same account cookie owner as JSON requests.
struct CommunityRemoteImage: View {
    let url: String
    var fit = false
    var targetPoints: CGFloat = 480
    var showLoadingFill = false
    var alt: String? = nil
    @Environment(AccountState.self) private var account
    @Environment(\.displayScale) private var displayScale
    @State private var image: UIImage?
    @State private var owner: UUID?
    @State private var failed = false
    var body: some View {
        Group {
            if owner == account.sessionID, let image {
                let photo = Image(uiImage: image).resizable().aspectRatio(contentMode: fit ? .fit : .fill)
                if let alt { photo.accessibilityLabel(alt) }
                else { photo }
            }
            else if failed { Color.clear }
            else if showLoadingFill {
                Color(uiColor: .quaternarySystemFill).overlay { ProgressView() }
            } else { ProgressView() }
        }
        .task(id: url + account.sessionID.uuidString) {
            let session = account.sessionID
            let authenticated = account.user != nil
            image = nil; owner = session; failed = false
            #if DEBUG
            if LaunchOptions.pointDetailFixture != nil {
                if let local = LaunchOptions.detailImage(named: String(url.dropFirst("fixture://".count))) {
                    image = local
                } else { failed = true }
                return
            }
            #endif
            guard let address = URL(string: url), ["http", "https"].contains(address.scheme?.lowercased() ?? "") else { failed = true; return }
            do {
                let (data, response) = try await CommunityService.withAccess(account: account, session: session, authenticated: authenticated) {
                    if authenticated { return try await OEMAPI.authenticatedData(url: address) }
                    return try await OEMAPI.session.data(from: address)
                }
                guard account.sessionID == session, !Task.isCancelled else { return }
                guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode) else { failed = true; return }
                let maxPixels = Int(min(1536, (targetPoints * displayScale).rounded(.up)))
                let thumbnail = await CommunityThumbnail.load(data, maxPixels: maxPixels)
                guard account.sessionID == session, !Task.isCancelled else { return }
                guard let thumbnail else { failed = true; return }
                image = UIImage(cgImage: thumbnail.image)
            } catch { if account.sessionID == session, !Task.isCancelled, !(error is CancellationError) { failed = true } }
        }
    }
}

private struct CommunityThumbnail: Sendable {
    let image: CGImage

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
                return Self(image: image)
            }
        }
        return await withTaskCancellationHandler {
            await decoding.value
        } onCancel: {
            decoding.cancel()
        }
    }
}

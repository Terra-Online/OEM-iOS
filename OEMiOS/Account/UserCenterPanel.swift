import SwiftUI

struct UserCenterPanel: View {
    @Environment(AccountState.self) private var account
    @Environment(MapState.self) private var map
    @Environment(\.dismiss) private var dismiss

    private struct LoadKey: Equatable {
        let session: UUID
        let kind: String
        let status: String
    }

    @State private var loadedKey: LoadKey?
    @State private var items: [OEMAPI.Contribution] = []
    @State private var cursor: String?
    @State private var loadedPages = 0
    @State private var kind = "image"
    @State private var status = ""
    @State private var loading = false
    @State private var error = false
    @State private var pageFailed = false
    @State private var generation = UUID()
    @State private var pageTask: Task<Void, Never>?
    @State private var expanded = Set<String>()
    @State private var edit: ContributionEdit?
    @State private var editError: String?
    @State private var deletion: OEMAPI.Contribution?
    @State private var busy = false
    @State private var actionID = UUID()
    @State private var mutation: Task<Void, Never>?
    #if DEBUG
    @State private var fixtureLatest = false
    @State private var fixtureEdits: [String: String] = [:]
    @State private var fixtureDeleted = Set<String>()
    #endif

    private var key: LoadKey { .init(session: account.sessionID, kind: kind, status: status) }
    private var now: Date {
        #if DEBUG
        if LaunchOptions.stage5Panel != nil { return LaunchOptions.fixtureNow }
        #endif
        return Date()
    }

    var body: some View {
        let request = key
        List {
            if account.user != nil {
                Section {
                    Picker(map.ui("userHub.contentType"), selection: $kind) {
                        Text(map.ui("userHub.kinds.image")).tag("image")
                        Text(map.ui("userHub.kinds.comment")).tag("comment")
                    }
                    .pickerStyle(.segmented)
                    Picker(map.ui("userHub.reviewStatus"), selection: $status) {
                        Text(map.ui("common.all")).tag("")
                        ForEach(["pending_openai", "pending_audit", "active", "flagged", "stale"], id: \.self) { value in
                            Text(CommunityStatus.label(value, map: map)).tag(value)
                        }
                    }
                    .pickerStyle(.menu)
                }
                if loadedKey == request && !items.isEmpty {
                    ForEach(items) { item in
                        contribution(item)
                    }
                    if loading || error || cursor != nil || editError != nil {
                        Section {
                            if let editError, edit == nil {
                                Text(map.ui(editError)).foregroundStyle(.red)
                            }
                            if error {
                                Text(map.ui("userHub.contributionsError")).foregroundStyle(.red)
                            }
                            if loading {
                                ProgressView().frame(maxWidth: .infinity)
                            } else if error || cursor != nil {
                                Button(map.ui(error ? "userHub.retry" : "userHub.loadMore")) {
                                    requestPage(more: error ? pageFailed : true)
                                }
                            }
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .overlay { emptyState(request: request) }
        .refreshable { await load(more: false, request: request) }
        .navigationTitle(map.ui("userHub.tabs.contributions"))
        .task(id: request) {
            guard request == key, !Task.isCancelled else { return }
            #if DEBUG
            if LaunchOptions.contributionsFixture == .editConflict, loadedKey == nil, kind != "comment" {
                kind = "comment"
                return
            }
            #endif
            cancelRequests()
            busy = false
            edit = nil
            editError = nil
            deletion = nil
            expanded.removeAll()
            items = []
            cursor = nil
            loadedPages = 0
            await load(more: false, request: request)
            #if DEBUG
            if LaunchOptions.stage5Panel != nil, request == key, !Task.isCancelled, let first = items.first {
                if LaunchOptions.contributionsFixture == .reviewHistory {
                    expanded.insert(first.id)
                }
                if LaunchOptions.contributionsFixture == .editConflict, !fixtureLatest, first.canEdit {
                    edit = ContributionEdit(item: first)
                    edit?.draft = "Follow the east entrance and wait for the path to clear."
                    submitEdit()
                }
            }
            #endif
        }
        .onDisappear { cancelRequests() }
        .sheet(isPresented: Binding(get: { edit != nil }, set: { if !$0 { edit = nil } })) {
            editSheet
        }
        .confirmationDialog(map.ui("common.delete"), isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } })) {
            if let deletion {
                Button(map.ui("common.delete"), role: .destructive) { delete(deletion) }
            }
            Button(map.ui("language.cancel"), role: .cancel) { deletion = nil }
        }
    }

    @ViewBuilder private func emptyState(request: LoadKey) -> some View {
        if account.user == nil {
            ContentUnavailableView(map.ui("app.account.login"), systemImage: "person.crop.circle")
        } else if items.isEmpty || loadedKey != request {
            if loadedKey != request || loading {
                ProgressView()
            } else if error {
                ContentUnavailableView {
                    Label(map.ui("userHub.contributionsError"), systemImage: "exclamationmark.triangle")
                } actions: {
                    Button(map.ui("userHub.retry")) { requestPage(more: false) }.buttonStyle(.bordered)
                }
            } else {
                ContentUnavailableView(map.ui("userHub.emptyContributions"), systemImage: "tray",
                                       description: Text(map.ui("userHub.emptyContributionsHint")))
            }
        }
    }

    private var editSheet: some View {
        NavigationStack {
            Form {
                if let latest = edit?.latest {
                    Section {
                        DisclosureGroup(map.ui("app.community.latest")) {
                            CommunityContent(source: latest.content ?? "")
                        }
                        Button(map.ui("app.community.rebase")) {
                            edit?.rebase()
                            editError = nil
                        }
                        .disabled(busy)
                    }
                }
                Section {
                    if let edit, edit.unavailable {
                        Text(verbatim: edit.draft).textSelection(.enabled)
                    } else {
                        CommunityEditor(text: Binding(get: { edit?.draft ?? "" }, set: { edit?.draft = $0 }))
                            .buttonStyle(.borderless)
                            .disabled(busy)
                    }
                }
                if let editError {
                    Section {
                        Text(map.ui(editError)).foregroundStyle(.red)
                        if edit?.conflictRefreshFailed == true {
                            Button(map.ui("userHub.retry"), action: retryConflictRefresh)
                                .disabled(busy)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(map.ui("detail.comments.edit"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    PanelCloseButton(label: map.ui("common.close")) { edit = nil }
                        .disabled(busy)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(map.ui("detail.comments.submitEdit"), action: submitEdit)
                        .disabled(busy || edit?.submission == nil)
                }
            }
        }
        .interactiveDismissDisabled(busy)
    }

    private func contribution(_ item: OEMAPI.Contribution) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Text(relativeTime(item.createdAt)).font(.caption).foregroundStyle(.secondary)
                contributionContent(item)
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if item.canManage { deleteButton(item) }
                if item.canEdit { editButton(item).tint(.accentColor) }
            }
            LabeledContent(map.ui("app.review.publicationStatus")) {
                statusBadge(item.status)
            }
            LabeledContent(map.ui("app.review.reviewStatus")) {
                statusBadge(item.reviewStatus)
            }
            DisclosureGroup(map.ui("app.review.history"), isExpanded: Binding(
                get: { expanded.contains(item.id) },
                set: { if $0 { expanded.insert(item.id) } else { expanded.remove(item.id) } }
            )) {
                ForEach(Array(item.review.path.enumerated()), id: \.offset) { _, step in
                    if let date = step.at, !relativeTime(date).isEmpty {
                        LabeledContent(reviewStep(step.key), value: relativeTime(date))
                    } else {
                        Text(reviewStep(step.key)).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                ForEach(item.review.events ?? []) { event in
                    VStack(alignment: .leading, spacing: 4) {
                        LabeledContent(map.ui(event.source == "ai" ? "app.review.ai" : "app.review.manual")) {
                            statusBadge(event.to)
                        }
                        if let note = event.note, !note.isEmpty { Text(note).textSelection(.enabled) }
                        Text(relativeTime(event.at)).foregroundStyle(.secondary)
                    }.padding(.vertical, 4)
                }
                if item.deletedAt != nil || item.authorDeletedAt != nil || item.adminDeletedAt != nil {
                    Label(map.ui("app.review.deleted"), systemImage: "trash").foregroundStyle(.secondary)
                }
            }
            .font(.subheadline)
            HStack {
                Button {
                    let target: ContentTarget.Kind = item.kind == "image" ? .image : .comment
                    guard map.openMarker(item.markerId, content: ContentTarget(kind: target, id: item.id, snapshotID: item.snapshotId)) else { return }
                    dismiss()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "mappin")
                        Text(map.ui("app.community.point"))
                    }
                    .frame(minHeight: 44, alignment: .leading)
                }
                Spacer()
                if item.canEdit || item.canManage {
                    Menu {
                        if item.canEdit { editButton(item) }
                        if item.canManage { deleteButton(item) }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                    }
                    .accessibilityLabel(map.ui("detail.comments.actions"))
                }
            }
            .buttonStyle(.borderless)
            .disabled(busy)
        }
    }

    @ViewBuilder private func contributionContent(_ item: OEMAPI.Contribution) -> some View {
        #if DEBUG
        if LaunchOptions.stage5Panel != nil, item.kind == "image" {
            Image(uiImage: LaunchOptions.contributionImage)
                .resizable().scaledToFit().frame(maxHeight: 180)
                .accessibilityHidden(true)
        }
        #endif
        if let raw = item.previewUrl, let url = URL(string: raw, relativeTo: OEMAPI.base)?.absoluteURL {
            CommunityRemoteImage(url: url.absoluteString, fit: true)
                .frame(maxWidth: .infinity).frame(height: 180).clipped()
        }
        if let content = item.content, !content.isEmpty { CommunityContent(source: content) }
    }

    private func statusBadge(_ status: String) -> some View {
        let icon: String
        let color: Color
        switch status {
        case "pending_openai", "pending_audit", "pending": (icon, color) = ("clock", .orange)
        case "flagged": (icon, color) = ("flag", .orange)
        case "active", "approved", "published", "public": (icon, color) = ("checkmark.circle", .green)
        case "rejected": (icon, color) = ("xmark.circle", .red)
        case "stale", "archived": (icon, color) = ("archivebox", .secondary)
        default: (icon, color) = ("questionmark.circle", .secondary)
        }
        return HStack(spacing: 5) {
            Image(systemName: icon).font(.subheadline)
            Text(CommunityStatus.label(status, map: map)).font(.subheadline)
        }
        .foregroundStyle(color)
        .multilineTextAlignment(.trailing)
    }

    private func editButton(_ item: OEMAPI.Contribution) -> some View {
        Button {
            editError = nil
            edit = ContributionEdit(item: item)
        } label: {
            Label(map.ui("detail.comments.edit"), systemImage: "pencil")
        }
        .disabled(busy)
    }

    private func deleteButton(_ item: OEMAPI.Contribution) -> some View {
        Button(role: .destructive) { deletion = item } label: {
            Label(map.ui("common.delete"), systemImage: "trash")
        }
        .disabled(busy)
    }

    private func relativeTime(_ date: String) -> String {
        NotificationFormatting.formatRelativeTime(from: date, now: now, locale: map.language)
    }

    private func reviewStep(_ key: String) -> String {
        let label = "app.review." + key
        return map.messages.ui[label] == nil ? key : map.ui(label)
    }

    private func cancelRequests() {
        generation = UUID()
        actionID = UUID()
        pageTask?.cancel()
        mutation?.cancel()
    }

    private func requestPage(more: Bool) {
        let request = key
        pageTask?.cancel()
        pageTask = Task { await load(more: more, request: request) }
    }

    @discardableResult
    private func load(more: Bool, request: LoadKey, pages: Int = 1) async -> Bool {
        guard account.user != nil, request == key, !Task.isCancelled else { return false }
        guard !more || cursor != nil else { return false }
        let ticket = UUID()
        generation = ticket
        loading = true
        error = false
        defer {
            if generation == ticket, request == key {
                loading = false
                loadedKey = request
            }
        }
        var baseQuery = [URLQueryItem(name: "kind", value: request.kind), URLQueryItem(name: "limit", value: "20")]
        if !request.status.isEmpty { baseQuery.append(URLQueryItem(name: "status", value: request.status)) }
        do {
            var resultItems = more ? items : []
            var ids = Set(resultItems.map(\.id))
            var nextCursor = more ? cursor : nil
            var pageCount = more ? loadedPages : 0
            var seenCursors = Set(nextCursor.map { [$0] } ?? [])
            for _ in 0..<pages {
                var query = baseQuery
                if let nextCursor { query.append(URLQueryItem(name: "cursor", value: nextCursor)) }
                let result = try await fetchContributions(query, request: request)
                guard generation == ticket, request == key, !Task.isCancelled else { return false }
                resultItems += result.items.filter { ids.insert($0.id).inserted }
                pageCount += 1
                nextCursor = result.nextCursor.flatMap { seenCursors.insert($0).inserted ? $0 : nil }
                if nextCursor == nil { break }
            }
            items = resultItems
            cursor = nextCursor
            loadedPages = pageCount
            return true
        } catch {
            if generation == ticket, request == key, !Task.isCancelled,
               !(error is CancellationError), (error as? URLError)?.code != .cancelled {
                self.error = true
                pageFailed = more
            }
            return false
        }
    }

    private func fetchContributions(_ query: [URLQueryItem], request: LoadKey) async throws -> OEMAPI.Contributions {
        #if DEBUG
        if LaunchOptions.stage5Panel != nil {
            return try LaunchOptions.fixtureContributions(kind: request.kind, status: request.status,
                                                          latest: fixtureLatest, edits: fixtureEdits, deleted: fixtureDeleted,
                                                          markerID: map.catalog.points[map.region]?.first?.id)
        }
        #endif
        return try await account.withSession(expected: request.session) {
            try await OEMAPI.request("me/v1/contributions", query: query)
        }
    }

    private func submitEdit() {
        guard let submission = edit?.submission else { return }
        perform(isEdit: true) {
            #if DEBUG
            if LaunchOptions.stage5Panel != nil {
                if LaunchOptions.contributionsFixture == .editConflict && !fixtureLatest {
                    fixtureLatest = true
                    throw OEMAPI.Failure(message: "Edit conflict", status: 409, code: "COMMENT_EDIT_CONFLICT")
                }
                fixtureEdits[submission.id] = submission.content
                return
            }
            #endif
            try await CommunityService.edit(id: submission.id, snapshotID: submission.snapshotID, content: submission.content)
        }
    }

    private func delete(_ item: OEMAPI.Contribution) {
        deletion = nil
        perform(isEdit: false) {
            #if DEBUG
            if LaunchOptions.stage5Panel != nil {
                fixtureDeleted.insert(item.id)
                return
            }
            #endif
            try await CommunityService.action(kind: item.kind == "image" ? "images" : "comments", id: item.id, action: "delete")
        }
    }

    private func retryConflictRefresh() {
        guard edit?.conflictRefreshFailed == true else { return }
        performMutation { request, action in
            await refreshEditConflict(request: request, action: action)
        }
    }

    private func refreshEditConflict(request: LoadKey, action: UUID) async {
        // The edited item may be on a page beyond the first one.
        let refreshed = await load(more: false, request: request, pages: max(1, loadedPages))
        guard actionID == action, request == key, !Task.isCancelled else { return }
        if refreshed {
            edit?.setLatest(from: items)
        } else {
            edit?.markConflictRefreshFailed()
        }
        editError = refreshed ? "detail.comments.editConflict" : "userHub.contributionsError"
    }

    private func performMutation(_ work: @escaping @MainActor (LoadKey, UUID) async -> Void) {
        guard !busy, account.user != nil else { return }
        let request = key
        let action = UUID()
        actionID = action
        busy = true
        editError = nil
        mutation = Task {
            guard actionID == action, request == key, !Task.isCancelled else { return }
            defer { if actionID == action, request == key { busy = false } }
            await work(request, action)
        }
    }

    private func perform(isEdit: Bool, operation: @escaping @MainActor () async throws -> Void) {
        performMutation { request, action in
            do {
                #if DEBUG
                if LaunchOptions.stage5Panel != nil { try await operation() }
                else { try await account.withSession(expected: request.session, operation: operation) }
                #else
                try await account.withSession(expected: request.session, operation: operation)
                #endif
                guard actionID == action, request == key, !Task.isCancelled else { return }
                edit = nil
                await load(more: false, request: request)
            } catch {
                guard actionID == action, request == key, !Task.isCancelled, !(error is CancellationError) else { return }
                if isEdit, edit?.recordConflict(error) == true {
                    await refreshEditConflict(request: request, action: action)
                } else if isEdit, edit?.recordUnavailability(error) == true {
                    editError = "detail.comments.editFailed"
                    await load(more: false, request: request, pages: max(1, loadedPages))
                } else {
                    editError = isEdit ? "detail.comments.editFailed" : "userHub.actionError"
                }
            }
        }
    }
}

struct ContributionEdit {
    struct Submission {
        let id: String
        let snapshotID: String
        let content: String
    }

    private let id: String
    private(set) var snapshotID: String
    var draft: String
    private(set) var latest: OEMAPI.Contribution?
    private(set) var needsRebase = false
    private(set) var conflictRefreshFailed = false
    private(set) var unavailable = false

    init(item: OEMAPI.Contribution) {
        id = item.id
        snapshotID = item.snapshotId
        draft = item.content ?? ""
    }

    var submission: Submission? {
        guard !needsRebase, !unavailable, !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              draft.utf16.count <= 2250,
              CommentInline.parse(draft).reduce(0, { $0 + $1.sourceCount }) <= 500 else { return nil }
        return Submission(id: id, snapshotID: snapshotID, content: draft)
    }

    mutating func recordConflict(_ error: Error) -> Bool {
        guard (error as? OEMAPI.Failure)?.code == "COMMENT_EDIT_CONFLICT" else { return false }
        needsRebase = true
        latest = nil
        return true
    }

    mutating func recordUnavailability(_ error: Error) -> Bool {
        guard let failure = error as? OEMAPI.Failure else { return false }
        switch (failure.status, failure.code) {
        case (403, "COMMENT_EDIT_OWNER_ONLY"), (404, "SUBMISSION_NOT_FOUND"):
            unavailable = true
            return true
        default:
            return false
        }
    }

    mutating func markConflictRefreshFailed() {
        conflictRefreshFailed = true
    }

    mutating func setLatest(from items: [OEMAPI.Contribution]) {
        conflictRefreshFailed = false
        latest = items.first { $0.id == id && $0.canEdit }
    }

    mutating func rebase() {
        guard needsRebase, let latest else { return }
        snapshotID = latest.snapshotId
        needsRebase = false
        self.latest = nil
    }
}

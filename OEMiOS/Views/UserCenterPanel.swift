import SwiftUI

struct UserCenterPanel: View {
    @Environment(AccountState.self) private var account
    @Environment(MapState.self) private var map
    @Environment(\.dismiss) private var dismiss
    @State private var loadedSession: UUID?
    @State private var items: [OEMAPI.Contribution] = []
    @State private var cursor: String?
    @State private var kind = "image"
    @State private var status = ""
    @State private var loading = false
    @State private var error: String?
    @State private var generation = UUID()
    @State private var editing: OEMAPI.Contribution?
    @State private var draft = ""
    @State private var editConflict = false
    @State private var deletion: OEMAPI.Contribution?
    @State private var busy = false
    @State private var actionID = UUID()
    @State private var mutation: Task<Void, Never>?
    private var key: String { account.sessionID.uuidString + kind + status }
    var body: some View {
        VStack(spacing: 12) {
            if account.user == nil {
                ContentUnavailableView("请先登录", systemImage: "person.crop.circle")
            } else if loadedSession != account.sessionID {
                ProgressView().frame(maxWidth: .infinity)
            } else {
                Picker("内容类型", selection: $kind) {
                    Text("图片").tag("image")
                    Text("评论").tag("comment")
                }.pickerStyle(.segmented).padding(.horizontal)
                Picker("状态", selection: $status) {
                    Text("全部状态").tag("")
                    ForEach(["pending_openai", "pending_audit", "active", "flagged", "stale"], id: \.self) { value in Text(CommunityStatus.label(value)).tag(value) }
                }.pickerStyle(.menu)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        if let error { Text(error).foregroundStyle(.red); Button(map.ui("userHub.retry")) { let session = account.sessionID; Task { await load(more: false, expected: session) } } }
                        ForEach(items) { item in contribution(item) }
                        if loading { ProgressView().frame(maxWidth: .infinity) }
                        else if cursor != nil { Button(map.ui("userHub.loadMore")) { let session = account.sessionID; Task { await load(more: true, expected: session) } } }
                        else if items.isEmpty && error == nil { Text(map.ui("userHub.emptyContributions")).frame(maxWidth: .infinity).foregroundStyle(.secondary) }
                    }.padding()
                }.refreshable { await load(more: false) }
            }
        }
        .navigationTitle("我的投稿")
        .task(id: key) {
            mutation?.cancel(); actionID = UUID(); busy = false; editing = nil; deletion = nil; draft = ""
            items = []; cursor = nil; loadedSession = account.sessionID
            await load(more: false)
        }
        .onDisappear { generation = UUID(); actionID = UUID(); mutation?.cancel() }
        .sheet(item: $editing) { item in
            NavigationStack {
                VStack(spacing: 16) {
                    if editConflict {
                        if let latest = items.first(where: { $0.id == item.id && $0.canEdit }) {
                            DisclosureGroup("最新版本") { CommunityContent(source: latest.content ?? "") }
                            Button("基于此版本继续编辑") { editing = latest; editConflict = false }
                        }
                    }
                    CommunityEditor(text: $draft).disabled(busy)
                    if let error { Text(error).foregroundStyle(.red) }
                    Button(busy ? "正在保存…" : "提交编辑") {
                        let content = draft
                        let current = editing ?? item
                        perform {
                            try await CommunityService.edit(id: current.id, snapshotID: current.snapshotId, content: content)
                        }
                    }.disabled(busy || editConflict || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || CommentInline.parse(draft).reduce(0, { $0 + $1.sourceCount }) > 500 || draft.utf16.count > 2250)
                }.padding().navigationTitle("编辑评论")
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { editing = nil }.disabled(busy) } }
            }.interactiveDismissDisabled(busy)
        }
        .confirmationDialog(map.ui("common.delete"), isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } })) {
            if let deletion { Button(map.ui("common.delete"), role: .destructive) { perform { try await CommunityService.action(kind: deletion.kind == "image" ? "images" : "comments", id: deletion.id, action: "delete") }; self.deletion = nil } }
            Button("取消", role: .cancel) { deletion = nil }
        }
    }
    private func contribution(_ item: OEMAPI.Contribution) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let raw = item.previewUrl, let url = URL(string: raw, relativeTo: OEMAPI.base)?.absoluteURL {
                CommunityRemoteImage(url: url.absoluteString, fit: true).frame(maxWidth: .infinity).frame(height: 180).clipped()
            }
            if let content = item.content, !content.isEmpty { CommunityContent(source: content) }
            HStack {
                Text(CommunityStatus.label(item.status))
                Spacer()
                Text(CommunityStatus.label(item.reviewStatus))
            }.font(.caption).foregroundStyle(.secondary)
            DisclosureGroup("审核记录") {
                ForEach(Array(item.review.path.enumerated()), id: \.offset) { _, step in
                    HStack { Text(reviewStep(step.key)); Spacer(); Text(step.at ?? "—") }.font(.caption)
                }
                ForEach(item.review.events ?? []) { event in
                    VStack(alignment: .leading, spacing: 4) {
                        Text((event.source == "ai" ? "自动审核" : "人工审核") + " · " + CommunityStatus.label(event.to)).font(.caption)
                        if let note = event.note, !note.isEmpty { Text(note).font(.caption).textSelection(.enabled) }
                        Text(event.at).font(.caption2).foregroundStyle(.secondary)
                    }
                }
                if item.deletedAt != nil || item.authorDeletedAt != nil || item.adminDeletedAt != nil { Text("已删除").foregroundStyle(.secondary) }
            }
            HStack {
                Button("查看点位") {
                    let kind: ContentTarget.Kind = item.kind == "image" ? .image : .comment
                    guard map.openMarker(item.markerId, content: ContentTarget(kind: kind, id: item.id, snapshotID: item.snapshotId)) else { return }
                    dismiss()
                }
                Spacer()
                if item.canEdit { Button("编辑") { draft = item.content ?? ""; error = nil; editConflict = false; editing = item } }
                if item.canManage { Button("删除", role: .destructive) { deletion = item } }
            }.disabled(busy)
        }.padding(12).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }
    private func reviewStep(_ key: String) -> String { ["uploaded": "已提交", "ai": "自动审核", "manual": "人工审核", "public": "公开", "archived": "归档"][key] ?? key }
    private func load(more: Bool, expected: UUID? = nil) async {
        let session = expected ?? account.sessionID
        guard account.user != nil, account.sessionID == session, !Task.isCancelled else { return }
        let category = kind; let filter = status
        let request = UUID(); generation = request
        loading = true; error = nil
        defer { if generation == request && account.sessionID == session { loading = false } }
        var query = [URLQueryItem(name: "kind", value: category), URLQueryItem(name: "limit", value: "20")]
        if !filter.isEmpty { query.append(URLQueryItem(name: "status", value: filter)) }
        if more, let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
        do {
            let result: OEMAPI.Contributions = try await account.withSession(expected: session) { try await OEMAPI.request("me/v1/contributions", query: query) }
            guard generation == request, account.sessionID == session, kind == category, status == filter, !Task.isCancelled else { return }
            if more { let existing = Set(items.map(\.id)); items += result.items.filter { !existing.contains($0.id) } }
            else { items = result.items }
            cursor = result.nextCursor
        } catch { if generation == request, account.sessionID == session, !Task.isCancelled, !(error is CancellationError), (error as? URLError)?.code != .cancelled { self.error = map.ui("userHub.contributionsError") } }
    }
    private func perform(operation: @escaping @MainActor () async throws -> Void) {
        guard !busy, account.user != nil else { return }
        let session = account.sessionID; let action = UUID(); actionID = action
        busy = true; error = nil
        mutation = Task {
            guard actionID == action, account.sessionID == session, !Task.isCancelled else { return }
            defer { if actionID == action && account.sessionID == session { busy = false } }
            do {
                try await account.withSession(expected: session, operation: operation)
                guard actionID == action, account.sessionID == session, !Task.isCancelled else { return }
                editing = nil; draft = ""
                await load(more: false)
            } catch {
                guard actionID == action, account.sessionID == session, !Task.isCancelled, !(error is CancellationError) else { return }
                let conflict = (error as? OEMAPI.Failure)?.code == "COMMENT_EDIT_CONFLICT"
                if conflict {
                    editConflict = true
                    await load(more: false)
                    guard actionID == action, account.sessionID == session, !Task.isCancelled else { return }
                }
                self.error = map.ui(conflict ? "detail.comments.editConflict" : editing != nil ? "detail.comments.editFailed" : "userHub.actionError")
                // Preserve the draft and observed snapshot on conflicts; do not silently rebase.
            }
        }
    }
}

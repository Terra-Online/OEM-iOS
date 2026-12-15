import { execFileSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = fileURLToPath(new URL('../', import.meta.url));
const read = file => readFileSync(path.join(root, file), 'utf8');
const extract = (file, start, end) => {
  const source = read(file);
  const first = source.indexOf(start);
  const last = end ? source.indexOf(end, first) : source.length;
  if (first < 0 || last < 0) throw new Error(`Missing Swift fixture boundary in ${file}`);
  return source.slice(first, last);
};
const contribution = extract('OEMiOS/Community/Community.swift', '    struct Contribution:', '    struct Batch');
const parser = extract('OEMiOS/Community/CommentContent.swift', 'indirect enum CommentInline', 'struct CommunityContent:');
const contributionPanel = 'OEMiOS/Account/UserCenterPanel.swift';
const edit = extract(contributionPanel, 'struct ContributionEdit {');
const loadPages = extract(contributionPanel, '    @discardableResult\n    private func load(', '    private func fetchContributions(');
const submitEdit = extract(contributionPanel, '    private func submitEdit(', '    private func delete(');
const editFlow = extract(contributionPanel, '    private func retryConflictRefresh(', '\n}\n\nstruct ContributionEdit');
const locatorPanel = 'OEMiOS/Locator/LocatorPanel.swift';
const locator = extract(locatorPanel, '@MainActor struct LocatorPanelSession');
const locatorCountdown = extract(locatorPanel, '    private func startBindingCountdown(', '    private func perform(');
const locatorLoad = extract(locatorPanel, '    private func load(expected:', '    private func bind(');
const applyBinding = extract(locatorPanel, '    private func applyBinding(', '    private func unlink(');
const authorize = extract(locatorPanel, '    private func authorize(', '    #if DEBUG\n    private func installFixture');
const binding = extract('OEMiOS/Locator/LocatorState.swift', '    struct BindingSummary:', '\n    struct');
const policy = extract('OEMiOS/Locator/LocatorState.swift', '    struct PolicyTarget:', '\n    struct');
const tests = String.raw`
    struct Failure: Error { let code: String; var status: Int? = nil }
    struct BindingResponse { let binding: BindingSummary }
    @MainActor static var bindingStatus: (() async throws -> BindingResponse)!
    @MainActor static func request(_ path: String, expectedUid: String) async throws -> BindingResponse {
        precondition(path == "binding/v1/endfield/status" && expectedUid == "old-account")
        return try await bindingStatus()
    }
    @MainActor static func post(_ path: String, payload: PolicyTarget) async throws -> BindingResponse {
        precondition(path == "locator/agree-policy")
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(payload)) as! [String: Any]
        precondition(json["provider"] as? String == "skport" && json["bindingVersion"] as? Int == 8)
        precondition(json["serverId"] as? Int == 2 && json["roleId"] as? String == "A")
        return try await bindingStatus()
    }
}

@propertyWrapper final class State<Value> {
    var wrappedValue: Value
    init(wrappedValue: Value) { self.wrappedValue = wrappedValue }
}

@MainActor final class AccountState {
    struct User { var uid: String }
    var user: User? = .init(uid: "old-account")
    var sessionID = UUID()

    func withSession<T>(expected: UUID, operation: () async throws -> T) async throws -> T {
        precondition(sessionID == expected)
        // Return a held response even after switching accounts to exercise the
        // panel's own guard before it changes tracking or presentation state.
        return try await operation()
    }
}

@MainActor enum CommunityService {
    static var editRequests: [ContributionEdit.Submission] = []
    static var nextFailure: OEMAPI.Failure?

    static func edit(id: String, snapshotID: String, content: String) async throws {
        editRequests.append(.init(id: id, snapshotID: snapshotID, content: content))
        if let failure = nextFailure {
            nextFailure = nil
            throw failure
        }
    }
}

@MainActor struct ContributionPanelHarness {
    private struct LoadKey: Equatable {
        let kind = "comment"
        let status = ""
        let session: UUID
    }
    private let account = AccountState()
    private var key: LoadKey { .init(session: account.sessionID) }
    @State private var loadedKey: LoadKey? = nil
    @State private var cursor: String? = nil
    @State private var loadedPages = 0
    @State private var loading = false
    @State private var error = false
    @State private var pageFailed = false
    @State private var generation = UUID()
    @State private var actionID = UUID()
    @State private var busy = false
    @State private var mutation: Task<Void, Never>? = nil
    @State private(set) var items: [OEMAPI.Contribution] = []
    @State var edit: ContributionEdit? = nil
    @State private(set) var editError: String? = nil
    let fetch: (String?) throws -> OEMAPI.Contributions

    private func fetchContributions(_ query: [URLQueryItem], request: LoadKey) async throws -> OEMAPI.Contributions {
        precondition(request == key)
        return try fetch(query.first { $0.name == "cursor" }?.value)
    }

    func loadTwoPages() async {
        let loaded = await load(more: false, request: key, pages: 2)
        precondition(loaded && loadedPages == 2)
    }

    func submit() async {
        submitEdit()
        await mutation?.value
    }

    func retryRefresh() async {
        retryConflictRefresh()
        await mutation?.value
    }
${loadPages}
${submitEdit}
${editFlow}
}

@MainActor struct LocatorPanelHarness {
    final class Map { var panel: String? = "locator" }
    final class LocatorState {
        struct BindingChanged: Error {}
        let bindingRevision = 0
        var bindingSummary: OEMAPI.BindingSummary?
        var started: OEMAPI.BindingSummary?
        func updateBinding(_ binding: OEMAPI.BindingSummary, map: Map, account: AccountState) { bindingSummary = binding }
        func start(map: Map, account: AccountState, summary: OEMAPI.BindingSummary) { started = summary }
    }
    let account = AccountState()
    let locator = LocatorState()
    let map = Map()
    @State private(set) var readyAfter: Date? = nil
    @State private(set) var binding: OEMAPI.BindingSummary? = nil
    @State private(set) var loadedSession: UUID? = nil
    @State private(set) var busy = false
    @State private var error: String? = nil

    func loadStatus() async { await load(expected: account.sessionID) }
    func agree() async { await authorize(expected: account.sessionID) }
${locatorCountdown}
${locatorLoad}
${applyBinding}
${authorize}
}

@main struct Test {
    static func item(_ snapshot: String, visibility: String = "public") -> OEMAPI.Contribution {
        .init(id: "comment", kind: "comment", markerId: "marker", poiType: "crate",
              content: "Text for " + snapshot, previewUrl: nil, status: "active",
              snapshotId: snapshot, reviewStatus: "approved", visibility: visibility,
              createdAt: "2026-01-01", deletedAt: nil, authorDeletedAt: nil, adminDeletedAt: nil,
              review: .init(events: [], path: [], manual: false, published: true))
    }

    @MainActor static func editRecoveryChecks() async {
        var latest = item("observed")
        var failSecondPage = false
        var cursors: [String?] = []
        let panel = ContributionPanelHarness { cursor in
            cursors.append(cursor)
            if cursor == nil { return .init(items: [], nextCursor: "page-2") }
            precondition(cursor == "page-2")
            if failSecondPage { throw URLError(.notConnectedToInternet) }
            return .init(items: [latest], nextCursor: nil)
        }
        await panel.loadTwoPages()
        panel.edit = ContributionEdit(item: panel.items[0])
        let draft = "Keep this **draft**"
        panel.edit?.draft = draft

        latest = item("current")
        failSecondPage = true
        CommunityService.editRequests = []
        CommunityService.nextFailure = .init(code: "COMMENT_EDIT_CONFLICT", status: 409)
        await panel.submit()
        precondition(cursors == [nil, "page-2", nil, "page-2"])
        precondition(panel.edit?.needsRebase == true && panel.edit?.conflictRefreshFailed == true)
        precondition(panel.edit?.draft == draft && panel.edit?.snapshotID == "observed")
        precondition(panel.edit?.submission == nil && panel.items[0].snapshotId == "observed")
        precondition(panel.editError == "userHub.contributionsError")

        failSecondPage = false
        await panel.retryRefresh()
        precondition(cursors == [nil, "page-2", nil, "page-2", nil, "page-2"])
        precondition(panel.edit?.conflictRefreshFailed == false && panel.edit?.needsRebase == true)
        precondition(panel.edit?.latest?.snapshotId == "current" && panel.edit?.submission == nil)
        precondition(panel.edit?.draft == draft && panel.edit?.snapshotID == "observed")
        panel.edit?.rebase()
        await panel.submit()
        precondition(panel.edit == nil && panel.editError == nil)
        let requests = CommunityService.editRequests
        precondition(requests.map(\.snapshotID) == ["observed", "current"])
        precondition(requests.map(\.content) == [draft, draft])
    }

    @MainActor static func unavailableEditCheck(status: Int, code: String) async {
        var result: [OEMAPI.Contribution] = [item("observed")]
        var secondPageLoads = 0
        let panel = ContributionPanelHarness { cursor in
            if cursor == nil { return .init(items: [], nextCursor: "page-2") }
            secondPageLoads += 1
            return .init(items: result, nextCursor: nil)
        }
        await panel.loadTwoPages()
        panel.edit = ContributionEdit(item: panel.items[0])
        panel.edit?.draft = "Draft kept for copying"
        result = status == 403 ? [item("current", visibility: "private")] : []
        CommunityService.editRequests = []
        CommunityService.nextFailure = .init(code: code, status: status)
        await panel.submit()
        precondition(secondPageLoads == 2 && panel.items.map(\.canEdit) == result.map(\.canEdit))
        precondition(panel.edit?.unavailable == true && panel.edit?.submission == nil)
        precondition(panel.edit?.draft == "Draft kept for copying" && panel.edit?.snapshotID == "observed")
        precondition(panel.editError == "detail.comments.editFailed")
        await panel.submit()
        precondition(CommunityService.editRequests.count == 1, "Unavailable edits must not submit again")
    }

    @MainActor static func locatorCountdownCheck(afterFailure: Bool) async throws {
        let panel = LocatorPanelHarness()
        if afterFailure {
            OEMAPI.bindingStatus = { throw URLError(.notConnectedToInternet) }
            await panel.loadStatus()
            precondition(panel.loadedSession == panel.account.sessionID && panel.binding == nil && panel.readyAfter == nil)
        }
        var held: CheckedContinuation<OEMAPI.BindingResponse, Never>?
        OEMAPI.bindingStatus = { await withCheckedContinuation { held = $0 } }
        let task = Task { await panel.loadStatus() }
        for _ in 0..<100 where held == nil { try await Task.sleep(for: .milliseconds(5)) }
        guard let held else { preconditionFailure("Status request never started") }
        precondition(panel.busy && panel.binding == nil && panel.readyAfter == nil)
        let statusResolvedAt = Date()
        held.resume(returning: .init(binding: .init(bound: false, enabled: false, roleId: nil, serverId: nil,
                                                    nickname: nil, serverName: nil)))
        await task.value
        precondition(panel.loadedSession == panel.account.sessionID && panel.binding?.bound == false && !panel.busy)
        guard let readyAfter = panel.readyAfter else { preconditionFailure("Visible form needs a countdown") }
        precondition(readyAfter >= statusResolvedAt.addingTimeInterval(5) && readyAfter <= Date().addingTimeInterval(5),
                     "The full countdown must begin after the pending status request resolves")
    }

    static func editChecks() {
        var editor = ContributionEdit(item: item("observed"))
        let draft = "**New route** :sns_001:"
        editor.draft = draft
        let first = editor.submission!
        precondition(first.id == "comment" && first.content == draft && first.snapshotID == "observed")

        precondition(editor.recordConflict(OEMAPI.Failure(code: "COMMENT_EDIT_CONFLICT")))
        precondition(editor.submission == nil && editor.draft == draft && editor.snapshotID == "observed")
        editor.setLatest(from: [])
        editor.rebase()
        precondition(editor.submission == nil && editor.latest == nil)
        editor.setLatest(from: [item("new", visibility: "private")])
        editor.rebase()
        precondition(editor.submission == nil && editor.latest == nil && editor.snapshotID == "observed")

        editor.setLatest(from: [item("new")])
        precondition(editor.submission == nil && editor.latest?.content == "Text for new")
        precondition(editor.draft == draft && editor.snapshotID == "observed")
        editor.rebase()
        let retry = editor.submission!
        precondition(retry.id == first.id && retry.content == draft && retry.snapshotID == "new")
        editor.draft = String(repeating: "a", count: 501)
        precondition(editor.submission == nil)
        editor.draft = String(repeating: ":sns_001:", count: 250)
        precondition(editor.submission != nil)
        editor.draft += ":sns_001:"
        precondition(editor.submission == nil)
    }

    @MainActor static func staleLocatorChecks(authorizing: Bool) async throws {
        let account = AccountState()
        let session = LocatorPanelSession(account, expected: account.sessionID)!
        var held: CheckedContinuation<String, Never>?
        var tracking = false
        var panelOpen = true
        var role: String?
        let task = Task { @MainActor in
            do {
                try await session.applyResponse(account) {
                    await withCheckedContinuation { held = $0 }
                } apply: { value in
                    if authorizing {
                        tracking = true
                        panelOpen = false
                    } else {
                        role = value
                    }
                }
                preconditionFailure("A stale locator response was accepted")
            } catch is CancellationError {
                return
            }
        }
        for _ in 0..<100 where held == nil { try await Task.sleep(for: .milliseconds(5)) }
        guard let held else { preconditionFailure("Locator request never started") }
        account.sessionID = UUID()
        // A same-UID relogin must invalidate an old authorization as well.
        if !authorizing { account.user = .init(uid: "new-account") }
        held.resume(returning: "old-role")
        try await task.value
        precondition(!tracking && panelOpen && role == nil)
        let current = LocatorPanelSession(account, expected: account.sessionID)!
        try await current.applyResponse(account) { "new-role" } apply: { role = $0 }
        precondition(role == "new-role")
    }

    @MainActor static func main() async throws {
        editChecks()
        await editRecoveryChecks()
        await unavailableEditCheck(status: 403, code: "COMMENT_EDIT_OWNER_ONLY")
        await unavailableEditCheck(status: 404, code: "SUBMISSION_NOT_FOUND")
        try await locatorCountdownCheck(afterFailure: false)
        try await locatorCountdownCheck(afterFailure: true)
        try await staleLocatorChecks(authorizing: false)
        try await staleLocatorChecks(authorizing: true)
        let panel = LocatorPanelHarness()
        var result = OEMAPI.BindingSummary(bound: true, enabled: true, roleId: "A", serverId: 2,
                                           nickname: nil, serverName: nil, provider: "skport", bindingVersion: 8)
        OEMAPI.bindingStatus = { .init(binding: result) }
        await panel.loadStatus()
        let selected = result
        result = .init(bound: true, enabled: true, roleId: "B", serverId: 2, nickname: nil,
                       serverName: nil, provider: "skport", bindingVersion: 8)
        await panel.agree()
        precondition(panel.locator.started == nil && panel.map.panel != nil)
        result = selected
        result.bindingVersion = 9
        await panel.agree()
        precondition(panel.locator.started == nil && panel.map.panel != nil)
        result.bindingVersion = 8
        await panel.agree()
        precondition(panel.locator.started?.bindingVersion == 8 && panel.map.panel == nil)
        print("PASS: Stage 5 rebase, refresh retry, owner loss, deletion, locator countdown, stale bind and authorization, policy target and version")
    }
}
`;

const temporary = mkdtempSync(path.join(tmpdir(), 'oem-stage5-panels-'));
try {
  const source = path.join(temporary, 'Check.swift');
  const binary = path.join(temporary, 'check');
  writeFileSync(source, ['import Foundation', parser, edit, locator, 'enum OEMAPI {', contribution, binding, policy, tests].join('\n'));
  execFileSync('swiftc', ['-parse-as-library', source, '-o', binary], { cwd: root, stdio: 'inherit' });
  execFileSync(binary, [], { cwd: root, stdio: 'inherit' });
} finally {
  rmSync(temporary, { recursive: true, force: true });
}

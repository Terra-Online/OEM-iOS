// Exercise production detail state and fixtures without UIKit, a backend, or a simulator.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const read = name => readFile(path.join(root, name), 'utf8');
const [content, views, drawer, service, models, routing, launch, localization, catalog, layerIndex, anchors, panels, mapState] = await Promise.all([
  read('OEMiOS/Community/CommentContent.swift'),
  read('OEMiOS/Community/CommunityViews.swift'),
  read('OEMiOS/Map/DrawerPanels.swift'),
  read('OEMiOS/Community/CommunityService.swift'),
  read('OEMiOS/Community/Community.swift'),
  read('OEMiOS/App/Routing.swift'),
  read('OEMiOS/Debug/LaunchOptions.swift'),
  read('scripts/localization/app-ui.json').then(JSON.parse),
  read('OEMiOS/Resources/Assets/catalog.json').then(JSON.parse),
  read('OEMiOS/Resources/Assets/layers/index.json').then(JSON.parse),
  readFile(path.join(root, 'OEMiOS/Resources/Assets/layers/anchors.bin')),
  read('OEMiOS/Shared/AppPanels.swift'),
  read('OEMiOS/Map/MapState.swift'),
]);

const declaration = (source, name) => {
  const match = source.match(new RegExp(`^(?:private )?(?:indirect )?(?:struct|enum) ${name}\\b[\\s\\S]*?^}`, 'm'));
  assert.ok(match, `Missing production declaration ${name}`);
  return match[0];
};
const detailConstants = launch.match(/^    static let (?:detailPointID|detailImageID|detailCommentID|fixtureNow) = .+$/gm);
assert.equal(detailConstants?.length, 4);
const pointID = launch.match(/static let detailPointID = "(\d+)"/)?.[1];
const point = catalog.points.Valley_4.find(candidate => candidate.id === pointID);
assert.ok(point && point.subregion === 'VL_1' && point.type === 'nar_media_map01_117_1');
assert.equal(catalog.items.find(item => item.id === point.type)?.category, 'archives');
assert.ok(catalog.progress.pointIds.includes(pointID));
for (const language of ['en-US', 'zh-CN']) {
  const archive = JSON.parse(await read(`OEMiOS/Resources/Assets/files/text/${language}/${point.type}.json`));
  assert.ok(archive.content.trim());
}
const range = layerIndex.anchorRanges.find(candidate => candidate.level === 'map01_lv001');
assert.ok(range && Array.from({ length: range.count }, (_, index) =>
  anchors.readBigUInt64LE((range.start + index) * 24)).includes(BigInt(pointID)));
assert.equal(Object.keys(localization).length, 22);
for (const [language, keys] of Object.entries(localization)) {
  for (const key of ['app.pointDetail.collected', 'app.editor.format', 'app.editor.bold', 'app.editor.italic', 'app.editor.underline', 'app.editor.strikethrough', 'app.community.upload']) {
    assert.ok(Object.hasOwn(keys, key) && keys[key], `Missing ${language} translation of ${key}`);
  }
}

const progressCore = declaration(mapState, 'ProgressCount');
const imageControlsVisibility = views.match(/^    private var hasImageControls: Bool \{[\s\S]*?^    }/m)?.[0];
assert.ok(imageControlsVisibility);
assert.match(views, /if !imageFeed\.isEmpty \{ imageGallery\.id\("point-images"\) \}\s*else if target\?\.kind == \.image \{[^\n]+\}\s*actionsBelowImages\(\)\s*if hasImageControls/, 'Detail actions follow the gallery and stay visible when it is empty');
assert.match(views, /if let error = state\.imageError \{ CommunityFeedback\(message: error\) \}/);
assert.match(views, /let localized = map\.communityMessage\(message\)/);
const carousel = declaration(views, 'PointImageCarousel');
assert.match(carousel, /alt: image\.content\.flatMap/);
assert.doesNotMatch(carousel, /Text\([^\n]*(caption|image\.content)/);
const remoteImage = declaration(views, 'CommunityRemoteImage');
assert.match(remoteImage, /if let alt \{ photo\.accessibilityLabel\(alt\) \}\s*else \{ photo \}/,
  'An omitted alt must preserve existing image accessibility');
const commentSection = views.match(/^    private func commentContent\([^\n]+\) -> some View \{[\s\S]*?^    }/m)?.[0];
assert.ok(commentSection);
assert.match(commentSection, /emptyWithRule[^\n]*\n\s*}\n {12}commentComposer\n {8}}/,
  'Guests must see the shared composer even when the comment list is empty');
assert.doesNotMatch(commentSection, /auth\.openAccount|point\.comments\.signIn|app\.community\.(all|mine)|detail\.tabs\.comments/);
assert.doesNotMatch(views, /DrawerSectionCard\(\)/, 'Point community content uses the detail surface directly');
const commentActions = views.match(/private func commentActions\([\s\S]*?^    }/m)?.[0];
assert.ok(commentActions);
assert.doesNotMatch(commentActions, /comment\.score/, 'Comment vote buttons only show their selected state');
assert.match(views, /submit: submitComment\s*\)\)\s*\.disabled\(state\.busy\)/);
assert.match(views, /private func submitComment\(\) \{[\s\S]*?!state\.busy, editConflict == nil, composer\.canSubmit else \{ return \}\s*guard account\.user != nil else \{\s*auth\.openAccount\(\)\s*return\s*}\s*let submitted = composer\s*perform\(/,
  'Only a valid, idle Publish can prompt for sign-in, which must return before sending a comment');
assert.match(views, /\.task\(id: pageKey\) \{\s*guard !Task\.isCancelled else \{ return \}\s*composer\.bind\(to: draftOwner\)/);
const feedbackMethods = mapState.match(/^    func (?:message|communityMessage)\(_ text: String\) -> String \{[\s\S]*?^    }/gm);
assert.equal(feedbackMethods?.length, 2);
const pointDetail = declaration(drawer, 'PointDetail');
assert.doesNotMatch(pointDetail, /DrawerSectionCard\(\)/, 'Point detail tabs share the outer surface');
assert.match(pointDetail, /if let archive, archive\.request == archiveRequest \{\s+ArchiveContent\(content: archive\.content/);
assert.match(pointDetail, /}\s*\.font\(\.body\)\s*\.foregroundStyle\(\.primary\)\s*\.task\(id: archiveRequest\) \{/);
assert.doesNotMatch(declaration(panels, 'ArchiveContent'), /\.task\(/);
assert.match(content, /shouldChangeTextIn range: NSRange[\s\S]*?guard textView\.markedTextRange == nil[\s\S]*?source\.replacingCharacters\(in: range, with: replacement\)/);

const composer = declaration(content, 'CommunityEditor');
assert.doesNotMatch(composer, /strokeBorder|editorFocused|onFocusChange/, 'The floating composer stays borderless while focused');
assert.match(composer, /\.background\(fill, in: shape\)\s*\.shadow\(/, 'Keep the floating surface and shadow');

const harness = String.raw`
import Foundation
enum Catalog { struct Point { let id: String; let token: String?; let type: String } }
@MainActor final class AccountState {
    var sessionID = UUID()
    var user: String? = "fixture"
    func withSession<T>(expected: UUID, operation: () async throws -> T) async throws -> T {
        precondition(LaunchOptions.pointDetailFixture == nil, "Fixture entered the live authenticated transport")
        precondition(sessionID == expected && user != nil)
        return try await operation()
    }
}
@MainActor final class MapState {
    var detail: Catalog.Point?
    var navigationTarget: MarkerTarget?
    var detailNavigationRevision = 0
    struct Messages: Decodable { let ui: [String: String] }
    var messages = Messages(ui: [:])
    func ui(_ key: String) -> String { messages.ui[key] ?? key }
}
enum OEMAPI {
    static let base = URL(string: "http://127.0.0.1")!
    struct Empty: Decodable {}
    struct Failure: LocalizedError {
        let message: String
        var status: Int? = nil
        var code: String? = nil
        var errorDescription: String? { message }
    }
    static func withAnonymous<T>(operation: () async throws -> T) async throws -> T {
        preconditionFailure("Fixture entered the live anonymous transport")
    }
    @MainActor static func request<T: Decodable>(_ path: String, method: String = "GET", body: [String: String]? = nil, query: [URLQueryItem] = []) async throws -> T {
        precondition(LaunchOptions.pointDetailFixture == nil, "Fixture escaped to \(path)")
        return try JSONDecoder().decode(T.self, from: OffPageTransport.response(path, method: method, body: body, query: query))
    }
    @MainActor static func send<T: Decodable>(_ request: URLRequest) async throws -> T {
        precondition(LaunchOptions.pointDetailFixture == nil)
        precondition(request.httpMethod == "POST" && request.url?.path == "/uploads/v1/images")
        let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
        for field in ["markerId", "poiHash", "poiType", "file"] {
            precondition(body.contains("name=\"\(field)\""), "Missing image upload field: \(field)")
        }
        precondition(!body.contains("name=\"content\""), "Atlos uploads only the image and point identity")
        return try JSONDecoder().decode(T.self, from: Data(#"{"ok":true,"submission":{"id":"new-image","snapshotId":"new-image-snapshot","status":"pending_audit"}}"#.utf8))
    }
    @MainActor static func post<T: Decodable, Payload: Encodable>(_ path: String, payload: Payload) async throws -> T {
        precondition(LaunchOptions.pointDetailFixture == nil && path == "uploads/v1/comments/translations")
        let data = try await withCheckedThrowingContinuation { OffPageTransport.pendingTranslation = $0 }
        return try JSONDecoder().decode(T.self, from: data)
    }
}
@MainActor private enum OffPageTransport {
    static let id = "mine-off-page"
    static var contextReads = 0
    static var saved: String?
    static var pendingTranslation: CheckedContinuation<Data, Error>?
    static var testingLinks = false

    static func response(_ path: String, method: String, body: [String: String]?, query: [URLQueryItem]) throws -> Data {
        let marker = LaunchOptions.detailPointID
        let stale = ["id": id, "markerId": marker, "status": "active", "snapshotId": "stale", "content": "Old copy"]
        let latest = ["id": id, "markerId": marker, "status": "active", "snapshotId": "current", "content": "Current copy"]
        let empty: [String: Any] = ["items": []]
        let response: [String: Any]
        switch (method, path) {
        case ("GET", "uploads/v1/images"):
            let image: [String: Any] = [
                "id": "public-image", "markerId": marker, "url": "https://assets.example/public.webp",
                "snapshotId": "public-version", "content": NSNull(), "author": NSNull(), "status": "active",
                "upvoteCount": 0, "flagCount": 0, "createdAt": "2026-12-11T01:00:00Z"
            ]
            var ownImage = image
            ownImage["id"] = "own-image"
            ownImage["status"] = "pending_audit"
            ownImage["content"] = "Legacy alternative text"
            ownImage["url"] = "https://api.example/uploads/v1/file/private.webp"
            ownImage["filePath"] = "private.webp"
            ownImage["poiHash"] = "poi-hash"
            ownImage["poiType"] = "poi-type"
            response = ["images": ["items": [image]], "mine": ["items": [ownImage]]]
        case ("GET", "uploads/v1/comments"):
            if testingLinks {
                var root = publicComment("root", marker: marker)
                root["score"] = 10
                root["viewerVote"] = 1
                root["flagged"] = true
                root["translatedContent"] = "Translation of old root"
                root["translationSourceLanguage"] = "zh-CN"
                root["translationStatus"] = "failed"
                root["translationHidden"] = true
                root["replies"] = [publicComment("parent", marker: marker, parent: "root", depth: 1)]
                var pending = publicComment("own-pending", marker: marker)
                pending["status"] = "pending_audit"
                response = ["items": [root, pending]]
            } else { response = empty }
        case ("GET", "uploads/v1/comments/mine"): response = ["items": [stale]]
        case ("GET", "uploads/v1/comments/\(id)"):
            precondition(query.contains(URLQueryItem(name: "markerId", value: marker)))
            contextReads += 1
            response = ["item": ["targetId": id, "path": [latest], "replies": [], "repliesTruncated": false]]
        case ("GET", "uploads/v1/comments/linked"), ("GET", "uploads/v1/comments/foreign-descendant"):
            precondition(query == [URLQueryItem(name: "markerId", value: marker)])
            let target = path.hasSuffix("/linked") ? "linked" : "foreign-descendant"
            var root = publicComment("root", marker: marker)
            root["snapshotId"] = "new-root-snapshot"
            root["content"] = "Updated root body"
            root["status"] = "flagged"
            let parent: [String: Any] = ["type": "placeholder", "id": "parent", "markerId": marker,
                                         "parentId": "root", "depth": 1, "replyCount": 1, "replies": []]
            response = ["item": [
                "targetId": target,
                "path": [root, parent,
                         publicComment(target, marker: marker, parent: "parent", depth: 2)],
                "replies": [
                    publicComment("direct", marker: marker, parent: target, depth: 3),
                    publicComment("nested", marker: target == "linked" ? marker : "another-marker", parent: "direct", depth: 4)
                ],
                "repliesTruncated": false
            ]]
        case ("GET", "uploads/v1/comments/hidden"):
            let placeholder: [String: Any] = ["type": "placeholder", "id": "hidden", "markerId": marker,
                                              "parentId": NSNull(), "depth": 0, "replyCount": 0, "replies": []]
            response = ["item": ["targetId": "hidden", "path": [placeholder], "replies": [], "repliesTruncated": false]]
        case ("GET", "uploads/v1/comments/missing"), ("GET", "uploads/v1/comments/wrong-marker"):
            throw OEMAPI.Failure(message: "Comment not found.", status: 404, code: "COMMENT_NOT_FOUND")
        case ("GET", "uploads/v1/comments/temporarily-unavailable"):
            throw OEMAPI.Failure(message: "Service unavailable.", status: 503)
        case ("POST", "uploads/v1/comments/\(id)/edit"):
            guard body?["parentSnapshotId"] == "current" else {
                throw OEMAPI.Failure(message: "Comment has changed", status: 409, code: "COMMENT_EDIT_CONFLICT")
            }
            saved = body?["content"]
            response = ["submission": ["id": id, "snapshotId": "saved", "status": "active"]]
        default: preconditionFailure("Unexpected transport request: \(method) \(path)")
        }
        return try JSONSerialization.data(withJSONObject: response)
    }

    private static func publicComment(_ id: String, marker: String, parent: String? = nil, depth: Int = 0) -> [String: Any] {
        ["type": "comment", "id": id, "markerId": marker, "parentId": parent as Any? ?? NSNull(),
         "depth": depth, "replyCount": 0, "replies": [], "snapshotId": id + "-snapshot",
         "content": "Body for " + id, "poiHash": "poi-hash", "poiType": "poi-type",
         "author": ["nickname": "Author", "publicUid": "100001AB", "avatar": 8],
         "status": "active", "score": 0, "viewerVote": 0, "flagged": false, "createdAt": "2026-12-11T01:00:00Z"]
    }
}
`;
const tests = String.raw`
@MainActor private func waitForWrite(_ state: CommunityState) async {
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while state.busy && ContinuousClock.now < deadline { await Task.yield() }
    precondition(!state.busy, "Write did not settle")
}

@MainActor private func checkOffPageConflictAndOverlap(point: Catalog.Point, account: AccountState) async {
    LaunchOptions.pointDetailFixture = nil
    let state = CommunityState()
    await state.load(point: point, account: account)
    precondition(state.comments.isEmpty && state.ownComments.count == 1)
    let comment = state.ownComments[0]
    var draft = PointCommentDraft(editing: comment)
    draft.text = "Preserved Mine draft"
    let proposed = draft.text
    state.perform(point: point, account: account, editing: comment) {
        _ = try await CommunityService.edit(id: comment.id, snapshotID: comment.snapshotId!, content: proposed)
    }
    await waitForWrite(state)
    precondition(state.comments.isEmpty && state.ownComments[0].snapshotId == "stale" && state.focusedID == nil)
    precondition(OffPageTransport.contextReads == 1 && state.editConflict?.matches(draft.editing) == true)
    guard let latest = state.editConflict?.latest else { preconditionFailure("Missing off-page rebase") }
    precondition(latest.snapshotId == "current" && latest.content == "Current copy")
    draft.rebase(onto: latest)
    state.clearEditConflict()
    precondition(draft.canSubmit && draft.text == proposed && draft.editing?.snapshotId == "current")
    let rebasedSnapshot = draft.editing!.snapshotId!
    state.perform(point: point, account: account, editing: draft.editing) {
        _ = try await CommunityService.edit(id: comment.id, snapshotID: rebasedSnapshot, content: proposed)
    }
    await waitForWrite(state)
    precondition(OffPageTransport.saved == proposed && state.operationMessage(in: .comment) == nil)

    state.translate(latest, language: "en-US", account: account)
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while OffPageTransport.pendingTranslation == nil && ContinuousClock.now < deadline { await Task.yield() }
    guard let pending = OffPageTransport.pendingTranslation else { preconditionFailure("Translation never started") }
    state.perform(point: point, account: account, area: .image, errorMessage: { _ in "detail.errors.fileTooLarge" }) {
        throw OEMAPI.Failure(message: "Image transport error")
    }
    await waitForWrite(state)
    precondition(state.translating.contains(latest.id) && state.operationMessage(in: .comment) == nil)
    precondition(state.operationMessage(in: .image) == "detail.errors.fileTooLarge")
    OffPageTransport.pendingTranslation = nil
    pending.resume(throwing: OEMAPI.Failure(message: "Translation failed while uploading"))
    let translationDeadline = ContinuousClock.now.advanced(by: .seconds(2))
    while state.translating.contains(latest.id) && ContinuousClock.now < translationDeadline { await Task.yield() }
    precondition(state.operationMessage(in: .comment) == "Translation failed while uploading")
    precondition(state.operationMessage(in: .image) == "detail.errors.fileTooLarge")
}

@MainActor private func checkBayesLinksAndImages(point: Catalog.Point, account: AccountState) async throws {
    OffPageTransport.testingLinks = true
    defer { OffPageTransport.testingLinks = false }
    let state = CommunityState()
    await state.load(point: point, account: account)
    precondition(state.images.count == 1 && state.images[0].content == nil)
    precondition(state.mine.count == 1 && state.mine[0].content == "Legacy alternative text")
    let receipt = try await CommunityService.upload(point: point, data: Data([1, 2]), mime: "image/jpeg", filename: "image.jpg")
    precondition(receipt.submission.status == "pending_audit")

    let current = ContentTarget(kind: .comment, id: "root")
    await state.reveal(current, point: point, account: account)
    precondition(state.hasFocus(matching: current), "Loaded comments are focused without another read")
    for id in ["missing", "wrong-marker", "temporarily-unavailable", "foreign-descendant", "own-pending"] {
        let unavailable = ContentTarget(kind: .comment, id: id)
        await state.reveal(unavailable, point: point, account: account)
        precondition(state.focusedID == nil && state.notice == nil && state.commentError == nil)
        precondition(state.comments.map(\.id) == ["root", "own-pending"] && state.comments[0].replies.map(\.id) == ["parent"])
    }

    let target = ContentTarget(kind: .comment, id: "linked", snapshotID: "old-snapshot")
    await state.reveal(target, point: point, account: account)
    precondition(state.hasFocus(matching: target) && state.notice == nil)
    let updatedRoot = state.comments[0]
    precondition(updatedRoot.snapshotId == "new-root-snapshot" && updatedRoot.content == "Updated root body" && updatedRoot.status == "flagged")
    precondition(updatedRoot.score == 10 && updatedRoot.viewerVote == 1 && updatedRoot.flagged == true)
    precondition(updatedRoot.translatedContent == nil && updatedRoot.translationSourceLanguage == nil
                 && updatedRoot.translationStatus == nil && updatedRoot.translationHidden == nil)
    let parent = updatedRoot.replies[0]
    precondition(parent.isPlaceholder && parent.content == nil && parent.author == nil)
    precondition(parent.replies.map(\.id) == ["linked"])
    precondition(parent.replies[0].replies.map(\.id) == ["direct"] && parent.replies[0].replies[0].replies.map(\.id) == ["nested"],
                 "Bayes sends a flat descendant list with parent IDs")

    let hidden = ContentTarget(kind: .comment, id: "hidden")
    await state.reveal(hidden, point: point, account: account)
    precondition(state.hasFocus(matching: hidden) && state.comments.last?.isPlaceholder == true && state.notice == nil)
    precondition(state.comments[0].replies[0].isPlaceholder, "Changing focus must not bring hidden cached content back")
}

@MainActor private func runChecks() async throws {
    let account = AccountState()
    let state = CommunityState()
    let point = Catalog.Point(id: LaunchOptions.detailPointID, token: nil, type: "nar_media_map01_117_1")
    let empty = CommunityState()
    LaunchOptions.pointDetailEmptyComments = true
    LaunchOptions.pointDetailFixture = .guest
    account.user = nil
    await empty.load(point: point, account: account)
    precondition(empty.comments.isEmpty && empty.commentError == nil && !empty.loading)
    let unavailable = ContentTarget(kind: .comment, id: LaunchOptions.detailCommentID)
    await empty.reveal(unavailable, point: point, account: account)
    precondition(empty.comments.isEmpty && empty.commentError == nil && empty.notice == nil && !empty.hasFocus(matching: unavailable),
                 "A missing target must leave the guest on the ordinary empty comment feed")
    let guest = PointCommentDraft.Owner(pointID: point.id, accountUID: nil, sessionEpoch: nil)
    let signedIn = PointCommentDraft.Owner(pointID: point.id, accountUID: "fixture", sessionEpoch: UUID())
    var guestDraft = PointCommentDraft(owner: guest)
    precondition(!guestDraft.canSubmit)
    guestDraft.text = String(repeating: "a", count: 501)
    precondition(!guestDraft.canSubmit)
    guestDraft.text = "Still here after sign-in"
    guestDraft.bind(to: guest)
    precondition(guestDraft.text == "Still here after sign-in" && guestDraft.canSubmit)
    LaunchOptions.pointDetailFixture = .populated
    account.user = "fixture"
    account.sessionID = UUID()
    await empty.load(point: point, account: account)
    precondition(empty.comments.isEmpty && empty.ownComments.isEmpty && empty.commentError == nil && !empty.loading)
    guestDraft.bind(to: signedIn)
    precondition(guestDraft.text == "Still here after sign-in" && guestDraft.owner == signedIn && guestDraft.canSubmit)
    for next in [
        guest,
        .init(pointID: point.id, accountUID: "another-account", sessionEpoch: signedIn.sessionEpoch),
        .init(pointID: point.id, accountUID: signedIn.accountUID, sessionEpoch: UUID()),
        .init(pointID: "another-marker", accountUID: signedIn.accountUID, sessionEpoch: signedIn.sessionEpoch),
    ] {
        var previous = guestDraft
        previous.bind(to: next)
        precondition(previous.text.isEmpty && previous.owner == next && !previous.canSubmit)
    }
    guestDraft.bind(to: guest)
    guestDraft.text = "Different marker"
    guestDraft.bind(to: .init(pointID: "another-marker", accountUID: signedIn.accountUID, sessionEpoch: signedIn.sessionEpoch))
    precondition(guestDraft.text.isEmpty)
    LaunchOptions.pointDetailEmptyComments = false
    let map = MapState()
    let resources = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    let translations = try Data(contentsOf: resources.appendingPathComponent("Assets/localization.json"))
    struct Localization: Decodable { let catalogs: [String: MapState.Messages] }
    map.messages = try JSONDecoder().decode(Localization.self, from: translations).catalogs["zh-CN"]!
    let serverMessage = "Request failed at the server."
    let conflictKey = "detail.comments.editConflict"
    let sizeKey = "detail.errors.fileTooLarge"
    let conflictCopy = map.messages.ui[conflictKey]!
    let sizeCopy = map.messages.ui[sizeKey]!
    precondition(conflictCopy != conflictKey && sizeCopy != sizeKey)
    let message = map.communityMessage([conflictKey, serverMessage, sizeKey].joined(separator: "\n"))
    precondition(message == [conflictCopy, serverMessage, sizeCopy].joined(separator: "\n"))
    precondition(map.communityMessage(serverMessage) == serverMessage)

    let chinese = await PointArchiveText.load(type: point.type, language: "zh-CN", resources: resources)
    let english = await PointArchiveText.load(type: point.type, language: "en-US", resources: resources)
    let missing = await PointArchiveText.load(type: "missing-archive", language: "en-US", resources: resources)
    precondition(chinese?.isEmpty == false && english?.isEmpty == false && chinese != english && missing == nil)

    let existing = "Original 👩‍🚀 draft suffix" as NSString
    let paste = String(repeating: "x", count: CommentEditLimit.rawLimit)
    for range in [NSRange(location: 0, length: 0), NSRange(location: 3, length: 2)] {
        let insertion = CommentEditLimit.replacement(paste, currentLength: existing.length, range: range)!
        let edited = existing.replacingCharacters(in: range, with: insertion)
        precondition(edited.utf16.count == CommentEditLimit.rawLimit)
        precondition(edited.hasPrefix(existing.substring(to: range.location)) && edited.hasSuffix(existing.substring(from: NSMaxRange(range))))
    }
    let start = NSRange(location: 0, length: 0)
    precondition(CommentEditLimit.replacement("a👩‍🚀", currentLength: CommentEditLimit.rawLimit - 2, range: start) == "a")
    precondition(CommentEditLimit.replacement("👩‍🚀", currentLength: CommentEditLimit.rawLimit - 2, range: start) == nil)
    map.detail = point
    let target = ContentTarget(kind: .comment, id: LaunchOptions.detailCommentID)
    map.navigationTarget = .init(pointID: point.id, content: target)
    let initial = DetailScrollTarget(map: map)!
    var late = initial
    late.readyID = target.id
    precondition(initial.request(ready: late).readyID == target.id)
    map.detailNavigationRevision += 1
    precondition(DetailScrollTarget(map: map)!.request(ready: late).readyID == nil)
    map.navigationTarget = .init(pointID: point.id, content: .init(kind: .image, id: LaunchOptions.detailImageID))
    precondition(DetailScrollTarget(map: map)!.request(ready: late).readyID == nil)
    map.detail = .init(id: "different-point", token: nil, type: point.type)
    precondition(DetailScrollTarget(map: map) == nil)

    let attachment = PointAttachmentOwner(pointID: point.id, sessionID: account.sessionID)
    precondition(attachment.matches(pointID: point.id, sessionID: account.sessionID))
    precondition(!attachment.matches(pointID: map.detail?.id, sessionID: account.sessionID))
    let otherSession = UUID()
    precondition(!attachment.matches(pointID: point.id, sessionID: otherSession))

    var progress = ProgressCount()
    precondition(progress.fraction == 0 && !progress.complete)
    progress.add(collected: true)
    precondition(progress.fraction == 1 && progress.complete)
    progress.add(collected: false)
    precondition(progress.fraction == 0.5 && !progress.complete)

    for source in ["||[hidden](https://example.com)||", "[||hidden||](https://example.com)"] {
        precondition(CommentPresentation.replyPreview(source) == "…")
        let parsed = CommentInline.parse(source)
        let hidden = CommentPresentation.visible(parsed, revealed: [])
        guard hidden.count == 1, case .concealed(0) = hidden[0] else {
            preconditionFailure("Unrevealed data escaped: \(hidden)")
        }
        let shown = CommentPresentation.visible(parsed, revealed: [0])
        precondition(shown.count == 1)
        let label: [CommentInline]
        switch shown[0] {
        case .format("||", let children) where source.hasPrefix("||"):
            guard children.count == 1, case .link("https://example.com", let text) = children[0] else {
                preconditionFailure("Revealed inner link was not restored")
            }
            label = text
        case .link("https://example.com", let children) where source.hasPrefix("["):
            guard children.count == 1, case .format("||", let text) = children[0] else {
                preconditionFailure("Revealed outer link lost its formatted label")
            }
            label = text
        default:
            preconditionFailure("Revealed link or spoiler was not restored")
        }
        let text = label.compactMap { node -> String? in
            if case .text(let text, _) = node { return text }
            return nil
        }.joined()
        precondition(text == "hidden")
    }
    precondition(CommentPresentation.replyPreview("**Route**\n [notes](https://example.com)  ||secret||") == "Route notes …")
    let longExcerpt = String(repeating: "👩‍🚀", count: 81)
    precondition(CommentPresentation.replyPreview(longExcerpt) == String(longExcerpt.prefix(80)) + "…")

    LaunchOptions.pointDetailFixture = .errors
    await state.load(point: point, account: account)
    precondition(state.images.isEmpty && state.mine.isEmpty && state.imageError != nil)
    precondition(!state.comments.isEmpty && state.commentError != nil)
    precondition(ImageVisibilityProbe(state: state).isVisible, "The empty image section hid its error from a guest")
    account.user = nil
    account.sessionID = UUID()
    await state.load(point: point, account: account)
    precondition(state.images.isEmpty && state.imageError != nil && ImageVisibilityProbe(state: state).isVisible)

    LaunchOptions.pointDetailFixture = .conflict
    account.user = "fixture"
    account.sessionID = UUID()
    await state.load(point: point, account: account)
    precondition(state.images.count == 2 && state.mine.contains { $0.status == "pending_audit" })
    let translated = OEMAPI.Comment.find("fixture-translation", in: state.comments)!
    precondition(translated.displayText == "Continue along the ridge.")
    state.toggleTranslation(translated)
    let original = state.translated([translated], language: "en-US")[0]
    precondition(original.displayText == "沿着山脊继续前进。")
    precondition(PointCommentDraft(editing: translated).text == original.displayText)
    precondition(PointCommentDraft(replying: translated).replying?.displayText == translated.displayText)
    let revised = try JSONDecoder().decode(OEMAPI.Comment.self, from: Data(#"{"id":"fixture-translation","snapshotId":"v2","content":"Source","translatedContent":"Latest"}"#.utf8))
    precondition(state.translated([revised], language: "en-US")[0].displayText == "Latest")
    state.toggleTranslation(original)
    precondition(state.translated([translated], language: "en-US")[0].displayText == translated.displayText)
    let comment = state.comments.first!
    var draft = PointCommentDraft(editing: comment)
    draft.text = "Preserved draft"
    precondition(draft.canSubmit)
    let proposed = draft.text
    let originalSnapshot = comment.snapshotId!
    state.perform(point: point, account: account, editing: comment) {
        _ = try await CommunityService.edit(id: comment.id, snapshotID: originalSnapshot, content: proposed)
    }
    await waitForWrite(state)
    precondition(state.operationMessage(in: .comment) == "detail.comments.editConflict" && draft.text == proposed)
    precondition(state.editConflict?.matches(draft.editing) == true && state.editConflict?.accepts(comment) == false)
    let latest = state.editConflict!.latest!
    precondition(latest.snapshotId != originalSnapshot && latest.content != comment.content)
    draft.rebase(onto: latest)
    state.clearEditConflict()
    precondition(draft.canSubmit && draft.text == proposed && draft.editing?.snapshotId == latest.snapshotId)
    let rebasedSnapshot = draft.editing!.snapshotId!
    var didSave = false
    state.perform(point: point, account: account, editing: draft.editing, onSuccess: { didSave = true }) {
        _ = try await CommunityService.edit(id: comment.id, snapshotID: rebasedSnapshot, content: proposed)
    }
    await waitForWrite(state)
    precondition(didSave && state.operationMessage(in: .comment) == nil && state.comments.first?.content == proposed)
    await state.reveal(target, point: point, account: account)
    precondition(state.hasFocus(matching: target))
    let rows = CommentTree.display(Array(state.comments.prefix(1)), collapsed: [])
    precondition(rows.map(\.depth) == [0, 1, 2] && rows[1].comment.isPlaceholder && rows.last?.id == target.id)
    state.perform(point: point, account: account) {
        _ = try await CommunityService.comment(point: point, content: "Offline reply", parentID: target.id)
    }
    await waitForWrite(state)
    precondition(state.ownComments.contains {
        $0.parentId == target.id && $0.content == "Offline reply" && $0.status == "pending_audit"
    })
    precondition(CommentTree.display(state.comments, collapsed: []).allSatisfy { $0.comment.content != "Offline reply" })

    LaunchOptions.pointDetailFixture = .guest
    account.user = nil
    account.sessionID = otherSession
    await state.load(point: point, account: account)
    precondition(state.images.count == 2 && state.comments.count == 3)
    precondition(state.mine.isEmpty && state.ownComments.isEmpty)
    account.user = "fixture"
    account.sessionID = UUID()
    await checkOffPageConflictAndOverlap(point: point, account: account)
    try await checkBayesLinksAndImages(point: point, account: account)
    print("Passed detail targets, Bayes comment context and image contracts, attachment ownership, progress, spoilers, empty comments, guest draft ownership, offline errors, on/off-page 409 rebase, localized feedback, overlapping failures, paste limits, and archive loading")
}
try await runChecks()
`;

const directory = await mkdtemp(path.join(tmpdir(), 'oem-point-detail-'));
try {
  const script = path.join(directory, 'check.swift');
  await writeFile(script, [
    harness,
    `enum LaunchOptions {
      enum PointDetailFixture { case populated, guest, errors, conflict }
      nonisolated(unsafe) static var pointDetailFixture: PointDetailFixture?
      nonisolated(unsafe) static var pointDetailEmptyComments = false
      static let panelLanguage: String? = "en-US"
      ${detailConstants.join('\n')}
    }`,
    models, service, routing.split('extension MapState')[0],
    ...['CommentInline', 'CommentPresentation', 'CommentEditLimit'].map(name => declaration(content, name)),
    ...['CommentTree', 'PointCommentDraft', 'PointAttachmentOwner'].map(name => declaration(views, name)),
    declaration(drawer, 'DetailScrollTarget'), progressCore,
    declaration(panels, 'PointArchiveText'), `extension MapState { ${feedbackMethods.join('\n')} }`,
    `@MainActor private struct ImageVisibilityProbe {
      let state: CommunityState
      let uploadable = false
      let account = AccountState()
      let target: ContentTarget? = nil
      ${imageControlsVisibility}
      var isVisible: Bool { account.user = nil; return hasImageControls }
    }`,
    tests,
  ].join('\n\n'));
  execFileSync('swift', ['-D', 'DEBUG', script, path.join(root, 'OEMiOS/Resources')], { stdio: 'inherit', timeout: 30000 });
} finally { await rm(directory, { recursive: true, force: true }); }

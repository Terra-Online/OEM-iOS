// Exercise production DTOs/service methods with a recording transport. No remote writes.
import { readFile, writeFile, mkdtemp, rm } from 'node:fs/promises';
import { execFileSync } from 'node:child_process';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const models = await readFile(path.join(root, 'OEMiOS/Community/Community.swift'), 'utf8');
const serviceFile = await readFile(path.join(root, 'OEMiOS/Community/CommunityService.swift'), 'utf8');
const service = serviceFile.slice(serviceFile.indexOf('enum CommunityService {'), serviceFile.indexOf('@MainActor @Observable final'));
const fixture = String.raw`
import Foundation
enum Catalog { struct Point { let id: String; let token: String?; let type: String } }
@MainActor final class AccountState {
    var sessionID = UUID()
    func withSession<T>(expected: UUID, operation: () async throws -> T) async throws -> T {
        guard sessionID == expected else { throw CancellationError() }
        return try await operation()
    }
}
enum OEMAPI {
    static func withAnonymous<T>(operation: () async throws -> T) async rethrows -> T { try await operation() }
    struct Empty: Decodable {}
    struct Failure: Error { let message: String }
    static let base = URL(string: "http://localhost:8787")!
    static var lastPath = ""
    static var lastMethod = ""
    static var lastBody: [String: String]?
    static var upload: URLRequest?
    static func request<T: Decodable>(_ path: String, method: String = "GET", body: [String: String]? = nil, query: [URLQueryItem] = []) async throws -> T {
        lastPath = path; lastMethod = method; lastBody = body
        return try JSONDecoder().decode(T.self, from: Data(#"{"submission":{"id":"created","status":"pending_openai","snapshotId":"snapshot"}}"#.utf8))
    }
    static func send<T: Decodable>(_ request: URLRequest) async throws -> T {
        upload = request
        return try JSONDecoder().decode(T.self, from: Data(#"{"submission":{"id":"created","status":"pending_openai","snapshotId":"snapshot"}}"#.utf8))
    }
}
`;
const tests = String.raw`
precondition(CommunityService.translationLanguage("en-US") == "en")
precondition(CommunityService.translationLanguage("zh-HK") == "zh-TW")
precondition(CommunityService.translationLanguage("zh-CN") == "zh-CN")
try await CommunityService.edit(id: "submission", snapshotID: "observed", content: "**updated**")
precondition(OEMAPI.lastPath == "uploads/v1/comments/submission/edit")
precondition(OEMAPI.lastBody == ["parentSnapshotId":"observed", "content":"**updated**"])
try await CommunityService.action(kind: "comments", id: "submission", action: "flag")
precondition(OEMAPI.lastPath == "uploads/v1/comments/submission/flag" && OEMAPI.lastBody == nil)
try await CommunityService.action(kind: "images", id: "picture", action: "unvote")
precondition(OEMAPI.lastPath == "uploads/v1/images/picture/unvote" && OEMAPI.lastMethod == "POST")
try await CommunityService.action(kind: "comments", id: "submission", action: "delete")
precondition(OEMAPI.lastPath == "uploads/v1/comments/submission" && OEMAPI.lastMethod == "DELETE")
let point = Catalog.Point(id: "2100420143", token: "share-token", type: "crate_i")
try await CommunityService.comment(point: point, content: "reply", parentID: "parent")
precondition(OEMAPI.lastBody?["parentId"] == "parent" && OEMAPI.lastBody?["poiHash"] == "share-token")

let original = Data([0, 255, 66])
try await CommunityService.upload(point: point, data: original, mime: "image/heic", filename: "original.heic")
let upload = OEMAPI.upload!
let body = upload.httpBody!
let multipart = String(decoding: body, as: UTF8.self)
precondition(upload.httpMethod == "POST" && upload.url?.path == "/uploads/v1/images")
precondition(upload.value(forHTTPHeaderField: "Content-Type")!.hasPrefix("multipart/form-data; boundary=OEM-"))
precondition(multipart.contains("Content-Type: image/heic") && body.range(of: original) != nil)
precondition(multipart.contains("name=\"markerId\"") && multipart.contains("share-token"))
precondition(!multipart.contains("name=\"content\""), "The point uploader must send the same multipart fields as Atlos")
do {
    try await CommunityService.upload(point: point, data: Data(repeating: 0, count: CommunityService.maximumUploadBytes + 1), mime: "image/png", filename: "large.png")
    preconditionFailure("Oversized image accepted")
} catch is OEMAPI.Failure {}
do {
    try await CommunityService.upload(point: point, data: Data([1]), mime: "text/html", filename: "page.html")
    preconditionFailure("Non-image MIME accepted")
} catch is OEMAPI.Failure {}

let sections = try JSONDecoder().decode(OEMAPI.ImageSections.self, from: Data(#"{"images":{"items":[{"id":"new","url":"https://example.com/new"}],"partial":true,"failedMarkerIds":["marker"]},"mine":{"error":{"code":"FAILED","status":503,"message":"Try later"}}}"#.utf8))
let old = try JSONDecoder().decode([OEMAPI.PointImage].self, from: Data(#"[{"id":"old","url":"https://example.com/old"}]"#.utf8))
if case .data(let partial) = sections.images {
    let retained = CommunityService.merge(old, partial.items!, partial: partial.partial == true)
    precondition(retained.map(\.id) == ["old", "new"], "Partial success discarded previous content")
    precondition(CommunityService.merge(old, partial.items!, partial: false).map(\.id) == ["new"])
} else { preconditionFailure("Successful public section discarded because mine failed") }
if case .failure(let failure) = sections.mine { precondition(failure.status == 503) }
else { preconditionFailure("Section failure not preserved") }
print("Passed snapshot/submission contracts, multipart HEIC and size/MIME limits, partial/207 section preservation")
`;
const directory = await mkdtemp(path.join(tmpdir(), 'oem-community-contracts-'));
try {
  const script = path.join(directory, 'check.swift');
  await writeFile(script, fixture + models + service + tests);
  execFileSync('swift', [script], { stdio: 'inherit' });
} finally { await rm(directory, { recursive: true, force: true }); }

// Runs the real observable state against a controllable transport. Exercises
// cancellation/owner transitions and partial failures without mutating local data.
import { readFile, writeFile, mkdtemp, rm } from 'node:fs/promises';
import { execFileSync } from 'node:child_process';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const models = await readFile(path.join(root, 'OEMiOS/Community/Community.swift'), 'utf8');
const service = await readFile(path.join(root, 'OEMiOS/Community/CommunityService.swift'), 'utf8');
const routing = (await readFile(path.join(root, 'OEMiOS/App/Routing.swift'), 'utf8')).split('extension MapState')[0];
const transport = String.raw`
import Foundation
enum Catalog { struct Point { let id: String; let token: String?; let type: String } }
@MainActor final class AccountState {
    struct User { let uid: String }
    var sessionID = UUID()
    var user: User? = User(uid: "one")
    func withSession<T>(expected: UUID, operation: () async throws -> T) async throws -> T {
        guard sessionID == expected, user != nil else { throw CancellationError() }
        return try await Access.$owner.withValue(expected, operation: operation)
    }
}
enum Access { @TaskLocal static var owner: UUID? }
enum OEMAPI {
    @TaskLocal static var anonymous = false
    static func withAnonymous<T>(operation: () async throws -> T) async rethrows -> T { try await $anonymous.withValue(true, operation: operation) }
    struct Empty: Decodable {}
    struct Failure: Decodable, Error { let message: String }
    static let base = URL(string:"http://localhost:8787")!
    @MainActor static func request<T: Decodable>(_ path: String, method: String = "GET", body: [String:String]? = nil, query: [URLQueryItem] = []) async throws -> T {
        if anonymous {
            precondition(query.contains { $0.name == "publicOnly" && $0.value == "1" }, "Anonymous list omitted publicOnly")
            Network.anonymousReads += 1
        } else {
            precondition(Access.owner != nil, "Authenticated read escaped withSession")
            Network.authenticatedReads += 1
        }
        let data = try await Network.response(path, query: query)
        return try JSONDecoder().decode(T.self, from: data)
    }
    @MainActor static func send<T: Decodable>(_ request: URLRequest) async throws -> T { try JSONDecoder().decode(T.self, from: Data(#"{"submission":{"id":"created","status":"pending_openai","snapshotId":"snapshot"}}"#.utf8)) }
    @MainActor static func post<T: Decodable, Payload: Encodable>(_ path: String, payload: Payload) async throws -> T { try await request(path) }
}
@MainActor enum Network {
    static var anonymousReads = 0
    static var authenticatedReads = 0
    static var heldMarker: String?
    static var suffix = "first"
    static var partial = false
    static var commentsFail = false
    static var pending: [(Data, CheckedContinuation<Data, Error>)] = []
    static var waiters: [CheckedContinuation<Void, Never>] = []
    static func response(_ path: String, query: [URLQueryItem]) async throws -> Data {
        let marker = query.first { $0.name == "markerId" }?.value ?? ""
        let result: [String: Any]
        if path == "uploads/v1/images" {
            let item = ["id":"image-" + marker + "-" + suffix, "url":"https://example.com/picture"]
            if query.contains(where: { $0.name == "publicOnly" && $0.value == "1" }) { result = ["items":[item], "partial":partial] }
            else { result = ["images":["items":[item], "partial":partial], "mine": partial ? ["error":["code":"READ_FAILED", "status":503, "message":"Mine failed"]] : ["items":[]]] }
        } else { result = ["items":[]] }
        let data = try JSONSerialization.data(withJSONObject: result)
        if marker == heldMarker {
            return try await withCheckedThrowingContinuation { continuation in
                pending.append((data, continuation))
                if pending.count >= 2 { waiters.forEach { $0.resume() }; waiters = [] }
            }
        }
        if commentsFail && path == "uploads/v1/comments" { throw URLError(.cannotConnectToHost) }
        return data
    }
    static func waitUntilReadsArePending() async {
        if pending.count >= 2 { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    static func release(cancelled: Bool = false) {
        let requests = pending; pending = []
        for (data, continuation) in requests {
            if cancelled { continuation.resume(throwing: URLError(.cancelled)) }
            else { continuation.resume(returning: data) }
        }
    }
}
`;
const tests = String.raw`
@MainActor func run() async {
    let account = AccountState()
    let state = CommunityState()
    let a = Catalog.Point(id:"A",token:"a",type:"crate_i")
    let b = Catalog.Point(id:"B",token:"b",type:"crate_i")

    Network.heldMarker = "A"
    let oldA = Task { await state.load(point:a, account:account) }
    await Network.waitUntilReadsArePending()
    await state.load(point:b, account:account)
    Network.release()
    await oldA.value
    precondition(state.images.map(\.id) == ["image-B-first"], "Late A replaced B")
    precondition(!state.loading && state.imageError == nil && state.commentError == nil)

    Network.partial = true; Network.suffix = "partial"
    await state.load(point:b, account:account)
    precondition(Set(state.images.map(\.id)) == Set(["image-B-first", "image-B-partial"]))
    precondition(state.imageError?.contains("Mine failed") == true && state.commentError == nil)

    Network.partial = false; Network.suffix = "fresh"; Network.commentsFail = true
    await state.load(point:b, account:account)
    precondition(state.images.map(\.id) == ["image-B-fresh"] && state.commentError != nil, "Comments failure erased successful images")
    Network.commentsFail = false

    // Same marker, different session: old cancellation cannot set the new session error.
    let oldSession = Task { await state.load(point:a, account:account) }
    await Network.waitUntilReadsArePending()
    account.sessionID = UUID(); account.user = AccountState.User(uid:"two")
    precondition(!state.isBound(to:a, account:account), "Old private content remained visible to new account")
    Network.heldMarker = nil; Network.suffix = "new-session"
    await state.load(point:a, account:account)
    Network.release(cancelled:true)
    await oldSession.value
    precondition(state.images.map(\.id) == ["image-A-new-session"])
    precondition(state.imageError == nil && state.commentError == nil && !state.loading)
    let oldIdentity = account.sessionID
    account.sessionID = UUID(); account.user = nil
    await state.load(point:b, account:account)
    precondition(Network.anonymousReads == 2 && Network.authenticatedReads > 0)
    precondition(state.images.map(\.id) == ["image-B-new-session"])
    do {
        try await account.withSession(expected: oldIdentity) { preconditionFailure("Old identity entered operation") }
    } catch is CancellationError {} catch { preconditionFailure("Unexpected identity error") }
    state.cancel()
    print("Passed late-point responses, partial section preservation, independent errors and account-switch cancellation")
}
await run()
`;
const directory = await mkdtemp(path.join(tmpdir(), 'oem-community-state-'));
try {
  const script = path.join(directory, 'check.swift');
  await writeFile(script, transport + models + routing + service + tests);
  execFileSync('swift', [script], { stdio: 'inherit', timeout: 30000 });
} finally { await rm(directory, { recursive: true, force: true }); }

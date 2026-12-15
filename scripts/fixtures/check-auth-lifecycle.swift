import AuthenticationServices
import Foundation

struct UIWindow {}
struct WebAuthentication {
    enum Failure: Error { case cancelled }
    func signIn(provider: String) async throws { fatalError() }
}
struct AppleAuthentication {
    enum Failure: Error { case cancelled }
    static func credentialState(_ id: String) async -> ASAuthorizationAppleIDProvider.CredentialState? { fatalError() }
    func signIn(in window: UIWindow) async throws -> String { fatalError() }
}
enum LaunchOptions {
    enum AuthPreview { case welcome, sheet, password, register, forgot, reset, profile }
    static let authPreview: AuthPreview? = nil
    static let authLast: AuthMethod? = nil
    static let authEmail = "a@example.test"
    static let pointDetailFixture: Never? = nil
}

@main @MainActor struct Lifecycle {
    static let jar = SessionStore(origin: OEMAPI.base, persistent: false)
    static let url = OEMAPI.base.appendingPathComponent("auth/v1/session")
    static var calls = 0
    static var status = 200
    static var uid = "a"
    static var hold: (() async -> Void)?

    static func reply<T: Decodable>(_ path: String) async throws -> T {
        precondition(OEMAPI.authenticationSession === jar && OEMAPI.identityEpoch != nil)
        if path == "auth/v1/sign-out" { return try JSONDecoder().decode(T.self, from: Data("{}".utf8)) }
        precondition(path == "auth/v1/session")
        let cookie = try await jar.credentials(for: url, expected: OEMAPI.identityEpoch)
        precondition(cookie.header == "fixture=synthetic", "Anonymous session request")
        calls += 1
        let result = status
        let body = #"{"user":{"uid":"\#(uid)","nickname":"check-\#(calls)"}}"#
        await hold?()
        if result == 0 { throw URLError(.notConnectedToInternet) }
        guard result == 200 else { throw OEMAPI.Failure(message: "fixture", status: result) }
        return try JSONDecoder().decode(T.self, from: Data(body.utf8))
    }

    static func seed() async throws {
        let cookie = try await jar.credentials(for: url, expected: nil)
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Set-Cookie": "fixture=synthetic; Path=/"])!
        try await jar.receive(response, generation: cookie.generation, epoch: cookie.epoch)
    }

    static func main() async throws {
        let account = AccountState(sessionStore: jar, lastMethodStore: .init(fixture: nil))
        let flow = AuthFlowCoordinator(account: account)
        await account.refresh()
        await account.resumeSession()
        precondition(!account.monitorsSession && calls == 0)
        try await seed()
        status = 0
        await account.refresh()
        flow.completeRestore()
        precondition(account.user == nil && account.monitorsSession && calls == 1)
        status = 200
        async let first: Void = account.resumeSession()
        async let second: Void = account.resumeSession()
        _ = await (first, second)
        let owner = account.sessionID
        flow.accountSessionDidChange()
        precondition(account.user?.uid == "a" && flow.activePresentation == nil && calls == 2)
        print("PASS: no anonymous checks, offline restoration and concurrent foreground recovery")

        do {
            try await account.withSession(expected: owner) {
                throw OEMAPI.Failure(message: "Business authorization denied", status: 401)
            }
        } catch let failure as OEMAPI.Failure { precondition(failure.status == 401) }
        precondition(account.sessionID == owner && account.user?.uid == "a" && calls == 2)
        let now = ContinuousClock.now
        await account.revalidateSession(now: now.advanced(by: .seconds(86000)))
        precondition(calls == 2)
        let due = now.advanced(by: .seconds(86400))
        await account.revalidateSession(now: due)
        precondition(calls == 3 && account.user?.nickname == "check-3" && account.sessionID == owner)
        for (i, code) in [0, 503, 403].enumerated() {
            let instant = due.advanced(by: .seconds(60 * (i + 1)))
            status = code
            await account.revalidateSession(unauthorized: owner, now: instant)
            await account.revalidateSession(unauthorized: owner, now: instant.advanced(by: .seconds(59)))
            precondition(calls == i + 4 && account.sessionID == owner && account.user?.uid == "a")
        }
        print("PASS: daily refresh, one-minute throttle, transport errors, 503 and 403 preserve identity")

        let (entered, signal) = AsyncStream<Void>.makeStream()
        let (replies, release) = AsyncStream<Void>.makeStream()
        status = 401
        hold = { signal.yield(); for await _ in replies { break } }
        let delayed = Task { await account.revalidateSession(now: due.advanced(by: .seconds(240))) }
        for await _ in entered { break }
        hold = nil
        await account.logout()
        try await seed()
        uid = "b"
        status = 200
        await account.refresh()
        release.yield()
        await delayed.value
        await account.revalidateSession(unauthorized: owner)
        precondition(account.user?.uid == "b" && calls == 8)
        status = 401
        await account.revalidateSession(unauthorized: account.sessionID)
        flow.accountSessionDidChange()
        await account.resumeSession()
        let remaining = try await jar.restore()
        precondition(account.user == nil && remaining == nil && !account.monitorsSession && calls == 9)
        precondition(flow.activePresentation == nil)
        print("PASS: delayed 401 and stale challenge ignored, confirmed expiry clears cookies without prompting")

        try await seed()
        await account.refresh()
        await account.resumeSession()
        let expired = try await jar.restore()
        precondition(expired == nil && !account.monitorsSession && calls == 10)
        print("PASS: an expired cold-start cookie does not keep restoration alive")
    }
}

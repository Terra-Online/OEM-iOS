import AuthenticationServices
import Foundation
import os
import Security

// Use default launch values without linking the app's map and panel fixtures.
enum LaunchOptions {
    enum AuthPreview { case welcome, sheet, password, register, forgot, reset, profile }

    static let authPreview: AuthPreview? = nil
    static let authLast: AuthMethod? = nil
    static let authEmail = "navigator@example.test"
    static let pointDetailFixture: Never? = nil
}

private final class TestKeychainItem: AuthCredentialItem {
    private struct State {
        var locked = false
        var data: Data?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    func setLocked(_ locked: Bool) { state.withLock { $0.locked = locked } }

    private func withUnlockedItem<T: Sendable>(_ action: @Sendable (inout State) -> T) throws -> T {
        try state.withLock {
            guard !$0.locked else { throw SessionStore.StoreError(status: errSecInteractionNotAllowed) }
            return action(&$0)
        }
    }

    func load() throws -> Data? { try withUnlockedItem { $0.data } }
    func save(_ data: Data) throws { try withUnlockedItem { $0.data = data } }
    func clear() throws { try withUnlockedItem { $0.data = nil } }
}

@main @MainActor struct AuthContracts {
    private struct Status: Decodable { let holding: Bool; let unexpected: Int }
    @MainActor private final class AppleState {
        var credential: ASAuthorizationAppleIDProvider.CredentialState?
    }

    private static func status() async throws -> Status {
        try await OEMAPI.withAnonymous { try await OEMAPI.request("fixture/status") }
    }

    private static func waitFor(_ condition: () async throws -> Bool) async throws {
        for _ in 0..<100 {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        preconditionFailure("Expected auth transition timed out")
    }

    static func main() async throws {
        precondition(AuthFlowCoordinator().account === AuthFlowCoordinator().account)
        try await verifyBackendErrors()
        try await verifyEpoch()
        try await verifyPersistence()
        try await verifyCommitOrder()
        try await verifyAppleRestore()
        try await verifyRevocationAndRecovery()
    }

    private static func verifyBackendErrors() async throws {
        do {
            let _: OEMAPI.Empty = try await OEMAPI.withAnonymous {
                try await OEMAPI.request("fixture/position", expectedUid: "test-owner")
            }
            preconditionFailure("The position response should be an application error")
        } catch let failure as OEMAPI.Failure {
            precondition(failure.status == 401 && failure.code == "ENDFIELD_POSITION_UNAVAILABLE")
            precondition(failure.details?.upstreamCode == 1006)
        }
        for (details, expected) in [(#"{"upstreamCode":1006}"#, 1006), (#"{"upstreamCode":"1006"}"#, 1006),
                                    (#"{"upstreamCode":false}"#, nil), ("[]", nil), ("null", nil)] {
            let json = #"{"message":"socket","code":"ENDFIELD_POSITION_UNAVAILABLE","details":\#(details)}"#
            let failure = try JSONDecoder().decode(OEMAPI.Failure.self, from: Data(json.utf8))
            precondition(failure.code == "ENDFIELD_POSITION_UNAVAILABLE" && failure.details?.upstreamCode == expected)
        }
        print("PASS: binding owner header and HTTP/WebSocket error details")
    }

    private static func verifyEpoch() async throws {
        let jar = SessionStore(origin: OEMAPI.base, persistent: false)
        let account = AccountState(sessionStore: jar, lastMethodStore: LastAuthMethodStore(fixture: nil))
        let first = AuthFlowCoordinator(account: account)
        let second = AuthFlowCoordinator(account: account)
        first.completeRestore()
        second.completeRestore()
        first.openForLocator()
        precondition(second.activePresentation == nil && second.pendingIntent == nil)

        let signedIn = await first.account.login(email: "a@example.test", password: "Password123", locale: "en-US")
        precondition(signedIn && second.account.user?.uid == "a")
        let owner = first.account.sessionID
        let epoch = first.account.sessionEpoch
        let (entered, signal) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let delayed = Task {
            try await first.account.withSession(expected: owner) {
                signal.yield()
                for await _ in released { break }
                let _: OEMAPI.Empty = try await OEMAPI.request("fixture/unexpected")
            }
        }
        for await _ in entered { break }
        let inFlight = Task {
            try await first.account.withSession(expected: owner) {
                let _: OEMAPI.Empty = try await OEMAPI.request("fixture/hold")
            }
        }
        try await waitFor { try await status().holding }
        let start = ContinuousClock.now
        await second.account.logout()
        do {
            try await inFlight.value
            preconditionFailure("Endpoint from the old session completed after logout")
        } catch is CancellationError {
        } catch let error as URLError where error.code == .cancelled {
        }
        precondition(start.duration(to: .now) < .seconds(5), "Logout left the old network request running")
        precondition(first.account.user == nil && first.account.sessionID != owner)

        let replaced = await second.account.login(email: "b@example.test", password: "Password123", locale: "en-US")
        precondition(replaced && first.account.user?.uid == "b" && first.account.sessionEpoch != epoch)
        release.yield()
        do {
            try await delayed.value
            preconditionFailure("Old task borrowed the replacement credentials")
        } catch is CancellationError {}
        let observed = try await status()
        precondition(observed.unexpected == 0)
        let previous = second.account.sessionID
        let saved = await second.account.saveProfile(nickname: "TakenName", avatar: nil)
        precondition(!saved && second.account.sessionID == previous && second.account.error == "app.profile.nicknameTaken")
        print("PASS: shared account, scene isolation, cancellation of in-flight requests, stale epoch, nickname conflict")
    }

    private static func verifyPersistence() async throws {
        let origin = OEMAPI.base
        let keychain = TestKeychainItem()
        let jar = SessionStore(origin: origin, keychainItem: keychain)
        let staging = SessionStore(origin: origin, persistent: false, keychainItem: keychain)
        let url = origin.appendingPathComponent("auth/v1/session")
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Set-Cookie": "fixture=a; Path=/"])!
        let credentials = try await staging.credentials(for: url, expected: nil)
        try await staging.receive(response, generation: credentials.generation, epoch: credentials.epoch)
        let initialEpoch = await jar.epoch()
        let epoch = try await jar.commit(staging, confirmed: credentials.epoch, expected: initialEpoch, signIn: .other)
        try await staging.clear(expected: credentials.epoch)
        let restored = try await SessionStore(origin: origin, keychainItem: keychain).restore()
        precondition(restored != nil, "Clearing staging removed real cookies")
        do {
            _ = try await jar.commit(staging, confirmed: credentials.epoch, expected: epoch, signIn: .other)
            preconditionFailure("A cleared staging epoch still committed")
        } catch is CancellationError {}

        let key = "com.terraonline.oemios.session." + origin.absoluteString + ".pendingClear"
        let account = AccountState(sessionStore: jar, lastMethodStore: LastAuthMethodStore(fixture: nil))
        await account.refresh()
        let owner = account.sessionID
        precondition(account.user?.uid == "a")
        keychain.setLocked(true)
        await account.logout()
        precondition(account.user == nil && account.sessionEpoch == nil && account.sessionID != owner)
        let cleared = try await jar.credentials(for: url, expected: nil)
        precondition(cleared.header == nil && UserDefaults.standard.bool(forKey: key))

        let relaunched = SessionStore(origin: origin, keychainItem: keychain)
        do {
            _ = try await relaunched.restore()
            preconditionFailure("Restore skipped the pending deletion retry")
        } catch let error as SessionStore.StoreError {
            precondition(error.status == errSecInteractionNotAllowed)
        }
        let unavailable = try await relaunched.credentials(for: url, expected: nil)
        precondition(unavailable.header == nil && UserDefaults.standard.bool(forKey: key))
        keychain.setLocked(false)
        let suppressed = try await relaunched.restore()
        precondition(suppressed == nil && !UserDefaults.standard.bool(forKey: key))
        let remaining = try await SessionStore(origin: origin, keychainItem: keychain).restore()
        precondition(remaining == nil, "The pending clear did not remove the old Keychain item")
        try keychain.save(Data(#"[{"name":"fixture","value":"a","path":"/","secure":false}]"#.utf8))
        let legacy = try await SessionStore(origin: origin, keychainItem: keychain).restore()
        precondition(legacy != nil && legacy?.signIn == nil, "Existing cookie records must still restore")
        print("PASS: staged cookie isolation, commit epoch, locked logout, pending clear retry, existing cookie migration")
    }

    private static func verifyCommitOrder() async throws {
        let locked = TestKeychainItem()
        locked.setLocked(true)
        let hints = LastAuthMethodStore(fixture: nil)
        let failedCommit = AccountState(sessionStore: SessionStore(origin: OEMAPI.base, keychainItem: locked),
                                        lastMethodStore: hints)
        let failed = await failedCommit.login(email: "a@example.test", password: "Password123", locale: "en-US")
        let prematureHint = try await hints.load()
        precondition(!failed && failedCommit.user == nil && prematureHint == nil)

        let failedHint = AccountState(sessionStore: SessionStore(origin: OEMAPI.base, persistent: false),
                                      lastMethodStore: LastAuthMethodStore(keychainItem: locked))
        let signedIn = await failedHint.login(email: "a@example.test", password: "Password123", locale: "en-US")
        precondition(signedIn && failedHint.user?.uid == "a" && failedHint.sessionEpoch != nil)
        print("PASS: cookies commit before the hint, hint failure preserves confirmed login")
    }

    private static func verifyAppleRestore() async throws {
        let keychain = TestKeychainItem()
        let origin = OEMAPI.base
        let jar = SessionStore(origin: origin, keychainItem: keychain)
        try keychain.save(Data(#"[{"name":"fixture","value":"a","path":"/","secure":false}]"#.utf8))
        let legacy = try await jar.restore()
        precondition(legacy != nil)
        let store = LastAuthMethodStore(fixture: appleRecord)
        let account = AccountState(sessionStore: jar, lastMethodStore: store, appleCredentialState: { _ in .notFound })
        await account.refresh()
        let revocation = try await store.load()
        let session = try await jar.restore()
        precondition(account.user == nil && account.lastMethod == nil && revocation == nil && session == nil)
        print("PASS: initial restore invalidates a session tied to an unavailable Apple credential")
    }

    private static var appleRecord: LastAuthMethodStore.Record {
        LastAuthMethodStore.Record(
            method: LastAuthMethod(method: .apple, email: "a@example.test", nickname: nil,
                                   appleUserID: "apple-fixture", updatedAt: .distantPast),
            accountUID: "a"
        )
    }

    private static func verifyRevocationAndRecovery() async throws {
        let record = appleRecord
        let appleState = AppleState()
        let remembered = LastAuthMethodStore(fixture: record)
        let account = AccountState(sessionStore: SessionStore(origin: OEMAPI.base, persistent: false),
                                   lastMethodStore: remembered, appleCredentialState: { _ in appleState.credential })
        await account.refresh()
        precondition(account.lastMethod == record.method, "A transient Apple lookup removed the hint")

        let flow = AuthFlowCoordinator(account: account)
        flow.completeRestore()
        flow.openForLocator()
        flow.openChild()
        appleState.credential = .revoked
        await flow.handleAppleCredentialRevocation()
        precondition(flow.activePresentation == .returningWelcome && flow.presentedChildSheet == .entry)
        flow.dismissChild()
        precondition(flow.activePresentation == .authSheet(step: .entry) && flow.pendingIntent == .locator)
        let removed = try await remembered.load()
        precondition(removed == nil)

        var modal = RootModalState()
        modal.synchronize(with: .authSheet(flow.presentationToken))
        let previous = modal.active!
        precondition(modal.beginDismissal(previous))
        flow.openReset(token: "fixture")
        let reset = RootModal.Request.authSheet(flow.presentationToken)
        modal.synchronize(with: reset)
        precondition(modal.active == nil && modal.dismissing == previous)
        precondition(modal.finishDismissal(previous))
        modal.synchronize(with: reset)
        precondition(modal.active?.request == reset && modal.active?.id != previous.id)
        precondition(!modal.beginDismissal(previous) && !modal.finishDismissal(previous))

        try await waitFor { flow.activePresentation == .authSheet(step: .resetPassword(token: "fixture", email: "a@example.test")) }
        flow.resetPassword(token: "fixture", email: "a@example.test", password: "Password123", repeated: "Password123")
        try await waitFor { flow.activePresentation == .authSheet(step: .password(email: "a@example.test")) }
        precondition(flow.pendingIntent == .locator)
        flow.signIn(email: "a@example.test", password: "Password123", locale: "en-US")
        try await waitFor { flow.locatorRequest != nil }
        print("PASS: transient and revoked Apple hint, child dismissal, reset during dismissal, Locator recovery")
    }
}

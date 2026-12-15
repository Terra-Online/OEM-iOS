import AuthenticationServices
import Foundation
import Observation
import os
import UIKit

@MainActor @Observable final class AccountState {
    static let shared = AccountState()

    private(set) var user: OEMAPI.User?
    private(set) var sessionID = UUID()
    private(set) var sessionEpoch: UUID?
    private(set) var busy = false
    private(set) var error: String?
    var lastMethod: LastAuthMethod? { remembered?.method }

    private let authentication = WebAuthentication()
    private let apple = AppleAuthentication()
    private let sessionStore: SessionStore
    private let lastMethodStore: LastAuthMethodStore
    private let appleCredentialState: @MainActor (String) async -> ASAuthorizationAppleIDProvider.CredentialState?
    private let logger = Logger(subsystem: "com.terraonline.oemios", category: "Account")
    private var remembered: LastAuthMethodStore.Record?
    private var sessionAppleID: String?
    @ObservationIgnored private var sessionCheck: Task<Void, Never>?
    @ObservationIgnored private var verifiedAt: ContinuousClock.Instant?
    @ObservationIgnored private var retryAfter: ContinuousClock.Instant?
    private var pendingRestore = false
    var monitorsSession: Bool { pendingRestore || sessionEpoch != nil }
    #if DEBUG
    private var fixtureProfile = false
    #endif

    init(sessionStore: SessionStore = .shared, lastMethodStore: LastAuthMethodStore = .init(origin: OEMAPI.base),
         appleCredentialState: @escaping @MainActor (String) async -> ASAuthorizationAppleIDProvider.CredentialState? = AppleAuthentication.credentialState) {
        self.sessionStore = sessionStore
        self.lastMethodStore = lastMethodStore
        self.appleCredentialState = appleCredentialState
    }

    private func begin() -> UUID {
        // An interactive operation owns the next account update, even if it
        // finishes without changing the session ID (e.g. a nickname edit).
        sessionCheck?.cancel()
        sessionCheck = nil
        busy = true
        error = nil
        return sessionID
    }

    private func check(_ owner: UUID) throws {
        guard sessionID == owner else { throw CancellationError() }
        try Task.checkCancellation()
    }

    private func report(_ failure: Error, for owner: UUID) {
        guard sessionID == owner, !Task.isCancelled, !(failure is CancellationError),
              (failure as? URLError)?.code != .cancelled,
              (failure as? WebAuthentication.Failure) != .cancelled,
              (failure as? AppleAuthentication.Failure) != .cancelled else { return }
        error = Self.message(for: failure)
    }

    private func confirmedSession(in store: SessionStore, epoch: UUID) async throws -> OEMAPI.User {
        for _ in 0..<3 {
            let response: OEMAPI.Session = try await OEMAPI.request("auth/v1/session")
            if !response.requiresCookieConfirmation, let user = response.user {
                let url = OEMAPI.base.appendingPathComponent("auth/v1/session")
                if try await store.credentials(for: url, expected: epoch).header != nil { return user }
                break
            }
        }
        throw OEMAPI.Failure(message: "app.auth.unconfirmed")
    }

    func refresh() async {
        guard user == nil else { return }
        if pendingRestore { await revalidateSession(); return }
        await checkSession(at: .now)
    }

    // The first satisfied path after foregrounding also counts as a resume.
    // Keep a recovery event that arrives during the one-minute retry window.
    func resumeSession() async {
        if let sessionCheck { await sessionCheck.value; return }
        let owner = sessionID
        if verifiedAt == nil, let retryAfter, retryAfter > .now {
            do { try await ContinuousClock().sleep(until: retryAfter) } catch { return }
        }
        guard owner == sessionID, !Task.isCancelled else { return }
        await revalidateSession()
    }

    func revalidateSession(unauthorized expected: UUID? = nil, now: ContinuousClock.Instant = .now) async {
        guard monitorsSession, !Task.isCancelled else { return }
        if let expected {
            guard expected == sessionID, sessionEpoch != nil else { return }
            verifiedAt = nil
        }
        if let verifiedAt, now < verifiedAt.advanced(by: .seconds(24 * 60 * 60)) { return }
        if let sessionCheck { await sessionCheck.value; return }
        if let retryAfter, now < retryAfter { return }
        await checkSession(at: now)
    }

    private func checkSession(at now: ContinuousClock.Instant) async {
        guard !busy, !Task.isCancelled else { return }
        if let sessionCheck { await sessionCheck.value; return }
        let owner = sessionID
        let task = Task {
            defer { if !Task.isCancelled { sessionCheck = nil } }
            guard !Task.isCancelled, owner == sessionID else { return }
            if monitorsSession { retryAfter = now.advanced(by: .seconds(60)) }
            guard let epoch = sessionEpoch else { await restoreSession(); return }
            verifiedAt = nil
            do {
                let value = try await withSession(expected: owner) {
                    try await confirmedSession(in: sessionStore, epoch: epoch)
                }
                guard !Task.isCancelled, owner == sessionID, user?.uid == value.uid else { return }
                setSession(value, epoch: epoch, appleID: sessionAppleID)
                verifiedAt = now
            } catch {
                // Only /session can confirm expiration. A notification 403,
                // transport error or malformed reply must preserve the user.
                guard !Task.isCancelled, owner == sessionID, sessionEpoch == epoch,
                      (error as? OEMAPI.Failure)?.status == 401 else { return }
                await clearSession(expected: epoch)
            }
        }
        sessionCheck = task
        await task.value
    }

    private func restoreSession() async {
        guard !busy, user == nil else { return }
        let owner = sessionID
        let previous = remembered
        var record = previous
        do {
            record = try await lastMethodStore.load()
        } catch {
            logger.error("Could not read the remembered sign-in method.")
        }
        guard !Task.isCancelled, owner == sessionID, !busy, remembered == previous else { return }

        var candidate: SessionStore.RestoredSession?
        var confirmed: OEMAPI.User?
        var expired = false
        do {
            candidate = try await sessionStore.restore()
            if let session = candidate {
                confirmed = try await OEMAPI.withIdentity(session.epoch, in: sessionStore) {
                    try await confirmedSession(in: sessionStore, epoch: session.epoch)
                }
            }
        } catch {
            guard !Task.isCancelled, owner == sessionID else { return }
            expired = (error as? OEMAPI.Failure)?.status == 401
            // A cold offline launch can retry as soon as a path appears. An
            // already-online server failure must not immediately hit it again.
            if candidate != nil, retryAfter == nil, (error as? URLError)?.code != .notConnectedToInternet {
                retryAfter = .now.advanced(by: .seconds(60))
            }
            logger.debug("Session restoration did not complete.")
        }

        let appleID = confirmed.flatMap { value in
            if let signIn = candidate?.signIn { return signIn.appleUserID }
            // Cookies written before sign-in provenance was stored use the matching hint.
            return record?.accountUID == value.uid ? record?.appleUserID : nil
        }
        let revoked = await revokedAppleIDs(record?.appleUserID, appleID)
        if let candidate {
            guard (try? await sessionStore.checkEpoch(candidate.epoch)) != nil else { return }
        }
        guard !Task.isCancelled, owner == sessionID, !busy, remembered == previous else { return }
        let shouldRemoveHint = record?.appleUserID.map(revoked.contains) ?? false
        remembered = shouldRemoveHint ? nil : record
        pendingRestore = candidate != nil && confirmed == nil && !expired
        if let candidate {
            if expired || appleID.map(revoked.contains) == true {
                await clearSession(expected: candidate.epoch)
            } else if let confirmed {
                setSession(confirmed, epoch: candidate.epoch, appleID: appleID)
            }
        }
        if shouldRemoveHint, let record { await deleteRememberedMethod(record) }
    }

    func login(email: String, password: String, locale: String) async -> Bool {
        let email = AuthInput.normalizedEmail(email)
        return await signIn(method: .email, submittedEmail: email) {
            let _: OEMAPI.Empty = try await OEMAPI.post("auth/v1/sign-in/email", payload: [
                "email": email, "password": password, "locale": locale
            ])
            return nil
        }
    }

    func register(email: String, password: String, otp: String, locale: String) async -> Bool {
        let email = AuthInput.normalizedEmail(email)
        let local = email.split(separator: "@").first.map(String.init) ?? ""
        let nickname = local.replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "", options: .regularExpression)
        let name = nickname.count >= 2 ? String(nickname.prefix(26)) : "Traveler"
        return await signIn(method: .email, submittedEmail: email) {
            let _: OEMAPI.Empty = try await OEMAPI.post("auth/v1/register", payload: [
                "email": email, "password": password, "otp": otp, "name": name, "locale": locale
            ])
            return nil
        }
    }

    func login(provider: AuthMethod) async -> Bool {
        guard [.google, .discord, .github].contains(provider) else { return false }
        return await signIn(method: provider) {
            try await authentication.signIn(provider: provider.rawValue)
            return nil
        }
    }

    func loginWithApple(in window: UIWindow) async -> Bool {
        await signIn(method: .apple) {
            try await apple.signIn(in: window)
        }
    }

    private func signIn(method: AuthMethod, submittedEmail: String? = nil,
                        authenticate: () async throws -> String?) async -> Bool {
        guard !busy, user == nil else { return false }
        let owner = begin()
        defer { busy = false }
        let staging = SessionStore(origin: OEMAPI.base, persistent: false)
        do {
            let epoch = await sessionStore.epoch()
            let stagingEpoch = await staging.epoch()
            try check(owner)
            let (value, appleID) = try await OEMAPI.withIdentity(stagingEpoch, in: staging) {
                let appleID = try await authenticate()
                try check(owner)
                return (try await confirmedSession(in: staging, epoch: stagingEpoch), appleID)
            }
            try check(owner)
            let hint = LastAuthMethod(method: method, email: value.email, nickname: value.nickname,
                                      appleUserID: appleID, updatedAt: .now)
            if let submittedEmail, hint.normalizedEmail != submittedEmail {
                throw OEMAPI.Failure(message: "app.auth.unconfirmed")
            }
            let committedEpoch = try await sessionStore.commit(staging, confirmed: stagingEpoch, expected: epoch,
                                                               signIn: appleID.map(SessionStore.SignIn.apple) ?? .other)
            // Once the store commits, publish the same identity even if the initiating sheet closed.
            setSession(value, epoch: committedEpoch, appleID: appleID)
            let record = LastAuthMethodStore.Record(method: hint, accountUID: value.uid)
            remembered = record
            do {
                try await lastMethodStore.save(record)
            } catch {
                logger.error("Could not save the remembered sign-in method.")
            }
            return true
        } catch {
            report(error, for: owner)
            return false
        }
    }

    func saveProfile(nickname: String, avatar: Int?) async -> Bool {
        guard let previousUser = user, let epoch = sessionEpoch, !busy else { return false }
        let nickname = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard AuthInput.validNickname(nickname) else { error = "app.profile.nicknameRule"; return false }
        struct Update: Encodable { let nickname: String; let avatar: Int? }
        let owner = begin()
        defer { busy = false }
        do {
            let response: OEMAPI.Session = try await withSession(expected: owner) {
                try await OEMAPI.patch("auth/v1/profile", payload: Update(nickname: nickname, avatar: avatar))
            }
            try check(owner)
            guard let value = response.user else { throw OEMAPI.Failure(message: "app.request.failed") }
            setSession(value, epoch: epoch, appleID: sessionAppleID)
            if let record = remembered, record.accountUID == previousUser.uid {
                var method = record.method
                method.nickname = value.nickname
                method.updatedAt = .now
                let updated = LastAuthMethodStore.Record(method: method, accountUID: value.uid)
                do {
                    if try await lastMethodStore.replace(record, with: updated), remembered == record {
                        remembered = updated
                    }
                } catch {
                    logger.error("Could not update the remembered sign-in method.")
                }
            }
            return true
        } catch {
            report(error, for: owner)
            return false
        }
    }

    func logout() async {
        guard user != nil, !busy else { return }
        #if DEBUG
        if fixtureProfile {
            fixtureProfile = false
            setSession(nil, epoch: nil, appleID: nil)
            return
        }
        #endif
        guard let epoch = sessionEpoch else { return }
        let owner = begin()
        defer { busy = false }
        do {
            let _: OEMAPI.Empty = try await withSession(expected: owner) {
                try await OEMAPI.post("auth/v1/sign-out", payload: [String: String]())
            }
        } catch {
            logger.debug("Remote sign-out did not complete.")
        }
        guard owner == sessionID else { return }
        await clearSession(expected: epoch)
    }

    func sendVerificationOTP(email: String, locale: String) async -> Date? {
        guard !busy else { return nil }
        let request = begin()
        defer { busy = false }
        do {
            let _: OEMAPI.Empty = try await OEMAPI.withAnonymous {
                try await OEMAPI.post("auth/v1/email-otp/send-verification-otp", payload: [
                    "email": AuthInput.normalizedEmail(email), "type": "sign-in", "locale": locale
                ])
            }
            try check(request)
            return Date.now.addingTimeInterval(100)
        } catch {
            report(error, for: request)
            guard sessionID == request, !Task.isCancelled,
                  let failure = error as? OEMAPI.Failure, failure.status == 429 else { return nil }
            let now = Date.now
            return max(now.addingTimeInterval(100), Self.retryDeadline(failure.retryAfter, relativeTo: now) ?? now)
        }
    }

    func requestPasswordReset(email: String, locale: String) async -> Bool {
        guard !busy else { return false }
        let request = begin()
        defer { busy = false }
        do {
            var payload = ["email": AuthInput.normalizedEmail(email), "locale": locale]
            try await OEMAPI.withAnonymous {
                do {
                    let _: OEMAPI.Empty = try await OEMAPI.post("auth/v1/native/forget-password", payload: payload)
                } catch let failure as OEMAPI.Failure where failure.status == 404
                    && (failure.code == nil || failure.code == "NOT_FOUND" || failure.code == "ROUTE_NOT_FOUND") {
                    try check(request)
                    // Bayes also serves this route for browsers. The associated
                    // domain hands its reset URL back to the app.
                    payload["redirectTo"] = "https://opendfieldmap.org/reset-password"
                    let _: OEMAPI.Empty = try await OEMAPI.post("auth/v1/forget-password", payload: payload)
                }
            }
            try check(request)
            return true
        } catch {
            report(error, for: request)
            return false
        }
    }

    func preparePasswordReset(token: String) async -> String? {
        guard !busy else { return nil }
        struct Preview: Decodable { let tokenValid: Bool; let email: String }
        let request = begin()
        defer { busy = false }
        do {
            let value: Preview = try await OEMAPI.withAnonymous {
                try await OEMAPI.request("auth/v1/reset-password-preview", query: [.init(name: "token", value: token)])
            }
            try check(request)
            let email = AuthInput.normalizedEmail(value.email)
            guard value.tokenValid, AuthInput.validEmail(email) else {
                throw OEMAPI.Failure(message: "idcard.auth.hints.601")
            }
            return email
        } catch {
            report(error, for: request)
            return nil
        }
    }

    func resetPassword(token: String, password: String, repeated: String) async -> Bool {
        guard !busy else { return false }
        struct ResetReceipt: Decodable { let status: Bool }
        let request = begin()
        defer { busy = false }
        let epoch = await sessionStore.epoch()
        do {
            let receipt: ResetReceipt = try await OEMAPI.withAnonymous {
                try await OEMAPI.post("auth/v1/reset-password", payload: [
                    "token": token, "newPassword": password, "repeatPassword": repeated
                ])
            }
            try check(request)
            guard receipt.status else { throw OEMAPI.Failure(message: "app.request.failed") }
            await clearSession(expected: epoch)
            return true
        } catch {
            report(error, for: request)
            return false
        }
    }

    private func setSession(_ value: OEMAPI.User?, epoch: UUID?, appleID: String?) {
        if sessionEpoch != epoch {
            pendingRestore = false
            verifiedAt = epoch == nil ? nil : .now
            retryAfter = nil
        }
        if sessionEpoch != epoch || user?.uid != value?.uid || user?.needsProfileSetup != value?.needsProfileSetup {
            sessionID = UUID()
        }
        sessionEpoch = epoch
        sessionAppleID = appleID
        user = value
    }

    private func clearSession(expected epoch: UUID) async {
        pendingRestore = false
        verifiedAt = nil
        retryAfter = nil
        sessionID = UUID()
        sessionEpoch = nil
        sessionAppleID = nil
        user = nil
        do {
            try await sessionStore.clear(expected: epoch)
        } catch {
            if !(error is CancellationError) { logger.error("Session deletion will be retried when protected data is available.") }
        }
    }

    func withSession<T>(expected: UUID, operation action: () async throws -> T) async throws -> T {
        guard let epoch = sessionEpoch, user != nil else { throw CancellationError() }
        try check(expected)
        try await sessionStore.checkEpoch(epoch)
        try check(expected)
        let result = try await OEMAPI.withIdentity(epoch, in: sessionStore, operation: action)
        try await sessionStore.checkEpoch(epoch)
        try check(expected)
        return result
    }

    func checkAppleCredentialRevocation() async {
        let epoch = sessionEpoch
        let hintID = remembered?.appleUserID
        let appleID = sessionAppleID
        let revoked = await revokedAppleIDs(hintID, appleID)
        guard !Task.isCancelled, sessionEpoch == epoch else { return }
        let removed = remembered?.appleUserID.map(revoked.contains) == true ? remembered : nil
        if removed != nil { remembered = nil }
        if let epoch, let appleID, revoked.contains(appleID) {
            await clearSession(expected: epoch)
        }
        if let removed { await deleteRememberedMethod(removed) }
    }

    private func revokedAppleIDs(_ hintID: String?, _ sessionID: String?) async -> Set<String> {
        var revoked: Set<String> = []
        for id in Set([hintID, sessionID].compactMap { $0 }) {
            let state = await appleCredentialState(id)
            if state == .revoked || state == .notFound { revoked.insert(id) }
        }
        return revoked
    }

    private func deleteRememberedMethod(_ record: LastAuthMethodStore.Record) async {
        do {
            try await lastMethodStore.clear(matching: record)
        } catch {
            logger.error("Could not remove the revoked Apple sign-in method.")
        }
    }

    private static func retryDeadline(_ header: String?, relativeTo now: Date) -> Date? {
        guard let header else { return nil }
        if let seconds = Double(header), seconds.isFinite, seconds >= 0 {
            return min(now.addingTimeInterval(seconds), .distantFuture)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: header)
    }

    private static func message(for error: Error) -> String {
        if let failure = error as? OEMAPI.Failure {
            if failure.code == "NICKNAME_TAKEN" { return "app.profile.nicknameTaken" }
            let hint: Int? = switch failure.code {
            case "INVALID_EMAIL", "INVALID_PASSWORD", "INVALID_EMAIL_OR_PASSWORD", "CREDENTIAL_MISMATCH": 0
            case "USER_ALREADY_EXISTS", "USER_ALREADY_EXISTS_USE_ANOTHER_EMAIL": 103
            case "USER_NOT_FOUND", "EMAIL_NOT_FOUND", "ACCOUNT_NOT_FOUND": 104
            case "DISPOSABLE_EMAIL_NOT_ALLOWED": 105
            case "PASSWORD_MISMATCH": 113
            case "INVALID_OTP": 122
            case "OTP_EXPIRED": 123
            case "RATE_LIMITED", "TOO_MANY_REQUESTS": 429
            case "TOO_MANY_ATTEMPTS", "SECURITY_CHECK": 430
            case "TOKEN_EXPIRED", "INVALID_TOKEN": 601
            case "UNAUTHORIZED", "SESSION_REQUIRED": 602
            case "ACCESS_DENIED", "FORBIDDEN": 603
            case "PROFILE_IDENTITY_CONFLICT", "PROVIDER_CONFLICT", "ACCOUNT_ALREADY_LINKED",
                "SOCIAL_ACCOUNT_ALREADY_LINKED", "ACCOUNT_NOT_LINKED": 604
            case "OVERLOADED", "INTERNAL_ERROR", "AUTH_FLOW_FAILED", "AUTH_PROFILE_BOOTSTRAP_FAILED": 701
            case "TIMEOUT": 702
            case "MAINTENANCE", "DEPENDENCY_UNAVAILABLE", "DEPENDENCY_OVERLOADED": 703
            case "ACCOUNT_SUSPENDED_VANDALISM": 801
            case "ACCOUNT_SUSPENDED_ACC_DENIED": 802
            default: [401: 0, 403: 430, 408: 702, 409: 103, 429: 429, 503: 703, 504: 702][failure.status ?? 0]
            }
            if let hint { return "idcard.auth.hints.\(hint)" }
            return failure.localizedDescription
        }
        if let network = error as? URLError {
            return network.code == .timedOut ? "idcard.auth.hints.702" : "app.request.failed"
        }
        if error is DecodingError { return "app.auth.invalidResponse" }
        return error.localizedDescription
    }

    #if DEBUG
    static func preview() -> AccountState {
        let method = LaunchOptions.authLast ?? (LaunchOptions.authPreview == .welcome ? .google : nil)
        let record = method.map { method in
            LastAuthMethodStore.Record(
                method: LastAuthMethod(method: method, email: LaunchOptions.authEmail, nickname: "Navigator",
                                       appleUserID: nil, updatedAt: .distantPast),
                accountUID: "100001AB"
            )
        }
        return AccountState(sessionStore: SessionStore(origin: OEMAPI.base, persistent: false),
                            lastMethodStore: LastAuthMethodStore(fixture: record))
    }

    func installProfileFixture() {
        let data = Data("""
            {"uid":"100001AB","nickname":"Navigator","email":"navigator@example.com","avatar":4,"role":"n","karma":12}
            """.utf8)
        setSession(try? JSONDecoder().decode(OEMAPI.User.self, from: data), epoch: nil, appleID: nil)
        fixtureProfile = true
    }
    #endif
}

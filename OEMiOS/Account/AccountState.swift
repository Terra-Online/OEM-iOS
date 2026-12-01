import Foundation
import Observation

@MainActor @Observable final class AccountState {
    var user: OEMAPI.User? { didSet { if oldValue?.uid != user?.uid { sessionID = UUID() } } }
    private(set) var sessionID = UUID()
    var busy = false
    var error: String?
    var resetToken: String?
    var resetEmail: String?
    private var operation = UUID()
    private let authentication = WebAuthentication()

    private func begin() -> UUID {
        operation = UUID()
        busy = true
        error = nil
        return operation
    }
    private func finish(_ id: UUID) { if operation == id { busy = false } }
    private func confirmedSession() async throws -> OEMAPI.User {
        for _ in 0..<3 {
            let response: OEMAPI.Session = try await OEMAPI.request("auth/v1/session")
            if !response.requiresCookieConfirmation, let user = response.user { return user }
        }
        throw OEMAPI.Failure(message: "app.auth.unconfirmed")
    }
    func refresh() async {
        let owner = sessionID
        do {
            let epoch = await SessionStore.shared.epoch()
            guard owner == sessionID else { return }
            let value = try await OEMAPI.withIdentity(epoch) { try await confirmedSession() }
            guard owner == sessionID else { return }
            user = value
            error = nil
        } catch let failure as OEMAPI.Failure where failure.status == 401 {
            guard owner == sessionID else { return }
            user = nil
            error = nil
        } catch {
            // Passive session checks must not populate feedback for an auth action.
        }
    }
    func login(email: String, password: String, locale: String) async {
        let request = begin()
        sessionID = UUID()
        let owner = sessionID
        defer { finish(request) }
        do {
            let epoch = try await SessionStore.shared.clear()
            guard operation == request, sessionID == owner else { return }
            let value = try await OEMAPI.withIdentity(epoch) {
                let _: OEMAPI.Empty = try await OEMAPI.request("auth/v1/sign-in/email", method: "POST", body: ["email": email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), "password": password, "locale": locale])
                return try await confirmedSession()
            }
            guard operation == request, sessionID == owner else { return }
            user = value
        } catch {}
    }
    func register(email: String, password: String, otp: String, name: String, locale: String) async {
        let request = begin()
        sessionID = UUID()
        let owner = sessionID
        defer { finish(request) }
        do {
            let epoch = try await SessionStore.shared.clear()
            guard operation == request, sessionID == owner else { return }
            let value = try await OEMAPI.withIdentity(epoch) {
                let _: OEMAPI.Empty = try await OEMAPI.request("auth/v1/register", method: "POST", body: ["email": email, "password": password, "otp": otp, "name": name, "locale": locale])
                return try await confirmedSession()
            }
            guard operation == request, sessionID == owner else { return }
            user = value
        } catch {}
    }
    func login(provider: String) async {
        let request = begin()
        sessionID = UUID()
        let owner = sessionID
        defer { finish(request) }
        do {
            let epoch = try await SessionStore.shared.clear()
            guard operation == request, sessionID == owner else { return }
            let value = try await OEMAPI.withIdentity(epoch) {
                try await authentication.signIn(provider: provider)
                return try await confirmedSession()
            }
            guard operation == request, sessionID == owner else { return }
            user = value
        } catch {}
    }
    func saveNickname(_ nickname: String) async { await saveProfile(nickname: nickname, avatar: nil) }
    func saveProfile(nickname: String, avatar: Int?) async {
        guard user != nil, !busy else { return }
        struct Update: Encodable { let nickname: String; let avatar: Int? }
        let request = begin(), owner = sessionID
        defer { finish(request) }
        do {
            let response: OEMAPI.Session = try await withSession(expected: owner) {
                try await OEMAPI.post("auth/v1/profile", payload: Update(nickname: nickname.trimmingCharacters(in: .whitespacesAndNewlines), avatar: avatar))
            }
            guard operation == request, sessionID == owner else { return }
            guard let value = response.user else { throw URLError(.cannotParseResponse) }
            user = value
        } catch { if operation == request, sessionID == owner, !Task.isCancelled { self.error = error.localizedDescription } }
    }
    func logout() async {
        let request = begin(), owner = sessionID
        defer { finish(request) }
        authentication.cancel()
        do {
            let _: OEMAPI.Empty = try await withSession(expected: owner) {
                try await OEMAPI.request("auth/v1/sign-out", method: "POST", body: [:])
            }
        } catch {}
        guard operation == request, sessionID == owner else { return }
        do {
            _ = try await SessionStore.shared.clear()
            guard operation == request, sessionID == owner else { return }
            user = nil
        } catch {
            guard operation == request, sessionID == owner else { return }
            user = nil
        }
    }
    func preparePasswordReset(token: String) async {
        struct Preview: Decodable { let tokenValid: Bool; let email: String }
        let request = begin()
        resetToken = nil; resetEmail = nil
        defer { finish(request) }
        do {
            let value: Preview = try await OEMAPI.request("auth/v1/reset-password-preview", query: [URLQueryItem(name: "token", value: token)])
            guard operation == request, value.tokenValid else { return }
            resetToken = token
            resetEmail = value.email
        } catch {}
    }
    func cancelPasswordReset() {
        operation = UUID(); busy = false
        resetToken = nil; resetEmail = nil
    }
    func withSession<T>(expected: UUID, operation action: () async throws -> T) async throws -> T {
        guard sessionID == expected, user != nil else { throw CancellationError() }
        let epoch = await SessionStore.shared.epoch()
        guard sessionID == expected, user != nil else { throw CancellationError() }
        return try await OEMAPI.withIdentity(epoch, operation: action)
    }
    func resetPassword(_ password: String, repeated: String) async {
        guard let token = resetToken, !busy else { return }
        let request = begin(), owner = sessionID
        defer { finish(request) }
        do {
            let _: OEMAPI.Empty = try await OEMAPI.request("auth/v1/reset-password", method: "POST", body: ["token": token, "newPassword": password, "repeatPassword": repeated])
            guard operation == request, sessionID == owner, resetToken == token else { return }
            _ = try await SessionStore.shared.clear()
            guard operation == request, sessionID == owner, resetToken == token else { return }
            resetToken = nil
            resetEmail = nil
            user = nil
        } catch {}
    }
}

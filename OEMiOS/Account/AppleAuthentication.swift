import AuthenticationServices
import CryptoKit
import Security
import UIKit

@MainActor final class AppleAuthentication: NSObject, ASAuthorizationControllerDelegate,
    ASAuthorizationControllerPresentationContextProviding {
    enum Failure: LocalizedError {
        case cancelled, invalidResponse, unavailable

        var errorDescription: String? {
            switch self {
            case .cancelled: nil
            case .invalidResponse: "app.auth.invalidResponse"
            case .unavailable: "app.auth.unavailable"
            }
        }
    }

    private struct Challenge: Decodable {
        let attemptId: String
        let nonce: String
        let expiresAt: Date

        private enum CodingKeys: String, CodingKey { case attemptId, nonce, expiresAt }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            attemptId = try values.decode(String.self, forKey: .attemptId)
            nonce = try values.decode(String.self, forKey: .nonce)
            if let timestamp = try? values.decode(Double.self, forKey: .expiresAt), timestamp.isFinite {
                expiresAt = Date(timeIntervalSince1970: timestamp > 100_000_000_000 ? timestamp / 1000 : timestamp)
            } else {
                let text = try values.decode(String.self, forKey: .expiresAt)
                let formatter = ISO8601DateFormatter()
                formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                let fractional = formatter.date(from: text)
                formatter.formatOptions = .withInternetDateTime
                guard let date = fractional ?? formatter.date(from: text) else { throw Failure.invalidResponse }
                expiresAt = date
            }
        }
    }

    private struct Credential {
        let userID: String
        let identityToken: String
        let authorizationCode: String
        let fullName: PersonNameComponents?
    }

    private struct Exchange: Encodable {
        let attemptId: String
        let identityToken: String
        let authorizationCode: String
        let fullName: PersonNameComponents?
    }

    private struct Presentation {
        let controller: ASAuthorizationController
        let window: UIWindow
        let state: String
        let continuation: CheckedContinuation<Credential, Error>
    }

    private var attempt = UUID()
    private var presentation: Presentation?

    func signIn(in window: UIWindow) async throws -> String {
        cancel()
        let owner = attempt
        let challenge: Challenge
        do {
            challenge = try await OEMAPI.post("auth/v1/native/apple/challenge", payload: [String: String]())
        } catch let failure as OEMAPI.Failure where failure.status == 404 || failure.status == 501 {
            throw Failure.unavailable
        }
        guard attempt == owner, !Task.isCancelled else { throw Failure.cancelled }
        guard !challenge.attemptId.isEmpty, !challenge.nonce.isEmpty,
              challenge.expiresAt > .now else { throw Failure.invalidResponse }
        guard window.windowScene?.activationState == .foregroundActive else { throw Failure.unavailable }

        let request = ASAuthorizationAppleIDProvider().createRequest()
        request.requestedScopes = [.email, .fullName]
        // Bayes owns the one-time nonce it checks in the identity token. Bind the
        // native response to this controller with an independent random state.
        request.nonce = Self.hex(SHA256.hash(data: Data(challenge.nonce.utf8)))
        let state = try Self.randomState()
        request.state = state

        let credential: Credential = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard attempt == owner, !Task.isCancelled else {
                    continuation.resume(throwing: Failure.cancelled)
                    return
                }
                let controller = ASAuthorizationController(authorizationRequests: [request])
                presentation = Presentation(controller: controller, window: window, state: state, continuation: continuation)
                controller.delegate = self
                controller.presentationContextProvider = self
                controller.performRequests()
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                if self?.attempt == owner { self?.cancel() }
            }
        }

        guard attempt == owner, !Task.isCancelled else { throw Failure.cancelled }
        guard challenge.expiresAt > .now else { throw OEMAPI.Failure(message: "idcard.auth.hints.601") }
        do {
            let _: OEMAPI.Session = try await OEMAPI.post("auth/v1/native/apple/exchange", payload: Exchange(
                attemptId: challenge.attemptId, identityToken: credential.identityToken,
                authorizationCode: credential.authorizationCode, fullName: credential.fullName
            ))
        } catch let failure as OEMAPI.Failure where failure.status == 404 || failure.status == 501 {
            throw Failure.unavailable
        }
        return credential.userID
    }

    func cancel() {
        attempt = UUID()
        guard let presentation else { return }
        self.presentation = nil
        presentation.continuation.resume(throwing: Failure.cancelled)
        presentation.controller.cancel()
    }

    func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        presentation?.window ?? UIWindow()
    }

    func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
        guard let presentation, presentation.controller === controller else { return }
        self.presentation = nil
        guard let credential = authorization.credential as? ASAuthorizationAppleIDCredential,
              credential.state == presentation.state, !credential.user.isEmpty,
              let token = credential.identityToken, let identityToken = String(data: token, encoding: .utf8),
              let code = credential.authorizationCode, let authorizationCode = String(data: code, encoding: .utf8),
              !identityToken.isEmpty, !authorizationCode.isEmpty else {
            presentation.continuation.resume(throwing: Failure.invalidResponse)
            return
        }
        presentation.continuation.resume(returning: Credential(userID: credential.user, identityToken: identityToken,
                                                              authorizationCode: authorizationCode, fullName: credential.fullName))
    }

    func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: Error) {
        guard let presentation, presentation.controller === controller else { return }
        self.presentation = nil
        let failure: Failure = (error as? ASAuthorizationError)?.code == .canceled ? .cancelled : .unavailable
        presentation.continuation.resume(throwing: failure)
    }

    static func credentialState(for userID: String) async -> ASAuthorizationAppleIDProvider.CredentialState? {
        await withCheckedContinuation { continuation in
            ASAuthorizationAppleIDProvider().getCredentialState(forUserID: userID) { state, error in
                continuation.resume(returning: error == nil ? state : nil)
            }
        }
    }

    private static func randomState() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw Failure.unavailable }
        return hex(bytes)
    }

    private static func hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}

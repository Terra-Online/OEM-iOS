import AuthenticationServices
import CryptoKit
import Security
import UIKit

@MainActor final class WebAuthentication: NSObject, ASWebAuthenticationPresentationContextProviding {
    enum Failure: LocalizedError {
        case cancelled, invalidResponse, unavailable
        var errorDescription: String? {
            switch self {
            case .cancelled: return nil
            case .invalidResponse: return "app.auth.invalidResponse"
            case .unavailable: return "app.auth.unavailable"
            }
        }
    }
    private var browser: ASWebAuthenticationSession?
    private var attempt = UUID()
    private var pending: (id: UUID, continuation: CheckedContinuation<URL, Error>)?

    func cancel() {
        let current = browser
        if let pending { finish(pending.id, with: .failure(Failure.cancelled)) }
        browser = nil
        attempt = UUID()
        current?.cancel()
    }
    private func finish(_ id: UUID, with result: Result<URL, Error>) {
        guard let value = pending, value.id == id else { return }
        pending = nil
        browser = nil
        value.continuation.resume(with: result)
    }
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }?.windows.first { $0.isKeyWindow } ?? UIWindow()
    }
    private func random() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw Failure.unavailable }
        return Self.base64URL(Data(bytes))
    }
    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    func signIn(provider: String) async throws {
        struct Start: Encodable { let provider: String; let challenge: String; let state: String }
        struct Started: Decodable { let url: URL }
        struct Exchange: Encodable { let code: String; let verifier: String }
        cancel()
        let owner = UUID()
        attempt = owner
        let verifier = try random(), state = try random()
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let response: Started = try await OEMAPI.post("auth/v1/native/start", payload: Start(provider: provider, challenge: challenge, state: state))
        guard attempt == owner, !Task.isCancelled,
              response.url.scheme == OEMAPI.base.scheme, response.url.host == OEMAPI.base.host, response.url.port == OEMAPI.base.port,
              response.url.path == "/auth/v1/native/authorize" else { throw Failure.invalidResponse }
        let callback = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
                pending = (owner, continuation)
                guard attempt == owner, !Task.isCancelled else { finish(owner, with: .failure(Failure.cancelled)); return }
                let session = ASWebAuthenticationSession(url: response.url, callbackURLScheme: "com.terraonline.oemios") { url, error in
                    Task { @MainActor in
                        if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
                            self.finish(owner, with: .failure(Failure.cancelled))
                        } else if error != nil { self.finish(owner, with: .failure(Failure.unavailable)) }
                        else if let url { self.finish(owner, with: .success(url)) }
                        else { self.finish(owner, with: .failure(Failure.invalidResponse)) }
                    }
                }
                session.presentationContextProvider = self
                session.prefersEphemeralWebBrowserSession = true
                browser = session
                if !session.start() { finish(owner, with: .failure(Failure.unavailable)) }
            }
        } onCancel: {
            Task { @MainActor [weak self] in if self?.attempt == owner { self?.cancel() } }
        }
        guard attempt == owner, !Task.isCancelled,
              callback.scheme == "com.terraonline.oemios", callback.host == "auth", callback.path == "/callback",
              let components = URLComponents(url: callback, resolvingAgainstBaseURL: false) else { throw Failure.invalidResponse }
        let items = components.queryItems ?? []
        guard items.filter({ $0.name == "state" }).count == 1, items.first(where: { $0.name == "state" })?.value == state else { throw Failure.invalidResponse }
        if items.contains(where: { $0.name == "error" }) { throw Failure.unavailable }
        guard items.filter({ $0.name == "code" }).count == 1,
              let code = items.first(where: { $0.name == "code" })?.value, UUID(uuidString: code) != nil else { throw Failure.invalidResponse }
        let _: OEMAPI.Session = try await OEMAPI.post("auth/v1/native/exchange", payload: Exchange(code: code, verifier: verifier))
    }
}

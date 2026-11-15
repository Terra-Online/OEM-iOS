import Foundation
import Security

/// URLSession stays ephemeral; only API-origin cookies are retained in Keychain.
/// Browser authentication and unrelated image/blog requests do not share this jar.
actor SessionStore {
    static let shared = SessionStore(origin: OEMAPI.base)
    private struct Cookie: Codable {
        let name: String
        let value: String
        let path: String
        let secure: Bool
        let expires: Date?
    }
    private let origin: URL
    private let service: String
    private var cookies: [Cookie] = []
    private var generation = UUID()
    private var identityEpoch = UUID()

    init(origin: URL) {
        self.origin = origin
        service = "com.terraonline.oemios.session." + origin.absoluteString
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecAttrAccount as String: "cookies",
                                    kSecReturnData as String: true,
                                    kSecMatchLimit as String: kSecMatchLimitOne]
        var value: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &value) == errSecSuccess,
           let data = value as? Data,
           let restored = try? JSONDecoder().decode([Cookie].self, from: data) {
            cookies = restored
        }
    }

    private func isOrigin(_ url: URL) -> Bool {
        let scheme = url.scheme == "wss" ? "https" : url.scheme == "ws" ? "http" : url.scheme
        return scheme == origin.scheme && url.host?.lowercased() == origin.host?.lowercased() && url.port == origin.port
    }

    func credentials(for url: URL) -> (header: String?, generation: UUID, epoch: UUID) {
        (header(for: url), generation, identityEpoch)
    }

    func epoch() -> UUID { identityEpoch }

    func header(for url: URL) -> String? {
        guard isOrigin(url) else { return nil }
        let now = Date()
        let secure = ["https", "wss"].contains(url.scheme ?? "")
        let path = url.path.isEmpty ? "/" : url.path
        let values = cookies.filter { cookie in
            (cookie.expires == nil || cookie.expires! > now) && (!cookie.secure || secure)
                && (path == cookie.path || (path.hasPrefix(cookie.path) && (cookie.path.hasSuffix("/") || path.dropFirst(cookie.path.count).first == "/")))
        }.sorted { $0.path.count > $1.path.count }
        return values.isEmpty ? nil : values.map { $0.name + "=" + $0.value }.joined(separator: "; ")
    }

    func receive(_ response: HTTPURLResponse, generation expected: UUID, epoch: UUID) throws {
        guard identityEpoch == epoch else { throw CancellationError() }
        guard generation == expected else { return }
        guard let url = response.url, isOrigin(url) else { return }
        let headers = response.allHeaderFields.reduce(into: [String: String]()) { result, entry in
            if let name = entry.key as? String { result[name] = String(describing: entry.value) }
        }
        let received = HTTPCookie.cookies(withResponseHeaderFields: headers, for: url)
        guard !received.isEmpty else { return }
        for cookie in received {
            guard url.host?.lowercased() == cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased() else { continue }
            cookies.removeAll { $0.name == cookie.name && $0.path == cookie.path }
            if cookie.expiresDate == nil || cookie.expiresDate! > Date() {
                cookies.append(Cookie(name: cookie.name, value: cookie.value, path: cookie.path, secure: cookie.isSecure, expires: cookie.expiresDate))
            }
        }
        cookies.removeAll { $0.expires.map { $0 <= Date() } ?? false }
        generation = UUID()
        try persist()
    }

    func clear() throws -> UUID {
        generation = UUID()
        identityEpoch = UUID()
        cookies = []
        let result = SecItemDelete(keychainQuery as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound else { throw StoreError(status: result) }
        return identityEpoch
    }

    private var keychainQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: "cookies"]
    }
    private func persist() throws {
        let data = try JSONEncoder().encode(cookies)
        let update = SecItemUpdate(keychainQuery as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw StoreError(status: update) }
        var query = keychainQuery
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let result = SecItemAdd(query as CFDictionary, nil)
        guard result == errSecSuccess else { throw StoreError(status: result) }
    }
    struct StoreError: LocalizedError {
        let status: OSStatus
        var errorDescription: String? { "无法安全保存登录会话（\(status)）。" }
    }
}

final class APIRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let original = task.originalRequest?.url, let destination = request.url,
              original.scheme == destination.scheme, original.host == destination.host, original.port == destination.port else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

import Foundation
import Security

/// Serializes cookie changes and Keychain writes for one API origin.
actor SessionStore {
    static let shared = SessionStore(origin: OEMAPI.base)

    enum SignIn: Codable, Sendable {
        case apple(String)
        case other

        var appleUserID: String? {
            if case let .apple(id) = self { return id }
            return nil
        }
    }

    struct RestoredSession: Sendable {
        let epoch: UUID
        let signIn: SignIn?
    }

    private struct Cookie: Codable {
        let name: String
        let value: String
        let path: String
        let secure: Bool
        let expires: Date?
    }

    private struct StoredSession: Codable {
        var cookies: [Cookie] = []
        var signIn: SignIn?
    }

    private let origin: URL
    private let keychainItem: any AuthCredentialItem
    private let pendingClearKey: String
    private let persistent: Bool
    private var loaded = false
    private var stored = StoredSession()
    private var generation = UUID()
    private var identityEpoch = UUID()
    private var requests: [UUID: Task<(Data, URLResponse), Error>] = [:]

    init(origin: URL, persistent: Bool = true, keychainItem: (any AuthCredentialItem)? = nil) {
        self.origin = origin
        self.persistent = persistent
        let service = "com.terraonline.oemios.session." + origin.absoluteString
        self.keychainItem = keychainItem ?? AuthKeychainItem(service: service, account: "cookies")
        pendingClearKey = service + ".pendingClear"
    }

    func restore() throws -> RestoredSession? {
        if persistent, UserDefaults.standard.bool(forKey: pendingClearKey) {
            try clear(expected: identityEpoch)
        }
        if persistent, !loaded {
            if let data = try keychainItem.load() {
                let decoder = JSONDecoder()
                if let session = try? decoder.decode(StoredSession.self, from: data) {
                    stored = session
                } else {
                    stored.cookies = try decoder.decode([Cookie].self, from: data)
                }
            }
            loaded = true
        }
        guard header(for: origin.appendingPathComponent("auth/v1/session")) != nil else { return nil }
        return RestoredSession(epoch: identityEpoch, signIn: stored.signIn)
    }

    func epoch() -> UUID { identityEpoch }

    func checkEpoch(_ expected: UUID) throws {
        try Task.checkCancellation()
        guard identityEpoch == expected else { throw CancellationError() }
    }

    func credentials(for url: URL, expected: UUID?) throws -> (header: String?, generation: UUID, epoch: UUID) {
        try checkEpoch(expected ?? identityEpoch)
        return (header(for: url), generation, identityEpoch)
    }

    private func isOrigin(_ url: URL) -> Bool {
        let scheme = url.scheme == "wss" ? "https" : url.scheme == "ws" ? "http" : url.scheme
        return scheme == origin.scheme && url.host?.lowercased() == origin.host?.lowercased() && url.port == origin.port
    }

    private func header(for url: URL) -> String? {
        guard isOrigin(url) else { return nil }
        let now = Date()
        let secure = ["https", "wss"].contains(url.scheme ?? "")
        let path = url.path.isEmpty ? "/" : url.path
        let values = stored.cookies.filter { cookie in
            (cookie.expires.map { $0 > now } ?? true) && (!cookie.secure || secure)
                && (path == cookie.path || (path.hasPrefix(cookie.path) && (cookie.path.hasSuffix("/") || path.dropFirst(cookie.path.count).first == "/")))
        }.sorted { $0.path.count > $1.path.count }
        return values.isEmpty ? nil : values.map { $0.name + "=" + $0.value }.joined(separator: "; ")
    }

    func data(for request: URLRequest, using session: URLSession, epoch: UUID) async throws -> (Data, URLResponse) {
        try checkEpoch(epoch)
        let id = UUID()
        let task = Task { try await session.data(for: request) }
        requests[id] = task
        defer { requests[id] = nil }
        let response = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
        try checkEpoch(epoch)
        return response
    }

    func receive(_ response: HTTPURLResponse, generation expected: UUID, epoch: UUID) throws {
        try checkEpoch(epoch)
        guard generation == expected, let url = response.url, isOrigin(url) else { return }
        let headers = response.allHeaderFields.reduce(into: [String: String]()) { result, entry in
            if let name = entry.key as? String { result[name] = String(describing: entry.value) }
        }
        let received = HTTPCookie.cookies(withResponseHeaderFields: headers, for: url)
        guard !received.isEmpty else { return }
        var updated = stored
        let now = Date()
        for cookie in received {
            guard url.host?.lowercased() == cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased() else { continue }
            updated.cookies.removeAll { $0.name == cookie.name && $0.path == cookie.path }
            if cookie.expiresDate.map({ $0 > now }) ?? true {
                updated.cookies.append(Cookie(name: cookie.name, value: cookie.value, path: cookie.path,
                                              secure: cookie.isSecure, expires: cookie.expiresDate))
            }
        }
        updated.cookies.removeAll { $0.expires.map { $0 <= now } ?? false }
        if persistent {
            // A pending logout owns this jar until deletion or a new, confirmed sign-in.
            guard !UserDefaults.standard.bool(forKey: pendingClearKey) else { throw CancellationError() }
            try keychainItem.save(JSONEncoder().encode(updated))
        }
        stored = updated
        generation = UUID()
    }

    // Sign-in exchanges cookies in memory until /session confirms that exact jar.
    func commit(_ staging: SessionStore, confirmed stagingEpoch: UUID, expected epoch: UUID, signIn: SignIn) async throws -> UUID {
        let cookies = try await staging.confirmedCookies(expected: stagingEpoch)
        try checkEpoch(epoch)
        let session = StoredSession(cookies: cookies, signIn: signIn)
        if persistent {
            try keychainItem.save(JSONEncoder().encode(session))
            UserDefaults.standard.removeObject(forKey: pendingClearKey)
        }
        replace(with: session)
        return identityEpoch
    }

    private func confirmedCookies(expected: UUID) throws -> [Cookie] {
        try checkEpoch(expected)
        guard header(for: origin.appendingPathComponent("auth/v1/session")) != nil else {
            throw OEMAPI.Failure(message: "app.auth.unconfirmed")
        }
        return stored.cookies
    }

    func clear(expected epoch: UUID) throws {
        guard identityEpoch == epoch else { throw CancellationError() }
        if persistent { UserDefaults.standard.set(true, forKey: pendingClearKey) }
        replace(with: StoredSession())
        if persistent {
            try keychainItem.clear()
            UserDefaults.standard.removeObject(forKey: pendingClearKey)
        }
    }

    private func replace(with session: StoredSession) {
        stored = session
        loaded = true
        generation = UUID()
        identityEpoch = UUID()
        for task in requests.values { task.cancel() }
        requests.removeAll()
    }

    struct StoreError: LocalizedError {
        let status: OSStatus
        var errorDescription: String? { "app.session.save" }
    }
}

protocol AuthCredentialItem: Sendable {
    func load() throws -> Data?
    func save(_ data: Data) throws
    func clear() throws
}

// Called only from the credential stores' actors.
struct AuthKeychainItem: AuthCredentialItem {
    let service: String
    let account: String

    func load() throws -> Data? {
        var query = identity
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = value as? Data else {
            throw SessionStore.StoreError(status: status)
        }
        return data
    }

    func save(_ data: Data) throws {
        let values: [String: Any] = [kSecValueData as String: data,
                                     kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        let status = SecItemUpdate(identity as CFDictionary, values as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw SessionStore.StoreError(status: status) }
        let added = SecItemAdd(identity.merging(values) { _, new in new } as CFDictionary, nil)
        guard added == errSecSuccess else { throw SessionStore.StoreError(status: added) }
    }

    func clear() throws {
        let status = SecItemDelete(identity as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw SessionStore.StoreError(status: status)
        }
    }

    private var identity: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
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

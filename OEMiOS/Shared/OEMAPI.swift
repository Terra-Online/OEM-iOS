import Foundation
import Observation

// Endpoint contracts mirror Atlos services/http, auth, notifications and announcements.
enum OEMAPI {
    @TaskLocal static var identityEpoch: UUID?
    @TaskLocal static var omitCredentials = false
    @TaskLocal static var authenticationSession: SessionStore?
    nonisolated(nonsending) static func withAnonymous<T>(operation: nonisolated(nonsending) () async throws -> T) async rethrows -> T {
        try await $omitCredentials.withValue(true, operation: operation)
    }
    nonisolated(nonsending) static func withIdentity<T>(_ epoch: UUID, in store: SessionStore,
                                                        operation: nonisolated(nonsending) () async throws -> T) async rethrows -> T {
        try await $authenticationSession.withValue(store) {
            try await $identityEpoch.withValue(epoch, operation: operation)
        }
    }
    #if DEBUG
    static func debugSetting(_ variable: String, plist key: String) -> String? {
        [ProcessInfo.processInfo.environment[variable], Bundle.main.object(forInfoDictionaryKey: key) as? String]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
    }
    #endif

    static let base: URL = {
        #if DEBUG
        let address = debugSetting("OEM_API_BASE_URL", plist: "OEMAPIBaseURL") ?? "http://localhost:8787"
        guard let url = URL(string: address), let host = url.host, !host.isEmpty,
              ["http", "https"].contains(url.scheme ?? "") else {
            preconditionFailure("OEM_API_BASE_URL must be an absolute HTTP(S) URL")
        }
        return url
        #else
        return URL(string: "https://api.opendfieldmap.org")!
        #endif
    }()
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        return URLSession(configuration: configuration, delegate: APIRedirectPolicy(), delegateQueue: nil)
    }()
    private static var cookieStore: SessionStore { authenticationSession ?? SessionStore.shared }

    #if DEBUG && !targetEnvironment(simulator)
    private static let localBackend = Result {
        let relay = try LocalBackendForwarder.configured()
        if relay == nil {
            NSLog("[Bayes] localhost:8787 refers to this device. For a development Mac, configure OEM_LOCAL_BACKEND_UPSTREAM_URL or OEM_API_BASE_URL.")
        }
        return relay
    }

    static func prepareLocalBackend(for url: URL) async throws {
        let port = Int(LocalBackendForwarder.port.rawValue)
        guard base.scheme == "http", base.host?.lowercased() == "localhost", base.port == port,
              url.host?.lowercased() == "localhost", url.port == port,
              url.scheme == "http" || url.scheme == "ws" else { return }
        if let forwarder = try localBackend.get() { try await forwarder.prepare() }
    }
    #endif

    static func authenticatedRequest(url: URL) async throws -> URLRequest {
        #if DEBUG && !targetEnvironment(simulator)
        try await prepareLocalBackend(for: url)
        #endif
        var request = URLRequest(url: url)
        if !omitCredentials {
            let credentials = try await cookieStore.credentials(for: url, expected: identityEpoch)
            request.setValue(credentials.header, forHTTPHeaderField: "Cookie")
        }
        return request
    }

    static func authenticatedData(url: URL) async throws -> (Data, URLResponse) {
        #if DEBUG && !targetEnvironment(simulator)
        try await prepareLocalBackend(for: url)
        #endif
        let store = cookieStore
        let credentials = try await store.credentials(for: url, expected: identityEpoch)
        var request = URLRequest(url: url)
        request.setValue(credentials.header, forHTTPHeaderField: "Cookie")
        return try await store.data(for: request, using: session, epoch: credentials.epoch)
    }
    static func request<T: Decodable>(_ path: String, method: String = "GET", body: [String: String]? = nil,
                                      query: [URLQueryItem] = [], encodedBody: Data? = nil, base: URL = base,
                                      expectedUid: String? = nil) async throws -> T {
        var components = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { components.queryItems = query }
        var request = URLRequest(url: components.url!)
        request.httpMethod = method
        request.timeoutInterval = 30
        if let expectedUid, !expectedUid.isEmpty {
            request.setValue(expectedUid, forHTTPHeaderField: "x-oem-expected-uid")
        }
        if let payload = try encodedBody ?? body.map({ try JSONEncoder().encode($0) }) {
            request.httpBody = payload
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return try await send(request)
    }
    static func send<T: Decodable>(_ input: URLRequest) async throws -> T {
        guard let url = input.url else { throw URLError(.badURL) }
        #if DEBUG && !targetEnvironment(simulator)
        try await prepareLocalBackend(for: url)
        #endif
        var request = input
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        try Task.checkCancellation()
        let store = cookieStore
        let credentials = omitCredentials ? nil : try await store.credentials(for: url, expected: identityEpoch)
        request.setValue(credentials?.header, forHTTPHeaderField: "Cookie")
        let (data, response): (Data, URLResponse)
        if let credentials {
            (data, response) = try await store.data(for: request, using: session, epoch: credentials.epoch)
        } else {
            request.setValue(nil, forHTTPHeaderField: "Authorization")
            (data, response) = try await session.data(for: request)
        }
        try Task.checkCancellation()
        guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if let credentials { try await store.receive(response, generation: credentials.generation, epoch: credentials.epoch) }
        guard (200..<300).contains(response.statusCode) else {
            let failure = try? JSONDecoder().decode(ErrorBody.self, from: data)
            throw Failure(message: failure?.message ?? "app.request.failed", status: response.statusCode,
                          code: failure?.code, retryAfter: response.value(forHTTPHeaderField: "Retry-After")
                              ?? response.value(forHTTPHeaderField: "X-Retry-After"), details: failure?.details)
        }
        return try JSONDecoder().decode(T.self, from: data.isEmpty ? Data("{}".utf8) : data)
    }
    static func post<T: Decodable, Payload: Encodable>(_ path: String, payload: Payload) async throws -> T {
        try await request(path, method: "POST", encodedBody: JSONEncoder().encode(payload))
    }
    static func patch<T: Decodable, Payload: Encodable>(_ path: String, payload: Payload) async throws -> T {
        try await request(path, method: "PATCH", encodedBody: JSONEncoder().encode(payload))
    }
    private struct ErrorBody: Decodable {
        let message: String?
        let code: String?
        let details: Failure.Details?
    }
    struct Failure: Decodable, LocalizedError {
        struct Details: Decodable {
            let upstreamCode: Int?
            private enum CodingKeys: CodingKey { case upstreamCode }

            init(from decoder: Decoder) {
                // Other endpoints can send a different details payload. Keep the outer error usable.
                let data = try? decoder.container(keyedBy: CodingKeys.self)
                upstreamCode = (try? data?.decode(Int.self, forKey: .upstreamCode))
                    ?? (try? data?.decode(String.self, forKey: .upstreamCode)).flatMap(Int.init)
            }
        }

        let message: String
        var status: Int? = nil
        var code: String? = nil
        var retryAfter: String? = nil
        var details: Details? = nil
        var errorDescription: String? { message }
    }
    struct Empty: Decodable {}
    struct User: Decodable {
        let uid: String
        let nickname: String
        let email: String?
        let avatar: Int?
        let role: String?
        let karma: Double?
        let registeredAt: String?
        let needsProfileSetup: Bool
        private enum CodingKeys: String, CodingKey { case uid, nickname, email, avatar, avt, role, karma, registeredAt, needsProfileSetup }
        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            karma = try values.decodeIfPresent(Double.self, forKey: .karma)
            registeredAt = try values.decodeIfPresent(String.self, forKey: .registeredAt)
            needsProfileSetup = try values.decodeIfPresent(Bool.self, forKey: .needsProfileSetup) ?? false
            uid = try values.decode(String.self, forKey: .uid)
            nickname = try values.decode(String.self, forKey: .nickname)
            email = try values.decodeIfPresent(String.self, forKey: .email)
            role = try values.decodeIfPresent(String.self, forKey: .role)
            let key: CodingKeys = values.contains(.avatar) ? .avatar : .avt
            let number = (try? values.decode(Int.self, forKey: key)) ?? (try? values.decode(String.self, forKey: key)).flatMap(Int.init)
            avatar = number.flatMap { (1...42).contains($0) ? $0 : nil }
        }
    }
    struct Session: Decodable {
        let user: User?
        let requiresCookieConfirmation: Bool
        private enum CodingKeys: String, CodingKey { case user, data, requiresCookieConfirmation }
        private struct Nested: Decodable { let user: User? }
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            requiresCookieConfirmation = try container.decodeIfPresent(Bool.self, forKey: .requiresCookieConfirmation) ?? false
            user = try container.decodeIfPresent(User.self, forKey: .user)
                ?? container.decodeIfPresent(Nested.self, forKey: .data)?.user
        }
    }
    struct Announcement: Decodable, Identifiable {
        let id: String
        let title: String
        let description: String
        let content: String
        let date: String?
        let url: String?
    }
}

import Foundation
import Observation

// Endpoint contracts mirror Atlos services/http, auth, notifications and announcements.
enum OEMAPI {
    @TaskLocal static var identityEpoch: UUID?
    @TaskLocal static var omitCredentials = false
    static func withAnonymous<T>(operation: () async throws -> T) async rethrows -> T {
        try await $omitCredentials.withValue(true) { try await operation() }
    }
    static func withIdentity<T>(_ epoch: UUID, operation: () async throws -> T) async rethrows -> T {
        try await $identityEpoch.withValue(epoch) { try await operation() }
    }
    static let base: URL = {
        #if DEBUG
        // Simulator and Web share the existing local Bayes data. A physical
        // device can supply the development machine's address at launch.
        let address = ProcessInfo.processInfo.environment["OEM_API_BASE_URL"] ?? "http://localhost:8787"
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
    static func authenticatedRequest(url: URL) async -> URLRequest {
        var request = URLRequest(url: url)
        let credentials = await SessionStore.shared.credentials(for: url)
        if !omitCredentials && (identityEpoch == nil || identityEpoch == credentials.epoch) { request.setValue(credentials.header, forHTTPHeaderField: "Cookie") }
        return request
    }
    static func request<T: Decodable>(_ path: String, method: String = "GET", body: [String: String]? = nil, query: [URLQueryItem] = [], encodedBody: Data? = nil, base: URL = base) async throws -> T {
        var components = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { components.queryItems = query }
        var request = URLRequest(url: components.url!)
        request.httpMethod = method
        request.timeoutInterval = 30
        if let payload = try encodedBody ?? body.map({ try JSONEncoder().encode($0) }) {
            request.httpBody = payload
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return try await send(request)
    }
    static func send<T: Decodable>(_ input: URLRequest) async throws -> T {
        guard let url = input.url else { throw URLError(.badURL) }
        var request = input
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        try Task.checkCancellation()
        let credentials = await SessionStore.shared.credentials(for: url)
        guard omitCredentials || identityEpoch == nil || identityEpoch == credentials.epoch else { throw CancellationError() }
        request.setValue(omitCredentials ? nil : credentials.header, forHTTPHeaderField: "Cookie")
        if omitCredentials { request.setValue(nil, forHTTPHeaderField: "Authorization") }
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if !omitCredentials { try await SessionStore.shared.receive(response, generation: credentials.generation, epoch: credentials.epoch) }
        guard (200..<300).contains(response.statusCode) else {
            let failure = try? JSONDecoder().decode(Failure.self, from: data)
            throw Failure(message: failure?.message ?? "请求失败（HTTP \(response.statusCode)）", status: response.statusCode,
                          code: failure?.code, retryAfter: response.value(forHTTPHeaderField: "Retry-After"))
        }
        return try JSONDecoder().decode(T.self, from: data.isEmpty ? Data("{}".utf8) : data)
    }
    static func post<T: Decodable, Payload: Encodable>(_ path: String, payload: Payload) async throws -> T {
        try await request(path, method: "POST", encodedBody: JSONEncoder().encode(payload))
    }
    struct Failure: Decodable, LocalizedError {
        let message: String
        var status: Int? = nil
        var code: String? = nil
        var retryAfter: String? = nil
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
            avatar = number.flatMap { (1...40).contains($0) ? $0 : nil }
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

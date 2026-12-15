import Foundation

enum AuthMethod: String, Codable, CaseIterable, Sendable {
    case email, apple, google, discord, github
}

struct LastAuthMethod: Codable, Equatable, Sendable {
    let method: AuthMethod
    let email: String?
    var nickname: String?
    let appleUserID: String?
    var updatedAt: Date

    var displaySubtitle: String? {
        Self.nonempty(email, normalized: true) ?? Self.nonempty(nickname)
    }

    var normalizedEmail: String? { Self.nonempty(email, normalized: true) }

    private static func nonempty(_ text: String?, normalized: Bool = false) -> String? {
        guard let value = text?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return normalized ? value.lowercased() : value
    }
}

actor LastAuthMethodStore {
    struct Record: Codable, Equatable, Sendable {
        let method: LastAuthMethod
        let accountUID: String

        var appleUserID: String? { method.method == .apple ? method.appleUserID : nil }
    }

    private let keychainItem: (any AuthCredentialItem)?
    private var fixture: Record?

    init(origin: URL) {
        keychainItem = AuthKeychainItem(service: "com.terraonline.oemios.lastauth." + origin.absoluteString,
                                        account: "last_method")
    }

    #if DEBUG
    init(keychainItem: any AuthCredentialItem) {
        self.keychainItem = keychainItem
    }

    init(fixture: Record?) {
        keychainItem = nil
        self.fixture = fixture
    }
    #endif

    func load() throws -> Record? {
        guard let keychainItem else { return fixture }
        guard let data = try keychainItem.load() else { return nil }
        return try JSONDecoder().decode(Record.self, from: data)
    }

    func save(_ record: Record) throws {
        guard let keychainItem else { fixture = record; return }
        try keychainItem.save(JSONEncoder().encode(record))
    }

    func replace(_ expected: Record, with record: Record) throws -> Bool {
        guard try load() == expected else { return false }
        try save(record)
        return true
    }

    func clear(matching expected: Record) throws {
        guard try load() == expected else { return }
        if let keychainItem { try keychainItem.clear() }
        else { fixture = nil }
    }
}

import Foundation
import Observation

extension OEMAPI {
    struct BindingSummary: Decodable {
        let bound: Bool
        let enabled: Bool
        let roleId: String?
        let serverId: Int?
        let nickname: String?
        let serverName: String?
    }
    struct BindingResponse: Decodable { let binding: BindingSummary }
    struct Role: Decodable, Identifiable {
        let serverId: Int
        let roleId: String
        let nickname: String
        let serverName: String
        let level: Int
        let isDefault: Bool
        var id: String { "\(serverId):\(roleId)" }
    }
    struct ExchangeRoles: Decodable { let flowId: String; let roles: [Role] }
    struct BindRole: Encodable { let flowId: String; let serverId: Int; let roleId: String }
    static func extractToken(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let object = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) as? [String: Any] {
            let nested = object["data"] as? [String: Any] ?? [:]
            for container in [nested, object] {
                for key in ["content", "accountToken", "token"] {
                    if let value = container[key] as? String { return value.trimmingCharacters(in: .whitespacesAndNewlines) }
                }
            }
        }
        return trimmed
    }
}

@MainActor @Observable final class LocatorState {
    struct Position: Decodable {
        struct Coordinate: Decodable { let x: Double; let y: Double; let z: Double }
        let pos: Coordinate
        let mapId: String
        let levelId: String
        let isOnline: Bool
    }
    struct Envelope: Decodable {
        let data: Position?
        let socketTicket: String?
        let error: OEMAPI.Failure?
    }
    struct Calibration: Decodable {
        struct Transform: Decodable { let scaleX: Double; let scaleZ: Double; let offsetX: Double; let offsetZ: Double; let rotateClockwise90: Bool? }
        let transforms: [String: Transform]
        let mapProfiles: [String: String]
        let mapRegions: [String: String]
        let profileRegions: [String: String]
        static let bundled: Calibration = {
            let url = Bundle.main.url(forResource: "locator", withExtension: "json", subdirectory: "Assets")!
            return try! JSONDecoder().decode(Calibration.self, from: Data(contentsOf: url))
        }()
    }
    private(set) var active = false
    private(set) var connected = false
    private(set) var following = false
    private(set) var lastUpdated: Date?
    private(set) var lastPosition: MapState.CameraTarget?
    private(set) var nearbyPointIDs = Set<String>()
    var error: String?
    var centerOnPosition = UserDefaults.standard.bool(forKey: "locator.center") {
        didSet { UserDefaults.standard.set(centerOnPosition, forKey: "locator.center"); following = centerOnPosition; trackedMap?.locatorDetached = active && !following }
    }
    var scopes: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "locator.scopes") ?? ["balanced"]) {
        didSet { UserDefaults.standard.set(Array(scopes), forKey: "locator.scopes"); refreshNearby() }
    }
    var trackPoints = UserDefaults.standard.object(forKey: "locator.trackPoints") as? Bool ?? true {
        didSet { UserDefaults.standard.set(trackPoints, forKey: "locator.trackPoints"); refreshNearby() }
    }
    private var work: Task<Void, Never>?
    private var generation = UUID()
    private var socket: URLSessionWebSocketTask?
    private weak var trackedMap: MapState?
    private var latest: Position?
    private var profile = "default"
    private var resumeMode: Bool?
    private var subregion: String?
    private struct Rules: Decodable {
        struct Scope: Decodable { let include: Set<String>; let exclude: Set<String> }
        let scopes: [String: Scope]; let heights: [String: Double]; let sceneSubregions: [String: String]
        static let bundled: Rules = {
            guard let url = Bundle.main.url(forResource: "locator-rules", withExtension: "json", subdirectory: "Assets"),
                  let data = try? Data(contentsOf: url), let value = try? JSONDecoder().decode(Rules.self, from: data) else {
                preconditionFailure("Missing locator rules; run scripts/sync-locator-rules.mjs")
            }
            return value
        }()
    }
    func detach() {
        guard active else { return }
        following = false; trackedMap?.locatorDetached = true
    }
    func resumeFollowing(map: MapState) {
        guard let lastPosition else { return }
        following = true; map.locatorDetached = false
        map.focus(x: lastPosition.x, y: lastPosition.y, region: lastPosition.region)
    }
    func stop(map: MapState, preservePosition: Bool = false) {
        resumeMode = preservePosition ? following : nil
        generation = UUID(); active = false; connected = false
        work?.cancel(); work = nil
        socket?.cancel(with: .goingAway, reason: nil); socket = nil
        nearbyPointIDs = []; map.locatorNearbyIDs = []
        if !preservePosition {
            latest = nil; lastPosition = nil; lastUpdated = nil; map.playerPosition = nil
            map.locatorDetached = false; following = false; error = nil
        }
    }
    func start(map: MapState, account: AccountState) {
        guard !active, let uid = account.user?.uid else { return }
        active = true; error = nil; trackedMap = map
        following = resumeMode ?? centerOnPosition; resumeMode = nil; map.locatorDetached = !following
        let request = UUID(), owner = account.sessionID
        generation = request
        work = Task { [weak self] in
            guard let self else { return }
            @MainActor func valid() -> Bool { !Task.isCancelled && generation == request && account.sessionID == owner && account.user?.uid == uid }
            var attempts = 0
            while valid() {
                do {
                    let initial: Envelope = try await account.withSession(expected: owner) {
                        try await OEMAPI.request("locator/position", query: [URLQueryItem(name: "socket_ticket", value: "1")])
                    }
                    guard valid() else { break }
                    if let failure = initial.error { throw failure }
                    if let position = initial.data { update(position, map: map) }
                    var components = URLComponents(url: OEMAPI.base.appendingPathComponent("locator/position-stream"), resolvingAgainstBaseURL: false)!
                    components.scheme = components.scheme == "https" ? "wss" : "ws"
                    guard let ticket = initial.socketTicket, !ticket.isEmpty else { throw OEMAPI.Failure(message: "app.locator.ticket") }
                    components.queryItems = [URLQueryItem(name: "ticket", value: ticket)]
                    let authenticated = try await account.withSession(expected: owner) {
                        await OEMAPI.authenticatedRequest(url: components.url!)
                    }
                    guard valid() else { break }
                    let connection = OEMAPI.session.webSocketTask(with: authenticated)
                    socket = connection; connection.resume()
                    defer { connection.cancel(with: .goingAway, reason: nil) }
                    while valid() {
                        let message = try await connection.receive()
                        guard valid() else { break }
                        let data: Data
                        switch message {
                        case .data(let value): data = value
                        case .string(let value):
                            if value.hasPrefix("OEMping") { continue }
                            data = Data(value.utf8)
                        @unknown default: continue
                        }
                        let envelope = try JSONDecoder().decode(Envelope.self, from: data)
                        if let error = envelope.error { throw error }
                        if let position = envelope.data { attempts = 0; update(position, map: map) }
                    }
                } catch {
                    guard valid() else { break }
                    connected = false; self.error = error.localizedDescription
                    nearbyPointIDs = []; map.locatorNearbyIDs = []
                    socket?.cancel(with: .goingAway, reason: nil); socket = nil
                    if let failure = error as? OEMAPI.Failure, [401,403].contains(failure.status ?? 0) { break }
                    attempts += 1
                    do { try await Task.sleep(for: .seconds(min(30, Double(attempts * 5)))) } catch { break }
                }
            }
            guard generation == request else { return }
            connected = false; active = false
            if account.sessionID != owner { stop(map: map) }
        }
    }
    func refreshNearby() {
        guard let map = trackedMap else { return }
        guard trackPoints, connected, let position = latest, lastPosition?.region == map.region else {
            nearbyPointIDs = []; map.locatorNearbyIDs = []; return
        }
        let rules = Rules.bundled
        let selected = (scopes.isEmpty ? Set(["balanced"]) : scopes).compactMap { rules.scopes[$0] }
        let candidates = (map.catalog.points[map.region] ?? []).filter { point in
            guard !map.isCollected(point), subregion == nil || point.subregion == subregion,
                  selected.contains(where: { $0.include.contains(point.type) }),
                  !selected.allSatisfy({ $0.exclude.contains(point.type) }),
                  let height = rules.heights[point.id] else { return false }
            let key = point.subregion == "WL_9" ? (point.id.hasPrefix("463") ? "WL4" : "WL") : profile
            let transform = Calibration.bundled.transforms[key] ?? Calibration.bundled.transforms["default"]!
            let x = (point.x - transform.offsetX) / transform.scaleX
            let z = (-point.y - transform.offsetZ) / transform.scaleZ
            let gameX = transform.rotateClockwise90 == true ? -z : x
            let gameZ = transform.rotateClockwise90 == true ? x : z
            return abs(gameX - position.pos.x) < 20 && abs(gameZ - position.pos.z) < 20 && abs(height - position.pos.y) < 6
        }
        nearbyPointIDs = Set(candidates.map(\.id)); map.locatorNearbyIDs = nearbyPointIDs
    }
    private func update(_ position: Position, map: MapState) {
        guard position.isOnline else { connected = false; error = "app.locator.offline"; nearbyPointIDs = []; map.locatorNearbyIDs = []; return }
        let config = Calibration.bundled
        let mapID = position.mapId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let level = position.levelId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let prefixes = [("map01", "VL"), ("map02", "WL"), ("base01", "DJ"), ("dung01", "ES")]
        let profile: String
        if mapID.isEmpty && level.isEmpty { profile = "ES" }
        else if level == "map02_lv010" || mapID == "map02_lv010" { profile = "WL10" }
        else if ["indie_dg005", "indie_dg007", "indie_dg016"].contains(level) { profile = config.mapProfiles[level]! }
        else if let known = config.mapProfiles[mapID] { profile = known }
        else { profile = prefixes.first { mapID.hasPrefix($0.0) || level.hasPrefix($0.0) }?.1 ?? "default" }
        let transform = config.transforms[profile] ?? config.transforms["default"]!
        let region = mapID.isEmpty && level.isEmpty ? map.region : config.mapRegions[mapID] ?? config.profileRegions[profile] ?? map.region
        let gameX = transform.rotateClockwise90 == true ? position.pos.z : position.pos.x
        let gameZ = transform.rotateClockwise90 == true ? -position.pos.x : position.pos.z
        let x = gameX * transform.scaleX + transform.offsetX
        let y = -(gameZ * transform.scaleZ + transform.offsetZ)
        latest = position; self.profile = profile
        subregion = map.catalog.regions[region]?.subregions?.first(where: { $0.lowercased() == level })
            ?? map.catalog.regions[region]?.subregions?.first(where: { $0.lowercased() == mapID })
            ?? Rules.bundled.sceneSubregions[level] ?? Rules.bundled.sceneSubregions[mapID]
        map.playerPosition = MapState.CameraTarget(x: x, y: y, region: region)
        lastPosition = map.playerPosition; lastUpdated = Date()
        if following { map.focus(x: x, y: y, region: region) }
        connected = true
        error = nil
        refreshNearby()
    }
}

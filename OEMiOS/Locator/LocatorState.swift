import Foundation
import Observation
import QuartzCore

extension OEMAPI {
    struct BindingSummary: Decodable {
        let bound: Bool
        let enabled: Bool
        let roleId: String?
        let serverId: Int?
        let nickname: String?
        let serverName: String?
        var provider: String?
        var bindingVersion: Int?

        var active: Bool {
            bound && enabled && roleId?.isEmpty == false && (serverId ?? 0) > 0 &&
                (provider == nil || provider == "skland" || provider == "skport") &&
                (bindingVersion.map { (1...9_007_199_254_740_991).contains($0) } ?? true)
        }

        func matches(_ other: Self) -> Bool {
            bound == other.bound && enabled == other.enabled && provider == other.provider &&
                serverId == other.serverId && roleId == other.roleId && bindingVersion == other.bindingVersion
        }
    }
    struct BindingResponse: Decodable { let binding: BindingSummary }
    struct PolicyTarget: Encodable {
        let provider: String?
        let serverId: Int
        let roleId: String
        let bindingVersion: Int?
    }
    struct Role: Decodable, Identifiable {
        let serverId: Int
        let roleId: String
        let nickname: String
        let serverName: String
        var serverType: String?
        let level: Int
        let isDefault: Bool
        var id: String { "\(serverId):\(roleId)" }
    }
    struct ExchangeRoles: Decodable { let flowId: String; let roles: [Role] }
    struct BindRole: Encodable { let flowId: String; let serverId: Int; let roleId: String; let expectedUid: String }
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
        let binding: OEMAPI.BindingSummary?

        func validate(_ expected: OEMAPI.BindingSummary, stream: Bool = false) throws {
            if let error { throw error }
            // A ticket pins the stream. Older HTTP responses may omit binding
            // only when the request itself already pinned the selection.
            if let binding {
                guard binding.matches(expected) else { throw BindingChanged() }
            } else if !stream && expected.bindingVersion == nil {
                throw BindingChanged()
            }
        }
    }
    struct BindingChanged: Error {}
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
    private(set) var binding: LocatorBinding?
    private(set) var bindingSummary: OEMAPI.BindingSummary?
    private(set) var bindingRevision = 0
    private(set) var packet: LocatorPacket?
    private(set) var previousPacket: LocatorPacket?
    private(set) var viewMode: LocatorViewMode = .off
    private(set) var detachAnchor: LocatorPacket?
    private(set) var returnIntent: UInt64?
    private var returnID: UInt64 = 0
    private var trackerReturnID: UInt64 = 0
    private var sequence: UInt64 = 0
    private var interruptedPair = false
    var locatorSync = false
    var ownsRegionNavigation = false
    var wantsRegionNavigation: Bool {
        active && connected && (returnIntent != nil || ((locatorSync || centerOnPosition) && viewMode == .tracking))
    }
    private var orbits = [LocatorBinding: LayerTrackerPreference]()
    var orbitPreference: LayerTrackerPreference? {
        get { binding.flatMap { orbits[$0] } }
        set { if let binding { orbits[binding] = newValue } }
    }
    var trackerView: LayerTrackerViewState {
        #if DEBUG
        let centered = fixtureBinding != nil || centerOnPosition
        #else
        let centered = centerOnPosition
        #endif
        return LayerTrackerViewState(mode: viewMode, follow: active && (locatorSync || centerOnPosition) && viewMode == .tracking,
                                     centered: centered, returnID: trackerReturnID, binding: binding, preference: orbitPreference)
    }
    @ObservationIgnored private var confirmation: Task<Void, Never>?
    private var confirmationSequence: UInt64?
    private weak var account: AccountState?
    private(set) var connected = false
    private(set) var following = false
    private(set) var lastPosition: MapState.CameraTarget?
    private(set) var nearbyPointIDs = Set<String>()
    var error: String?
    private let defaults: UserDefaults
    var centerOnPosition: Bool {
        didSet { defaults.set(centerOnPosition, forKey: "locator.center"); following = centerOnPosition; trackedMap?.locatorDetached = active && !following }
    }
    var scopes: Set<String> {
        didSet { defaults.set(Array(scopes), forKey: "locator.scopes"); refreshNearby() }
    }
    var trackPoints: Bool {
        didSet { defaults.set(trackPoints, forKey: "locator.trackPoints"); refreshNearby() }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        centerOnPosition = defaults.bool(forKey: "locator.center")
        scopes = Set(defaults.stringArray(forKey: "locator.scopes") ?? ["balanced"])
        trackPoints = defaults.object(forKey: "locator.trackPoints") as? Bool ?? true
    }
    private var work: Task<Void, Never>?
    private var generation = UUID()
    private var socket: URLSessionWebSocketTask?
    private weak var trackedMap: MapState?
    private var latest: Position?
    private var profile = "default"
    private var resumeMode: Bool?
    private var subregion: String?
    struct Rules: Decodable {
        struct Scope: Decodable { let include: Set<String>; let exclude: Set<String> }
        let geometry: [String: LayerLocatorGeometry]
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
        viewMode = .detached
        detachAnchor = packet
        returnIntent = nil
        cancelConfirmation()
    }
    func resumeFollowing(map: MapState) {
        guard active else { return }
        following = true; map.locatorDetached = false
        viewMode = .tracking
        detachAnchor = nil
        if ownsRegionNavigation {
            returnID += 1
            returnIntent = returnID
            trackerReturnID = returnID
        } else if let lastPosition {
            map.focus(x: lastPosition.x, y: lastPosition.y, region: lastPosition.region)
        }
    }
    func finishReturn(_ expected: UInt64?) {
        if returnIntent == expected { returnIntent = nil }
    }

    func updateBinding(_ summary: OEMAPI.BindingSummary, map: MapState, account: AccountState) {
        if let binding, identity(summary, account: account) != binding { stop(map: map) }
        else if bindingSummary?.matches(summary) != true { bindingRevision += 1 }
        bindingSummary = summary
    }

    func readBinding(map: MapState, account: AccountState) async -> OEMAPI.BindingSummary? {
        try? await refreshBinding(map: map, account: account)
    }

    func refreshBinding(map: MapState, account: AccountState) async throws -> OEMAPI.BindingSummary {
        let owner = account.sessionID
        let revision = bindingRevision
        guard let uid = account.user?.uid else { throw CancellationError() }
        let response: OEMAPI.BindingResponse = try await account.withSession(expected: owner) {
            try await OEMAPI.request("binding/v1/endfield/status", expectedUid: uid)
        }
        guard !Task.isCancelled, account.sessionID == owner, account.user?.uid == uid else { throw CancellationError() }
        guard bindingRevision == revision else { throw BindingChanged() }
        updateBinding(response.binding, map: map, account: account)
        return response.binding
    }

    private func identity(_ summary: OEMAPI.BindingSummary, account: AccountState) -> LocatorBinding? {
        guard summary.active, let uid = account.user?.uid, let role = summary.roleId, let server = summary.serverId else { return nil }
        return LocatorBinding(sessionID: account.sessionID, uid: uid, role: role, server: server, endpoint: OEMAPI.base,
                              provider: summary.provider, bindingVersion: summary.bindingVersion)
    }

    func isCurrent(_ identity: LocatorBinding) -> Bool {
        guard binding == identity else { return false }
        #if DEBUG
        if fixtureBinding == identity { return true }
        #endif
        guard let account, let bindingSummary else { return false }
        return self.identity(bindingSummary, account: account) == identity
    }

    func cancelConfirmation() {
        confirmation?.cancel()
        confirmation = nil
    }

    private func position(for identity: LocatorBinding, account: AccountState, ticket: Bool) async throws -> Envelope {
        var query = [URLQueryItem(name: "binding", value: "1")]
        if ticket { query.append(URLQueryItem(name: "socket_ticket", value: "1")) }
        if let version = identity.bindingVersion {
            query.append(URLQueryItem(name: "expectedBindingVersion", value: String(version)))
        }
        return try await account.withSession(expected: identity.sessionID) {
            try await OEMAPI.request("locator/position", query: query, expectedUid: identity.uid)
        }
    }

    // An error from any of the three position reads can invalidate the whole stream.
    private func shouldRetry(_ failure: Error, map: MapState, account: AccountState) -> Bool {
        let api = failure as? OEMAPI.Failure
        let code = api?.code
        if failure is BindingChanged || code == "ENDFIELD_BINDING_MISMATCH" || code == "ENDFIELD_BINDING_VERSION_CONFLICT" {
            let previous = binding
            stop(map: map)
            error = "locator.roles.changed"
            let request = generation
            work = Task { [weak self] in
                guard let self, generation == request, account.sessionID == previous?.sessionID,
                      account.user?.uid == previous?.uid,
                      let next = await readBinding(map: map, account: account), generation == request,
                      next.active, identity(next, account: account) != previous else { return }
                start(map: map, account: account, summary: next)
            }
            return false
        }
        var feedback = failure.localizedDescription
        let retry: Bool
        if let reason = api?.details?.upstreamCode, [19001, 19002, 10000, 10002].contains(reason) {
            feedback = "locator.errors.\(reason)"
            retry = reason == 10000
        } else {
            switch code {
            case "ENDFIELD_POSITION_UNAVAILABLE": retry = true
            case "ENDFIELD_BINDING_DISABLED", "ENDFIELD_BINDING_NOT_FOUND", "ENDFIELD_BINDING_ACCOUNT_MISMATCH":
                retry = false
            case "ENDFIELD_CREDENTIAL_REJECTED":
                feedback = "locator.errors.10002"
                retry = false
            default: retry = ![401, 403].contains(api?.status ?? 0)
            }
        }
        if !retry { stop(map: map) }
        error = feedback
        return retry
    }

    func confirm(_ packet: LocatorPacket, isLive: @escaping @MainActor () -> Bool) {
        guard confirmationSequence != packet.sequence, isCurrent(packet.binding), let bindingSummary,
              let account, let map = trackedMap else { return }
        confirmationSequence = packet.sequence
        cancelConfirmation()
        let request = generation
        confirmation = Task { [weak self] in
            guard let self else { return }
            @MainActor func live() -> Bool {
                !Task.isCancelled && active && generation == request && isCurrent(packet.binding) &&
                self.packet?.sequence == packet.sequence && wantsRegionNavigation && isLive()
            }
            let delay = max(0, packet.receivedAtMs + 2750 - CACurrentMediaTime() * 1000)
            do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
            for attempt in 0...3 {
                guard live() else { return }
                do {
                    let response = try await position(for: packet.binding, account: account, ticket: false)
                    guard live() else { return }
                    try response.validate(bindingSummary)
                    if let position = response.data { accept(position, binding: packet.binding, map: map) }
                    return
                } catch {
                    guard live(), shouldRetry(error, map: map, account: account), attempt < 3 else { return }
                    if let failure = error as? OEMAPI.Failure, let status = failure.status, status < 500,
                       failure.code != "ENDFIELD_POSITION_UNAVAILABLE" { return }
                    do { try await Task.sleep(for: .seconds(1 << attempt)) } catch { return }
                }
            }
        }
    }

    func stop(map: MapState, preservePosition: Bool = false) {
        resumeMode = preservePosition ? following : nil
        generation = UUID(); active = false; connected = false
        work?.cancel(); work = nil
        socket?.cancel(with: .goingAway, reason: nil); socket = nil
        cancelConfirmation()
        returnIntent = nil
        nearbyPointIDs = []; map.locatorNearbyIDs = []
        if !preservePosition {
            binding = nil
            bindingSummary = nil
            bindingRevision += 1
            packet = nil; previousPacket = nil; detachAnchor = nil
            viewMode = .off; locatorSync = false; trackerReturnID = 0
            #if DEBUG
            fixtureBinding = nil
            #endif
            latest = nil; lastPosition = nil; map.playerPosition = nil
            map.locatorDetached = false; following = false; error = nil
        }
    }
    func start(map: MapState, account: AccountState, summary: OEMAPI.BindingSummary) {
        guard let identity = identity(summary, account: account) else { return }
        updateBinding(summary, map: map, account: account)
        guard !active else { return }
        let resuming = binding == identity && resumeMode != nil
        if !resuming {
            interruptedPair = false
            packet = nil; previousPacket = nil; detachAnchor = nil
            viewMode = .tracking
            locatorSync = true
        }
        binding = identity
        self.account = account
        active = true; error = nil; trackedMap = map
        following = resumeMode ?? centerOnPosition; resumeMode = nil; map.locatorDetached = !following
        let request = UUID(), owner = identity.sessionID
        generation = request
        work = Task { [weak self] in
            guard let self else { return }
            @MainActor func valid() -> Bool { !Task.isCancelled && generation == request && isCurrent(identity) }
            var attempts = 0
            while valid() {
                do {
                    let initial = try await position(for: identity, account: account, ticket: true)
                    guard valid() else { break }
                    try initial.validate(summary)
                    if let position = initial.data { accept(position, binding: identity, map: map) }
                    var components = URLComponents(url: OEMAPI.base.appendingPathComponent("locator/position-stream"), resolvingAgainstBaseURL: false)!
                    components.scheme = components.scheme == "https" ? "wss" : "ws"
                    guard let ticket = initial.socketTicket, !ticket.isEmpty else { throw OEMAPI.Failure(message: "app.locator.ticket") }
                    components.queryItems = [URLQueryItem(name: "ticket", value: ticket), URLQueryItem(name: "binding", value: "1")]
                    let authenticated = try await account.withSession(expected: owner) {
                        try await OEMAPI.authenticatedRequest(url: components.url!)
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
                        try envelope.validate(summary, stream: true)
                        if let position = envelope.data { attempts = 0; accept(position, binding: identity, map: map) }
                    }
                } catch {
                    guard valid(), shouldRetry(error, map: map, account: account) else { break }
                    connected = false; interruptedPair = true; previousPacket = nil
                    cancelConfirmation()
                    nearbyPointIDs = []; map.locatorNearbyIDs = []
                    socket?.cancel(with: .goingAway, reason: nil); socket = nil
                    attempts += 1
                    do { try await Task.sleep(for: .seconds(min(30, Double(attempts * 5)))) } catch { break }
                }
            }
            guard generation == request else { return }
            stop(map: map)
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
    private func accept(_ position: Position, binding identity: LocatorBinding, map: MapState,
                        receivedAtMs: Double = CACurrentMediaTime() * 1000) {
        guard active, isCurrent(identity) else { return }
        guard position.isOnline else {
            interruptedPair = true
            previousPacket = nil
            cancelConfirmation()
            connected = false; error = "app.locator.offline"; nearbyPointIDs = []; map.locatorNearbyIDs = []
            return
        }
        guard [position.pos.x, position.pos.y, position.pos.z].allSatisfy({ Float($0).isFinite }) else {
            interruptedPair = true
            previousPacket = nil
            cancelConfirmation()
            return
        }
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
        guard x.isFinite, y.isFinite else {
            interruptedPair = true
            previousPacket = nil
            cancelConfirmation()
            return
        }
        latest = position; self.profile = profile
        subregion = map.catalog.regions[region]?.subregions?.first(where: { $0.lowercased() == level })
            ?? map.catalog.regions[region]?.subregions?.first(where: { $0.lowercased() == mapID })
            ?? Rules.bundled.sceneSubregions[level] ?? Rules.bundled.sceneSubregions[mapID]
        map.playerPosition = MapState.CameraTarget(x: x, y: y, region: region)
        lastPosition = map.playerPosition
        sequence += 1
        let accepted = LocatorPacket(position: [position.pos.x, position.pos.y, position.pos.z],
            levelId: level, mapId: mapID, lat: -y, lng: x, profile: profile,
            regionKey: mapID.isEmpty && level.isEmpty ? nil : region, subregion: subregion,
            sequence: sequence, receivedAtMs: receivedAtMs, binding: identity)
        cancelConfirmation()
        previousPacket = interruptedPair ? nil : packet
        interruptedPair = false
        packet = accepted
        if viewMode == .detached, centerOnPosition {
            let changedScene = detachAnchor.map {
                accepted.regionKey != nil && (level.isEmpty ? mapID : level) != ($0.levelId.isEmpty ? $0.mapId : $0.levelId)
            } ?? false
            let changedArea = subregion != nil && subregion != detachAnchor?.subregion &&
                subregion == previousPacket?.subregion && mapID == previousPacket?.mapId && level == previousPacket?.levelId
            let moved = detachAnchor.map {
                let delta = accepted.position - $0.position
                return hypot(delta.x, delta.z) >= 0.20 - 1e-9 || abs(delta.y) >= 0.40 - 1e-9
            } ?? false
            if !ownsRegionNavigation || changedScene || changedArea || moved {
                viewMode = .tracking; detachAnchor = nil; following = true; map.locatorDetached = false
            }
        }
        if viewMode == .detached, detachAnchor == nil { detachAnchor = accepted }
        if following && !ownsRegionNavigation { map.focus(x: x, y: y, region: region) }
        connected = true
        error = nil
        refreshNearby()
    }
    #if DEBUG
    private var fixtureBinding: LocatorBinding?

    func startFixture(map: MapState) {
        stop(map: map)
        let identity = LocatorBinding(sessionID: UUID(), uid: "fixture", role: "fixture", server: 0, endpoint: OEMAPI.base)
        fixtureBinding = identity
        binding = identity
        active = true
        trackedMap = map
        viewMode = .tracking
        locatorSync = true
    }

    func acceptFixture(_ position: Position, map: MapState, receivedAtMs: Double = CACurrentMediaTime() * 1000) {
        guard let fixtureBinding else { return }
        accept(position, binding: fixtureBinding, map: map, receivedAtMs: receivedAtMs)
    }
    #endif
}

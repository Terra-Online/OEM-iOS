import Foundation

enum LocatorViewMode: Equatable, Sendable { case off, tracking, detached }

struct LocatorBinding: Equatable, Hashable, Sendable {
    let sessionID: UUID
    let uid, role: String
    let server: Int
    let endpoint: URL
    var provider: String? = nil
    var bindingVersion: Int? = nil
}

struct LocatorPacket: Equatable, Sendable {
    let position: SIMD3<Double>
    let levelId, mapId: String
    let lat, lng: Double
    let profile: String
    let regionKey, subregion: String?
    let sequence: UInt64
    let receivedAtMs: Double
    let binding: LocatorBinding

    func sample(level: String) -> TrackerSample {
        let point = SIMD3<Float>(position)
        return TrackerSample(level: level,
            position: level == "base01_lv001" ? [-point.z, point.y, point.x] : point,
            sequence: sequence, receivedAtMs: receivedAtMs)
    }
}

struct LayerDestination: Equatable, Sendable {
    let level, regionKey, subregion: String

    init(level: String, regionKey: String, subregion: String) {
        self.level = level
        self.regionKey = regionKey
        self.subregion = subregion
    }

    init(_ entry: LayerSceneEntry) { self.init(level: entry.level, regionKey: entry.regionKey, subregion: entry.subregion) }
    init(_ scene: LayerSceneData) { self.init(level: scene.level, regionKey: scene.regionKey, subregion: scene.subregion) }
}

struct TrackerSample: Equatable, Sendable {
    let level: String
    let position: SIMD3<Float>
    let sequence: UInt64
    let receivedAtMs: Double
}

enum LayerLocatorTarget: Equatable, Sendable {
    case layers(LayerDestination, exact: Bool)
    case planar(region: String)
    case unresolved
}

struct LayerLocatorGeometry: Decodable, Sendable {
    struct Area: Decodable, Sendable {
        let id, name: String
        let polygon: [[[Double]]]?
        let bounds: [[Double]]?

        private func contains(_ ring: [[Double]], x: Double, y: Double) -> Bool {
            guard var a = ring.last else { return false }
            var inside = false
            for b in ring {
                let dx = b[0] - a[0], dy = b[1] - a[1]
                let cross = (x - a[0]) * dy - (y - a[1]) * dx
                let tolerance = 1e-7
                if abs(cross) <= tolerance,
                   x >= min(a[0], b[0]) - tolerance, x <= max(a[0], b[0]) + tolerance,
                   y >= min(a[1], b[1]) - tolerance, y <= max(a[1], b[1]) + tolerance { return true }
                if (a[1] > y) != (b[1] > y), x < dx * (y - a[1]) / dy + a[0] { inside.toggle() }
                a = b
            }
            return inside
        }

        func clearance(x: Double, y: Double) -> Double? {
            if let polygon, let exterior = polygon.first {
                guard contains(exterior, x: x, y: y),
                      !polygon.dropFirst().contains(where: { contains($0, x: x, y: y) }) else { return nil }
                var distance = Double.infinity
                for ring in polygon {
                    guard var a = ring.last else { continue }
                    for b in ring {
                        let dx = b[0] - a[0], dy = b[1] - a[1]
                        let length = dx * dx + dy * dy
                        let t = length > 0 ? max(0, min(1, ((x - a[0]) * dx + (y - a[1]) * dy) / length)) : 0
                        let px = x - a[0] - t * dx, py = y - a[1] - t * dy
                        distance = min(distance, px * px + py * py)
                        a = b
                    }
                }
                return distance
            }
            guard let bounds, bounds.count >= 2 else { return nil }
            let a = bounds[0], b = bounds[1]
            guard x >= min(a[0], b[0]), x <= max(a[0], b[0]),
                  y >= min(a[1], b[1]), y <= max(a[1], b[1]) else { return nil }
            let distance = min(abs(x - a[0]), abs(x - b[0]), abs(y - a[1]), abs(y - b[1]))
            return distance * distance
        }
    }

    let coordZoom: Int
    let subregions: [String]
    let areas: [Area]

    func subregion(lat: Double, lng: Double) -> String? {
        let scale = pow(2, Double(coordZoom))
        let polygons = areas.filter { $0.polygon?.isEmpty == false }
        let candidates = (polygons.isEmpty ? areas : polygons).compactMap { area in
            area.clearance(x: lng * scale, y: -lat * scale).map { (id: area.id, distance: $0) }
        }
        // Match Web's ranking even when some clearances differ by less than epsilon.
        let ranked = candidates.map { candidate in
            candidates.reduce(into: (candidate.id, candidate.distance, wins: 0, margin: 0.0)) { score, other in
                let delta = candidate.distance - other.distance
                guard abs(delta) > 1e-9 else { return }
                if delta > 0 { score.wins += 1 }
                score.margin += delta
            }
        }
        return ranked.sorted {
            if $0.wins != $1.wins { return $0.wins > $1.wins }
            if $0.margin != $1.margin { return $0.margin > $1.margin }
            if $0.1 != $1.1 { return $0.1 > $1.1 }
            return $0.0 < $1.0
        }.first?.0
    }
}

struct LayerLocatorResolver: Sendable {
    let destinations: [LayerDestination]
    let geometry: [String: LayerLocatorGeometry]
    let metadata: @Sendable (String) throws -> LayerSceneStore.PortalEntry?

    private static let basemaps = ["map01": "Valley_4", "map02": "Wuling", "dung01": "Weekraid_1"]
    static func isLevel(_ value: String) -> Bool {
        let suffix = value.utf8.suffix(3)
        guard suffix.count == 3, suffix.allSatisfy({ (48...57).contains($0) }) else { return false }
        return ["map01_lv", "map02_lv", "indie_dg", "dung01_wrdg", "base01_lv"].contains(String(value.dropLast(3)))
    }

    private func indexed(_ key: String) -> LayerDestination? {
        destinations.first { $0.subregion == key && geometry[$0.regionKey]?.subregions.contains(key) == true }
    }

    func outdoor(_ packet: LocatorPacket) -> LayerLocatorTarget? {
        let scene = packet.levelId.isEmpty ? packet.mapId : packet.levelId
        guard (scene == "map01" || scene == "map02"), packet.mapId.isEmpty || packet.mapId == scene,
              let region = Self.basemaps[scene] else { return nil }
        guard packet.lat.isFinite, packet.lng.isFinite else { return .unresolved }
        func destination(_ key: String?) -> LayerDestination? {
            guard let key, let entry = indexed(key), entry.regionKey == region,
                  entry.level.hasPrefix(scene + "_lv") else { return nil }
            return entry
        }
        if let entry = destination(packet.subregion) ?? destination(geometry[region]?.subregion(lat: packet.lat, lng: packet.lng)) {
            return .layers(entry, exact: false)
        }
        return .unresolved
    }

    func resolve(_ packet: LocatorPacket, current: LayerSceneStore.PortalEntry?) throws -> LayerLocatorTarget {
        try Task.checkCancellation()
        let ids = Set([packet.levelId, packet.mapId].filter { !$0.isEmpty })
        guard !ids.isEmpty, packet.lat.isFinite, packet.lng.isFinite else { return .unresolved }
        if ids.allSatisfy({ $0 == "base01" || $0 == "base01_lv001" }) {
            if let main = indexed("DJ_1"), main.level == "base01_lv001" { return .layers(main, exact: true) }
            return .planar(region: "Dijiang")
        }
        if ids.contains(where: { $0.hasPrefix("base01") }) {
            return ids.allSatisfy { $0.hasPrefix("base01") } && (ids.count == 1 || ids.contains("base01"))
                ? .planar(region: "Dijiang") : .unresolved
        }
        if let target = outdoor(packet) { return target }

        let levels = ids.filter(Self.isLevel)
        let basemaps = ids.filter { Self.basemaps[$0] != nil }
        guard levels.count <= 1, basemaps.count <= 1, levels.count + basemaps.count == ids.count else { return .unresolved }
        if let level = levels.first {
            let known = destinations.first { $0.level == level }
            let entry = try known ?? portalDestination(level, hint: packet.subregion, current: current)
            guard let entry, basemaps.first.flatMap({ Self.basemaps[$0] }) ?? entry.regionKey == entry.regionKey else { return .unresolved }
            return .layers(entry, exact: true)
        }
        if basemaps.first == "dung01", let entry = indexed("ES_1"), entry.level == "dung01_wrdg001" {
            return .layers(entry, exact: true)
        }
        return .unresolved
    }

    private func portalDestination(_ level: String, hint: String?, current: LayerSceneStore.PortalEntry?) throws -> LayerDestination? {
        func edges(_ entry: LayerSceneStore.PortalEntry) -> [String] {
            entry.portals.filter {
                $0.subregion == entry.subregion && $0.regionKey == entry.regionKey && Self.isLevel($0.target)
            }.map(\.target)
        }
        if let current, indexed(current.subregion)?.regionKey == current.regionKey,
           hint == nil || hint == current.subregion, current.level == level || edges(current).contains(level) {
            return LayerDestination(level: level, regionKey: current.regionKey, subregion: current.subregion)
        }
        guard let key = try hint ?? metadata(level)?.subregion, let start = indexed(key) else { return nil }
        var visited = Set([start.level])
        var pending = [start.level]
        while let next = pending.popLast() {
            try Task.checkCancellation()
            let entry = try current?.level == next ? current : metadata(next)
            guard let entry, entry.subregion == start.subregion, entry.regionKey == start.regionKey else { continue }
            for edge in edges(entry) {
                if edge == level { return LayerDestination(level: level, regionKey: start.regionKey, subregion: start.subregion) }
                if visited.insert(edge).inserted { pending.append(edge) }
            }
        }
        return nil
    }

    func confirms(_ previous: LocatorPacket?, destination: LayerDestination, current: LocatorPacket) -> Bool {
        guard let previous, previous.binding == current.binding, previous.sequence + 1 == current.sequence,
              case .layers(let preceding, _) = outdoor(previous) else { return false }
        return preceding == destination
    }
}

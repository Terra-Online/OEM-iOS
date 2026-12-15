import Foundation
import simd

struct LayerFloor: Decodable, Sendable {
    let id, number: Int
    let names: [String: String]
}

struct LayerAnchor: Decodable, Sendable {
    let position: SIMD3<Float>
    let floor: Int
}

struct LayerLabel: Decodable, Sendable {
    let id: String
    let position: SIMD3<Float>
    let floor: Int
    let names: [String: String]
    let site: String?
}

struct LayerPortal: Decodable, Sendable {
    let id, target, subregion, regionKey: String
    let position, arrival: SIMD3<Float>
    let bearing: SIMD2<Float>
    let floor: Int
    let names: [String: String]
}

struct LayerSurfaceIndices: Decodable, Sendable {
    fileprivate let indicesData: LayerValues<UInt32>
    var indices: [UInt32] { indicesData.array }
    let deck: Bool?
    private enum CodingKeys: String, CodingKey {
        case deck
        case indicesData = "indices"
    }
}

struct LayerConnection: Decodable, Sendable {
    let id, kind: String
    fileprivate let positionsData: LayerValues<SIMD3<Float>>
    var positions: [SIMD3<Float>] { positionsData.array }
    let floors: [Int]
    let apex: Float?
    let surface: LayerSurfaceIndices?
    private enum CodingKeys: String, CodingKey {
        case id, kind, floors, apex, surface
        case positionsData = "positions"
    }
}

struct LayerLandmarkStyle: Decodable, Sendable {
    let start, count: Int
    let color: Int?
    let opacity: Float?
}

struct LayerRotorMotion: Decodable, Sendable {
    let frameRate: Float
    let angles: [Float]
}

struct LayerRotor: Decodable, Sendable {
    let pivot, axis: SIMD3<Float>
    let speed: Float
    let motion: LayerRotorMotion?
}

struct LayerMechanism: Decodable, Sendable {
    let id, kind: String
    let floors: [Int]
    fileprivate let pathData: LayerValues<SIMD3<Float>>?
    var path: [SIMD3<Float>]? { pathData?.array }
    let center, axis: SIMD3<Float>?
    let radius, halfWidth, period, sign, rate: Float?
    let turns: Bool?
    let mode: String?
    fileprivate let verticesData: LayerValues<Float>?
    var vertices: [Float]? { verticesData?.array }
    fileprivate let indicesData: LayerValues<UInt32>?
    var indices: [UInt32]? { indicesData?.array }
    let body: Body?

    struct Body: Decodable, Sendable {
        let model: String
        let scale, rotation: SIMD3<Float>
    }
    private enum CodingKeys: String, CodingKey {
        case id, kind, floors, center, axis, radius, halfWidth, period, sign, rate, turns, mode, body
        case pathData = "path"
        case verticesData = "vertices"
        case indicesData = "indices"
    }
}

struct LayerRockModel: Decodable, Sendable {
    fileprivate let verticesData: LayerValues<Float>
    var vertices: [Float] { verticesData.array }
    fileprivate let normalsData: LayerValues<Float>
    var normals: [Float] { normalsData.array }
    fileprivate let indicesData: LayerValues<UInt32>
    var indices: [UInt32] { indicesData.array }
    private enum CodingKeys: String, CodingKey {
        case verticesData = "vertices"
        case normalsData = "normals"
        case indicesData = "indices"
    }
}

struct LayerDialMaterial: Decodable, Sendable {
    struct Texture: Decodable, Sendable {
        let file: String
        let scale, offset: SIMD2<Float>
    }
    let keywords: [String]
    let colors: [String: SIMD4<Float>]
    let floats: [String: Float]
    let textures: [String: Texture]
}

// A regular file from the read-only app bundle. Unmapping follows Swift ownership
// directly, including on background tasks without an Objective-C autorelease pool.
private final class LayerMappedFile: @unchecked Sendable {
    let length: Int
    let bytes: UnsafeRawPointer

    init(_ url: URL) throws {
        let fd = try url.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw CocoaError(.fileReadInvalidFileName) }
            let fd = open(path, O_RDONLY | O_CLOEXEC)
            if fd < 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            return fd
        }
        defer { close(fd) }
        var status = stat()
        guard fstat(fd, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG, status.st_size >= 0,
              let size = Int(exactly: status.st_size) else { throw CocoaError(.fileReadCorruptFile) }
        length = size
        if size == 0 {
            bytes = UnsafeRawPointer(UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 16))
        } else {
            let mapping = mmap(nil, size, PROT_READ, MAP_PRIVATE, fd, 0)
            guard mapping != MAP_FAILED, let mapping else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            bytes = UnsafeRawPointer(mapping)
        }
    }

    deinit {
        let pointer = UnsafeMutableRawPointer(mutating: bytes)
        if length > 0 { munmap(pointer, length) } else { pointer.deallocate() }
    }
}

private let layerGeometryKey = CodingUserInfoKey(rawValue: "layerGeometry")!

// Short arrays and v1 manifests use normal JSON. V2 stores long numeric fields at
// checked binary offsets, so the JSON decoder need not parse each numeric token.
private struct LayerValues<Element: Decodable & Sendable>: Decodable, Sendable {
    let array: [Element]
    private enum Keys: CodingKey { case offset, count, width }

    init(_ array: [Element]) { self.array = array }

    init(from decoder: Decoder) throws {
        guard let file = decoder.userInfo[layerGeometryKey] as? LayerMappedFile,
              let fields = try? decoder.container(keyedBy: Keys.self) else {
            array = try [Element](from: decoder)
            return
        }
        let offset = try fields.decode(Int.self, forKey: .offset)
        let count = try fields.decode(Int.self, forKey: .count)
        let width = try fields.decode(Int.self, forKey: .width)
        guard count >= 0, width == 2 || width == 4 else { throw CocoaError(.fileReadCorruptFile) }
        if Element.self == SIMD3<Float>.self {
            guard width == 4, count <= Int.max / 3 else { throw CocoaError(.fileReadCorruptFile) }
            let bytes = try LayerByteRange(file, offset: offset, count: count * 3, width: 4)
            let p = bytes.base.assumingMemoryBound(to: Float.self)
            array = (0..<count).map { i in SIMD3(p[i*3], p[i*3+1], p[i*3+2]) } as! [Element]
        } else {
            let bytes = try LayerByteRange(file, offset: offset, count: count, width: width)
            if Element.self == UInt32.self, width == 2 {
                let p = bytes.base.assumingMemoryBound(to: UInt16.self)
                array = (0..<count).map { UInt32(p[$0]) } as! [Element]
            } else {
                guard width == 4, Element.self == Float.self || Element.self == UInt32.self else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                array = Array(UnsafeBufferPointer(start: bytes.base.assumingMemoryBound(to: Element.self), count: count))
            }
        }
    }
}

private struct LayerByteRange: @unchecked Sendable {
    let owner: LayerMappedFile
    let base: UnsafeRawPointer
    let byteCount: Int

    init(_ file: LayerMappedFile, offset: Int, count: Int, width: Int) throws {
        guard offset >= 0, offset <= file.length, offset % width == 0,
              count >= 0, count <= (file.length - offset) / width else { throw CocoaError(.fileReadCorruptFile) }
        owner = file
        base = file.bytes.advanced(by: offset)
        byteCount = count * width
    }
}

struct LayerVectors: RandomAccessCollection, Sendable {
    private enum Storage: Sendable {
        case packed(LayerByteRange, SIMD3<Float>?)
        case native([SIMD3<Float>])
    }
    private let storage: Storage
    let endIndex: Int
    var startIndex: Int { 0 }

    fileprivate init(_ bytes: LayerByteRange, offset: SIMD3<Float>? = nil) {
        storage = .packed(bytes, offset)
        endIndex = bytes.byteCount / 12
    }

    init(_ values: [SIMD3<Float>]) {
        storage = .native(values)
        endIndex = values.count
    }

    // Bulk consumers can fill their final GPU buffer from either layout in one pass.
    // The native layout has SIMD padding, while the mapped layout has three floats.
    func withFloatStorage<R>(_ body: (UnsafePointer<Float>, Int, SIMD3<Float>?) throws -> R) rethrows -> R {
        switch storage {
        case .packed(let bytes, let offset):
            return try withExtendedLifetime(bytes.owner) {
                try body(bytes.base.assumingMemoryBound(to: Float.self), 3, offset)
            }
        case .native(let values):
            return try values.withUnsafeBytes { bytes in
                if let base = bytes.baseAddress {
                    return try body(base.assumingMemoryBound(to: Float.self), 4, nil)
                }
                var zero: Float = 0
                return try withUnsafePointer(to: &zero) { try body($0, 4, nil) }
            }
        }
    }

    subscript(i: Int) -> SIMD3<Float> {
        switch storage {
        case .packed(let bytes, let offset):
            precondition(i >= 0 && i < endIndex)
            let p = bytes.base.assumingMemoryBound(to: Float.self).advanced(by: i * 3)
            let v = SIMD3(p[0], p[1], p[2])
            return offset.map { v + $0 } ?? v
        case .native(let values): return values[i]
        }
    }
}

struct LayerIndices: RandomAccessCollection, Sendable {
    private enum Storage: Sendable {
        case packed(LayerByteRange)
        case native([UInt32])
    }
    private let storage: Storage
    let byteWidth: Int
    let endIndex: Int
    var startIndex: Int { 0 }

    fileprivate init(_ bytes: LayerByteRange, width: Int) {
        storage = .packed(bytes)
        byteWidth = width
        endIndex = bytes.byteCount / width
    }

    init(_ values: [UInt32]) {
        storage = .native(values)
        byteWidth = 4
        endIndex = values.count
    }

    func withUnsafeBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R {
        switch storage {
        case .packed(let bytes):
            return try withExtendedLifetime(bytes.owner) {
                try body(UnsafeRawBufferPointer(start: bytes.base, count: bytes.byteCount))
            }
        case .native(let values): return try values.withUnsafeBytes(body)
        }
    }

    // Metal accepts whole pages. The caller must retain owner until the buffer is
    // released and bind this region read-only, starting at the returned offset.
    func withMappedPages<R>(_ body: (UnsafeMutableRawPointer, Int, Int, AnyObject) throws -> R) rethrows -> R? {
        guard case .packed(let range) = storage, range.byteCount > 0 else { return nil }
        let pageSize = Int(getpagesize())
        let offset = range.owner.bytes.distance(to: range.base) % pageSize
        let start = range.base.advanced(by: -offset)
        let used = offset + range.byteCount
        let padding = (pageSize - used % pageSize) % pageSize
        guard used <= Int.max - padding else { return nil }
        return try body(UnsafeMutableRawPointer(mutating: start), used + padding, offset, range.owner)
    }

    subscript(i: Int) -> UInt32 {
        switch storage {
        case .packed(let bytes):
            precondition(i >= 0 && i < endIndex)
            if byteWidth == 2 { return UInt32(bytes.base.assumingMemoryBound(to: UInt16.self)[i]) }
            return bytes.base.assumingMemoryBound(to: UInt32.self)[i]
        case .native(let values): return values[i]
        }
    }
}

struct LayerTerrainStatistics: Decodable, Sendable {
    let renderPercentiles: SIMD2<Float>
    let floorQuantiles: SIMD3<Float>
}

struct LayerSceneMesh: Sendable {
    let positions: LayerVectors
    let indices: LayerIndices
    let floor: Int?
    var landmark: Bool { floor == nil }
    let faces: Int?
    let styles: [LayerLandmarkStyle]
    let rotor: LayerRotor?
    let material, texture: String?
    let normals: LayerVectors
    let shader: LayerDialMaterial?
    let uv: [SIMD2<Float>]
    let tint: SIMD4<Float>?
    let terrainStatistics: LayerTerrainStatistics?
    let bounds: LayerBounds?
}


extension LayerSceneMesh {
    init(positions: [SIMD3<Float>], indices: [UInt32], floor: Int?, faces: Int?, styles: [LayerLandmarkStyle],
         rotor: LayerRotor?, material: String?, texture: String?, normals: [SIMD3<Float>],
         shader: LayerDialMaterial?, uv: [SIMD2<Float>], tint: SIMD4<Float>?) {
        self.init(positions: LayerVectors(positions), indices: LayerIndices(indices), floor: floor, faces: faces,
                  styles: styles, rotor: rotor, material: material, texture: texture, normals: LayerVectors(normals),
                  shader: shader, uv: uv, tint: tint, terrainStatistics: nil, bounds: nil)
    }
}

struct LayerBounds: Decodable, Sendable {
    let min, max: SIMD3<Float>
}

struct LayerSceneEntry: Decodable, Sendable {
    let level, subregion, regionKey: String
    let names: [String: String]
    let bounds: LayerBounds
}

private struct LayerSceneManifest: Decodable {
    let level, subregion, regionKey: String
    let names: [String: String]
    let elevation: SIMD2<Float>
    let bounds: LayerBounds
    let floors: [LayerFloor]
    let local: String?
    let points: [String: LayerAnchor]?
    let labels: [LayerLabel]?
    let portals: [LayerPortal]
    let connections: [LayerConnection]
    let mechanisms: [LayerMechanism]?
    let rockFiles: [String: String]?
    let rockModels: [String: LayerRockModel]?
    let landmarkFitPoints: [SIMD3<Float>]
    let packs: [Pack]

    struct Pack: Decodable {
        let binary: String
        let batches: [Batch]
    }

    struct Batch: Decodable {
        let id, faces: Int?
        let positions, indices: Int
        let bounds: LayerBounds?
        let offsets: [Int]?
        let shaderID: Int?
        let terrainStatistics: LayerTerrainStatistics?
        let indexType: String?
        let styles: [LayerLandmarkStyle]?
        let rotor: LayerRotor?
        let material, texture: String?
        let normals: Int?
        let shader: LayerDialMaterial?
        let uv: Int?
        let tint: SIMD4<Float>?
    }
}

struct LayerSceneData: Sendable {
    let level, regionKey, subregion: String
    let names: [String: String]
    let boundsMin, boundsMax: SIMD3<Float>
    let elevation: SIMD2<Float>
    let floors: [LayerFloor]
    let points: [String: LayerAnchor]
    let labels: [LayerLabel]
    let portals: [LayerPortal]
    let connections: [LayerConnection]
    let mechanisms: [LayerMechanism]
    let rockModels: [String: LayerRockModel]
    let landmarkFitPoints: [SIMD3<Float>]
    let meshes: [LayerSceneMesh]
}

struct LayerSceneStore: Sendable {
    private struct AnchorRange: Decodable, Sendable {
        let level: String
        let start, count: Int
    }
    private struct Index: Decodable, Sendable {
        let version: Int
        let destinations, interiors: [LayerSceneEntry]
        let pointLevels: [String: String]
        let anchorRanges: [AnchorRange]?
        let geometryBytes: Int?
        let textureChannels: [String: Int]?
    }
    private struct Local: Decodable {
        let points: [String: LayerAnchor]?
        let labels: [LayerLabel]
    }
    // Scope immutable shared meshes, models and shaders to one load. After that,
    // only the scenes that actually use a resource keep its storage alive.
    private struct Resources {
        var geometry: LayerMappedFile?
        var models = [String: LayerRockModel]()
        var shaders: [LayerDialMaterial]?
    }

    private let portalCache = PortalCache()
    private let index: Index
    private let anchors: LayerMappedFile?
    let directory: URL
    var destinations: [LayerSceneEntry] { index.destinations }

    static let bundled: LayerSceneStore? = Bundle.main.resourceURL.flatMap {
        try? LayerSceneStore(directory: $0.appendingPathComponent("Assets/layers"))
    }

    init(directory: URL) throws {
        self.directory = directory
        index = try JSONDecoder().decode(Index.self, from: Data(contentsOf: directory.appendingPathComponent("index.json")))
        switch index.version {
        case 1: anchors = nil
        case 2:
            let file = try LayerMappedFile(directory.appendingPathComponent("anchors.bin"))
            guard let ranges = index.anchorRanges, let length = index.geometryBytes, length >= 0,
                  file.length % 24 == 0 else { throw CocoaError(.fileReadCorruptFile) }
            var cursor = 0
            for range in ranges {
                guard range.start == cursor, range.count >= 0, range.count <= file.length / 24 - cursor else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                cursor += range.count
            }
            guard cursor == file.length / 24 else { throw CocoaError(.fileReadCorruptFile) }
            anchors = file
        default: throw CocoaError(.fileReadCorruptFile)
        }
    }

    struct PortalEntry: Decodable, Sendable {
        struct Edge: Decodable, Sendable { let target, regionKey, subregion: String }
        let level, regionKey, subregion: String
        let portals: [Edge]

        init(_ scene: LayerSceneData) {
            level = scene.level
            regionKey = scene.regionKey
            subregion = scene.subregion
            portals = scene.portals.map { Edge(target: $0.target, regionKey: $0.regionKey, subregion: $0.subregion) }
        }
    }

    private final class CachedPortalEntry: NSObject {
        let value: PortalEntry
        init(_ value: PortalEntry) { self.value = value }
    }

    // NSCache serializes access for background destination resolution.
    private final class PortalCache: @unchecked Sendable {
        let entries = NSCache<NSString, CachedPortalEntry>()
    }

    func portalEntry(level: String) throws -> PortalEntry? {
        try Task.checkCancellation()
        if let hit = portalCache.entries.object(forKey: level as NSString) { return hit.value }
        guard let indexed = index.destinations.first(where: { $0.level == level })
                ?? index.interiors.first(where: { $0.level == level }) else { return nil }
        let entry = try decode(PortalEntry.self, level + ".json")
        guard entry.level == level, entry.regionKey == indexed.regionKey, entry.subregion == indexed.subregion else {
            throw CocoaError(.fileReadCorruptFile)
        }
        portalCache.entries.setObject(CachedPortalEntry(entry), forKey: level as NSString)
        return entry
    }

    func textureChannels(for path: String) -> Int? { index.textureChannels?[path] }

    func level(region: String, subregion: String?) -> String? {
        index.destinations.first { $0.regionKey == region && (subregion == nil || $0.subregion == subregion) }?.level
    }

    func level(pointID: String) -> String? {
        if let level = index.pointLevels[pointID] { return level }
        guard let bits = UInt64(pointID), String(bits) == pointID, let anchors else { return nil }
        for range in index.anchorRanges ?? [] where range.count > 0 {
            let rows = anchors.bytes.advanced(by: range.start * 24)
            func id(_ i: Int) -> UInt64 { rows.load(fromByteOffset: i * 24, as: UInt64.self) }
            if bits < id(0) || bits > id(range.count - 1) { continue }
            var lo = 0, hi = range.count
            while lo < hi {
                let mid = lo + (hi - lo) / 2
                if id(mid) < bits { lo = mid + 1 } else { hi = mid }
            }
            if lo < range.count, id(lo) == bits { return range.level }
        }
        return nil
    }

    private func url(_ file: String) throws -> URL {
        guard !file.isEmpty, file != ".", file != "..", !file.contains("/"), !file.contains("\0") else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        return directory.appendingPathComponent(file)
    }

    private func decode<T: Decodable>(_ type: T.Type, _ file: String, geometry: LayerMappedFile? = nil) throws -> T {
        let decoder = JSONDecoder()
        decoder.userInfo[layerGeometryKey] = geometry
        return try decoder.decode(type, from: Data(contentsOf: url(file), options: .mappedIfSafe))
    }

    func load(level: String) throws -> LayerSceneData {
        guard index.destinations.contains(where: { $0.level == level }) || index.interiors.contains(where: { $0.level == level }) else {
            throw CocoaError(.fileNoSuchFile)
        }
        var resources = Resources()
        return try read(level, regional: true, resources: &resources)
    }

    func overview(region: String) throws -> [LayerSceneData] {
        var resources = Resources()
        return try destinations.filter { $0.regionKey == region }.map { entry in
            let center = (entry.bounds.min + entry.bounds.max) * 0.5
            let delta = entry.subregion == "WL_16" ? SIMD3<Float>(575, 250, -900) - center : .zero
            return try read(entry.level, offset: delta, resources: &resources)
        }
    }

    private func read(_ name: String, regional: Bool = false, offset: SIMD3<Float> = .zero,
                      resources: inout Resources) throws -> LayerSceneData {
        try Task.checkCancellation()
        if index.version == 2 && resources.geometry == nil {
            let file = try LayerMappedFile(url("geometry.bin"))
            guard file.length == index.geometryBytes else { throw CocoaError(.fileReadCorruptFile) }
            resources.geometry = file
        }
        let info = try decode(LayerSceneManifest.self, name + ".json", geometry: resources.geometry)
        var meshes = [LayerSceneMesh]()
        for pack in info.packs {
            try Task.checkCancellation()
            let file: LayerMappedFile
            if let geometry = resources.geometry {
                guard pack.binary == "geometry.bin" else { throw CocoaError(.fileReadCorruptFile) }
                file = geometry
            } else { file = try LayerMappedFile(url(pack.binary)) }
            var cursor = 0
            for batch in pack.batches {
                let uvCount = batch.uv ?? 0, normalCount = batch.normals ?? 0
                guard batch.positions >= 0, batch.positions % 3 == 0, batch.indices >= 0, batch.indices % 3 == 0,
                      uvCount == 0 || uvCount == batch.positions / 3 * 2,
                      normalCount == 0 || normalCount == batch.positions,
                      batch.indexType == nil || batch.indexType == "u16" || batch.indexType == "u32",
                      index.version == 1 ? batch.offsets == nil : batch.offsets?.count == 4,
                      batch.offsets?.contains(where: { $0 % 4 != 0 }) != true else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                func range(_ slot: Int, _ count: Int, _ width: Int) throws -> LayerByteRange {
                    let start = batch.offsets?[slot] ?? cursor
                    let view = try LayerByteRange(file, offset: start, count: count, width: width)
                    cursor = start + view.byteCount
                    return view
                }
                let positions = LayerVectors(try range(0, batch.positions, 4), offset: offset)
                let width = batch.indexType == "u16" ? 2 : 4
                let indices = LayerIndices(try range(1, batch.indices, width), width: width)
                if index.version == 1 && width == 2 && batch.indices % 2 != 0 {
                    let pad = try LayerByteRange(file, offset: cursor, count: 1, width: 2)
                    guard pad.base.load(as: UInt16.self) == 0 else { throw CocoaError(.fileReadCorruptFile) }
                    cursor += 2
                }
                let texcoords = try range(2, uvCount, 4)
                let uv = (0..<uvCount/2).map { i in
                    let p = texcoords.base.assumingMemoryBound(to: Float.self).advanced(by: i * 2)
                    return SIMD2(p[0], p[1])
                }
                let normals = LayerVectors(try range(3, normalCount, 4))
                var shader = batch.shader
                if let id = batch.shaderID {
                    if resources.shaders == nil { resources.shaders = try decode([LayerDialMaterial].self, "dial-materials.json") }
                    guard let shaders = resources.shaders, shaders.indices.contains(id) else { throw CocoaError(.fileReadCorruptFile) }
                    shader = shaders[id]
                }
                meshes.append(LayerSceneMesh(positions: positions, indices: indices, floor: batch.id, faces: batch.faces,
                                             styles: batch.styles ?? [], rotor: batch.rotor, material: batch.material,
                                             texture: batch.texture, normals: normals, shader: shader,
                                             uv: uv,
                                             tint: batch.tint, terrainStatistics: batch.terrainStatistics,
                                             bounds: batch.bounds.map { LayerBounds(min: $0.min + offset, max: $0.max + offset) }))
            }
            if index.version == 1 && cursor != file.length { throw CocoaError(.fileReadCorruptFile) }
        }
        var points = info.points ?? [:], labels = info.labels ?? []
        if regional, let localFile = info.local {
            let local = try decode(Local.self, localFile)
            points = local.points ?? [:]
            labels = local.labels
            guard let anchors, let range = index.anchorRanges?.first(where: { $0.level == info.level }) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            points.reserveCapacity(points.count + range.count)
            for i in range.start..<range.start + range.count {
                let p = anchors.bytes.advanced(by: i * 24)
                let xyz = p.advanced(by: 8).assumingMemoryBound(to: Float.self)
                let floor = p.load(fromByteOffset: 20, as: Int32.self)
                points[String(p.load(as: UInt64.self))] = LayerAnchor(position: SIMD3(xyz[0], xyz[1], xyz[2]), floor: Int(floor))
            }
        }
        var rockModels = info.rockModels ?? [:]
        for (key, file) in info.rockFiles ?? [:] {
            if resources.models[file] == nil { resources.models[file] = try decode(LayerRockModel.self, file, geometry: resources.geometry) }
            rockModels[key] = resources.models[file]
        }
        let connections = offset == .zero ? info.connections : info.connections.map {
            LayerConnection(id: $0.id, kind: $0.kind, positionsData: LayerValues($0.positions.map { $0 + offset }),
                            floors: $0.floors, apex: $0.apex, surface: $0.surface)
        }
        if offset != .zero {
            points = points.mapValues { LayerAnchor(position: $0.position + offset, floor: $0.floor) }
            labels = labels.map { LayerLabel(id: $0.id, position: $0.position + offset, floor: $0.floor, names: $0.names, site: $0.site) }
        }
        return LayerSceneData(level: info.level, regionKey: info.regionKey, subregion: info.subregion,
                              names: info.names, boundsMin: info.bounds.min + offset, boundsMax: info.bounds.max + offset,
                              elevation: info.elevation, floors: info.floors, points: points, labels: labels,
                              portals: info.portals, connections: connections, mechanisms: info.mechanisms ?? [],
                              rockModels: rockModels, landmarkFitPoints: info.landmarkFitPoints.map { $0 + offset }, meshes: meshes)
    }
}

import CryptoKit
import Darwin
import Foundation
import simd

enum DialPackError: LocalizedError {
    case invalid(String)

    var errorDescription: String? {
        switch self { case .invalid(let detail): return "Invalid dial pack: " + detail }
    }
}

/// Keeps the file mapping alive for Metal and for CPU triangle queries.
final class DialMappedBytes: @unchecked Sendable {
    let address: UnsafeMutableRawPointer
    let count: Int
    let pageLength: Int

    init(_ url: URL, expectedCount: Int) throws {
        let file = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard file >= 0 else { throw DialPackError.invalid(url.lastPathComponent) }
        defer { close(file) }

        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              expectedCount > 0, expectedCount < 512 * 1024 * 1024,
              info.st_size == expectedCount else { throw DialPackError.invalid(url.lastPathComponent + " length") }
        let page = Int(getpagesize())
        pageLength = (expectedCount + page - 1) / page * page
        guard let mapping = mmap(nil, pageLength, PROT_READ, MAP_PRIVATE, file, 0),
              mapping != MAP_FAILED else { throw DialPackError.invalid(url.lastPathComponent + " mapping") }
        address = mapping
        count = expectedCount
    }

    deinit { munmap(address, pageLength) }

    var bytes: UnsafeRawBufferPointer { UnsafeRawBufferPointer(start: address, count: count) }

    func validate(digest: String) throws {
        var hash = SHA256()
        hash.update(bufferPointer: bytes)
        let actual = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard actual == digest else { throw DialPackError.invalid("SHA-256 mismatch") }
    }
}

struct DialScenePack: Sendable {
    static let regions: Set<String> = ["Valley_4", "Wuling", "Weekraid_1", "Dijiang"]
    static let vertexStride = 40
    static func transform(_ values: [Float]) -> simd_float4x4 {
        simd_float4x4(columns: (SIMD4(values[0...3]), SIMD4(values[4...7]), SIMD4(values[8...11]), SIMD4(values[12...15])))
    }

    private static let header: [UInt8] = [68, 73, 65, 76, 1, 0, 0, 0, 76, 69, 0, 0, 0, 0, 0, 0]

    struct Bounds: Decodable, Sendable {
        let min, max: [Float]

        var valid: Bool {
            min.count == 3 && max.count == 3 && zip(min, max).allSatisfy { $0.isFinite && $1.isFinite && $0 <= $1 }
        }
    }

    struct Area: Decodable, Sendable {
        let subregion, level: String
        let names: [String: String]
        let native: Bool
        let anchor: [Float]
        let bounds: Bounds
    }

    struct Mesh: Decodable, Sendable {
        let vertexOffset, vertexCount, indexOffset, indexCount, indexWidth: Int
        let bvhOffset, bvhCount: Int?
    }

    struct Node: Decodable, Sendable {
        struct Slot: Decodable, Sendable {
            let start, count, material: Int
        }

        let name: String
        let parent, order, renderOrder, groupOrder: Int
        let enabled, visible: Bool
        let matrix: [Float]
        let mesh: Int?
        let normalMatrix, sortCenter: [Float]?
        let negativeDeterminant: Bool?
        let pick: String?
        let slots: [Slot]?
    }

    enum Shader: String, Decodable, Sendable {
        case terrain, vfx, glitch, cross, dot, watch, hull, glow, erosion, basic
    }

    struct Material: Decodable, Sendable {
        let name: String
        let shader: Shader
        let uniforms: [String: [Float]]
        let textures: [String: Int]
        let defines: [String]
        let itemOrder: Int?
        let visible, transparent, depthTest, depthWrite, forceSinglePass: Bool
        let side, depthFunc, blending, blendSrc, blendDst, blendEquation: Int
        let blendSrcAlpha, blendDstAlpha, blendEquationAlpha: Int?
    }

    struct Texture: Decodable, Sendable {
        enum Format: String, Decodable, Sendable {
            case rgba, srgb, red, redAlpha

            var channels: Int {
                switch self { case .rgba, .srgb: 4; case .red: 1; case .redAlpha: 2 }
            }
        }

        let source, digest: String
        let width, height, levels, bytes: Int
        let format: Format
        let flipY: Bool
        let minFilter, magFilter, wrapS, wrapT: Int

        var byteCount: Int {
            var width = width, height = height
            var size = 0
            for _ in 0..<levels {
                size += width * height * format.channels
                width = max(1, width / 2)
                height = max(1, height / 2)
            }
            return size
        }
    }

    struct Track: Decodable, Sendable {
        let level, property: String
        let material: Int
        let base, active, duration: Float
    }

    struct Manifest: Decodable, Sendable {
        let version: Int
        let region, digest: String
        let bytes: Int
        let center: [Float]
        let bounds: Bounds
        let dijiangFit: [Float]?
        let areas: [Area]
        let nodes: [Node]
        let meshes: [Mesh]
        let materials: [Material]
        let textures: [Texture]
        let tracks: [Track]
    }

    private struct Index: Decodable {
        struct Entry: Decodable {
            let manifest, binary, digest, manifestDigest: String
            let bytes: Int
        }

        let version: Int
        let regions: [String: Entry]
    }

    let manifest: Manifest
    let mapping: DialMappedBytes
    private let directory: URL

    init(directory: URL, region: String) throws {
        guard Self.regions.contains(region) else { throw DialPackError.invalid("region " + region) }
        self.directory = directory
        let stem = "dial-" + region
        let decoder = JSONDecoder()
        let index = try decoder.decode(Index.self, from: Data(contentsOf: directory.appendingPathComponent("dial-index.json")))
        guard index.version == 1, let entry = index.regions[region], entry.manifest == stem + ".json",
              entry.binary == stem + ".pack" else { throw DialPackError.invalid("index entry") }
        let manifestData = try Data(contentsOf: directory.appendingPathComponent(entry.manifest), options: .mappedIfSafe)
        let manifestDigest = SHA256.hash(data: manifestData).map { String(format: "%02x", $0) }.joined()
        guard manifestDigest == entry.manifestDigest else { throw DialPackError.invalid("manifest SHA-256 mismatch") }
        manifest = try decoder.decode(Manifest.self, from: manifestData)
        guard manifest.version == 1, manifest.region == region,
              manifest.digest == entry.digest, manifest.bytes == entry.bytes else {
            throw DialPackError.invalid("manifest version or identity")
        }
        mapping = try DialMappedBytes(directory.appendingPathComponent(entry.binary), expectedCount: entry.bytes)
        try mapping.validate(digest: entry.digest)
        try validate()
    }

    func mapTexture(_ texture: Texture) throws -> DialMappedBytes {
        let file = directory.appendingPathComponent("dial-textures").appendingPathComponent(texture.digest + ".tex")
        let data = try DialMappedBytes(file, expectedCount: texture.bytes)
        try data.validate(digest: texture.digest)
        return data
    }

    private func validate() throws {
        func check(_ condition: Bool, _ detail: String) throws {
            if !condition { throw DialPackError.invalid(detail) }
        }
        func vector(_ values: [Float]?, _ count: Int) -> Bool {
            values?.count == count && values?.allSatisfy(\.isFinite) == true
        }
        var ranges: [Range<Int>] = []
        func range(_ offset: Int, _ count: Int, _ stride: Int) throws {
            try check(offset >= Self.header.count && offset <= mapping.count && offset % 4 == 0 &&
                      count > 0 && count <= (mapping.count - offset) / stride, "stream range")
            ranges.append(offset..<(offset + count * stride))
        }
        let bytes = mapping.bytes
        try check(bytes.count >= Self.header.count && bytes.prefix(Self.header.count).elementsEqual(Self.header), "binary header")
        try check(vector(manifest.center, 2) && manifest.bounds.valid, "camera fit")
        if manifest.region == "Dijiang" || manifest.dijiangFit != nil {
            try check(vector(manifest.dijiangFit, 2) && manifest.dijiangFit?.allSatisfy { $0 > 0 } == true, "Dijiang fit")
        }
        let areas = Set(manifest.areas.map(\.subregion))
        try check(!areas.isEmpty && areas.count == manifest.areas.count, "area identity")
        for area in manifest.areas {
            try check(area.bounds.valid && vector(area.anchor, 3), "area geometry")
        }

        for mesh in manifest.meshes {
            try Task.checkCancellation()
            try check(mesh.indexWidth == 2 || mesh.indexWidth == 4, "index width")
            try check(mesh.indexCount % 3 == 0, "triangle index count")
            try range(mesh.vertexOffset, mesh.vertexCount, Self.vertexStride)
            try range(mesh.indexOffset, mesh.indexCount, mesh.indexWidth)
            for index in 0..<mesh.indexCount {
                let offset = mesh.indexOffset + index * mesh.indexWidth
                let indexValue = mesh.indexWidth == 2
                    ? UInt32(UInt16(littleEndian: bytes.load(fromByteOffset: offset, as: UInt16.self)))
                    : UInt32(littleEndian: bytes.load(fromByteOffset: offset, as: UInt32.self))
                let restart: UInt32 = mesh.indexWidth == 2 ? 0xffff : 0xffffffff
                try check(indexValue != restart && indexValue < mesh.vertexCount, "primitive restart or out-of-range index")
            }
            if let offset = mesh.bvhOffset, let count = mesh.bvhCount {
                try range(offset, count, 40)
                try validateBVH(offset: offset, count: count, triangles: mesh.indexCount / 3)
            } else {
                try check(mesh.bvhOffset == nil && mesh.bvhCount == nil, "incomplete triangle bounds")
            }
        }
        var cursor = Self.header.count
        for stream in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            try check(stream.lowerBound == cursor, "overlapping streams or unreferenced bytes")
            cursor = (stream.upperBound + 3) & ~3
            try check(cursor <= bytes.count && bytes[stream.upperBound..<cursor].allSatisfy { $0 == 0 }, "stream padding")
        }
        try check(cursor == bytes.count, "trailing bytes")

        try check(Set(manifest.nodes.map(\.order)) == Set(manifest.nodes.indices), "node draw identity")
        for (id, node) in manifest.nodes.enumerated() {
            try check((id == 0 ? node.parent == -1 : (0..<id).contains(node.parent)) &&
                      vector(node.matrix, 16), "node hierarchy or transform")
            let parentVisible = id == 0 || manifest.nodes[node.parent].visible
            try check(node.visible == (parentVisible && node.enabled), "node visibility")
            guard let meshID = node.mesh else {
                try check(node.slots == nil && node.pick == nil, "meshless draw")
                continue
            }
            try check(manifest.meshes.indices.contains(meshID) && vector(node.normalMatrix, 9) &&
                      vector(node.sortCenter, 3) && node.negativeDeterminant != nil, "mesh instance")
            let mesh = manifest.meshes[meshID]
            if let pick = node.pick { try check(areas.contains(pick) && mesh.bvhCount != nil, "pick identity") }
            var end = 0
            for slot in node.slots ?? [] {
                try check(slot.start == end && (slot.start * mesh.indexWidth) % 4 == 0 &&
                          slot.count >= 0 && slot.count % 3 == 0 &&
                          slot.count <= mesh.indexCount - end && manifest.materials.indices.contains(slot.material),
                          "material slot coverage")
                end += slot.count
            }
            try check(end == mesh.indexCount, "incomplete material slots")
        }

        for texture in manifest.textures {
            try check(texture.digest.utf8.count == 64 && texture.digest.utf8.allSatisfy {
                (48...57).contains($0) || (97...102).contains($0)
            }, "texture digest")
            try check((1...8192).contains(texture.width) && (1...8192).contains(texture.height) &&
                      (1...14).contains(texture.levels), "texture dimensions")
            let mipCount = Int.bitWidth - max(texture.width, texture.height).leadingZeroBitCount
            try check((texture.levels == 1 || texture.levels == mipCount) && texture.bytes == texture.byteCount, "texture mip chain")
            try check((1000...1002).contains(texture.wrapS) && (1000...1002).contains(texture.wrapT) &&
                      (1003...1008).contains(texture.minFilter) && [1003, 1006].contains(texture.magFilter), "texture sampler")
        }
        for material in manifest.materials {
            try check((0...2).contains(material.side) && (0...7).contains(material.depthFunc) &&
                      (0...5).contains(material.blending) &&
                      [material.blendSrc, material.blendDst, material.blendSrcAlpha ?? 201, material.blendDstAlpha ?? 201]
                        .allSatisfy { (200...214).contains($0) } &&
                      (100...104).contains(material.blendEquation) &&
                      (100...104).contains(material.blendEquationAlpha ?? material.blendEquation), "draw render state")
            try check(material.textures.values.allSatisfy { manifest.textures.indices.contains($0) } &&
                      material.uniforms.values.allSatisfy { [1, 2, 3, 4, 9, 16].contains($0.count) && $0.allSatisfy(\.isFinite) },
                      "material bindings")
        }
        for track in manifest.tracks {
            try check(manifest.materials.indices.contains(track.material) && track.base.isFinite &&
                      track.active.isFinite && track.duration.isFinite && track.duration > 0 &&
                      manifest.materials[track.material].uniforms[track.property]?.first == track.base, "hover track")
        }
    }

    private func validateBVH(offset: Int, count: Int, triangles: Int) throws {
        func value(_ node: Int, _ field: Int) -> Int {
            Int(Int32(littleEndian: mapping.bytes.load(fromByteOffset: offset + node * 40 + 24 + field * 4, as: Int32.self)))
        }
        func bounds(_ node: Int, _ field: Int) -> Float {
            Float(bitPattern: UInt32(littleEndian: mapping.bytes.load(fromByteOffset: offset + node * 40 + field * 4, as: UInt32.self)))
        }
        var next = 0
        func verify(first: Int, length: Int) -> Bool {
            guard next < count else { return false }
            let node = next
            next += 1
            guard value(node, 0) == first, value(node, 1) == length,
                  (0..<3).allSatisfy({ bounds(node, $0).isFinite && bounds(node, $0 + 3).isFinite &&
                      bounds(node, $0) <= bounds(node, $0 + 3) }) else { return false }
            if length <= 32 { return value(node, 2) == -1 && value(node, 3) == -1 }
            let middle = length / 2
            return value(node, 2) == next && verify(first: first, length: middle) &&
                value(node, 3) == next && verify(first: first + middle, length: length - middle)
        }
        guard verify(first: 0, length: triangles), next == count else { throw DialPackError.invalid("triangle bounds tree") }
    }
}

actor DialSceneStore {
    static let bundled = DialSceneStore(directory: Bundle.main.resourceURL?.appendingPathComponent("Assets/layers"))
    private let directory: URL?
    private var cache: [(String, DialScenePack)] = []

    init(directory: URL?) { self.directory = directory }

    func load(region: String) async throws -> DialScenePack {
        try Task.checkCancellation()
        if let index = cache.firstIndex(where: { $0.0 == region }) {
            let hit = cache.remove(at: index)
            cache.append(hit)
            return hit.1
        }
        guard let directory else { throw DialPackError.invalid("missing bundle resources") }
        let read = Task.detached(priority: .userInitiated) {
            try DialScenePack(directory: directory, region: region)
        }
        let pack = try await withTaskCancellationHandler {
            try await read.value
        } onCancel: {
            read.cancel()
        }
        try Task.checkCancellation()
        cache.removeAll { $0.0 == region }
        cache.append((region, pack))
        if cache.count > 2 { cache.removeFirst() }
        return pack
    }

    func clear() { cache.removeAll() }
}

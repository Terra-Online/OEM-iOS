import CryptoKit
import Foundation
import simd

/// A sidecar covers one scene layout. Its digest includes every caster, so a
/// geometry change in one floor also invalidates occlusion baked into other floors.
struct LayerContactAO {
    enum Layout: String { case region, mesh }
    static let version: UInt32 = 1
    let data: Data
    private static let headerSize = 36

    static func filename(_ scenes: [LayerSceneData], layout: Layout) -> String {
        let name = layout == .region ? scenes[0].level : scenes[0].regionKey
        return "ao-\(layout.rawValue)-\(name).bin"
    }

    static func includes(_ mesh: LayerSceneMesh) -> Bool {
        !mesh.landmark && mesh.rotor == nil && !mesh.positions.isEmpty && !mesh.indices.isEmpty
            && (mesh.tint?.w ?? 1) >= 1 && mesh.styles.allSatisfy { ($0.opacity ?? 1) >= 1 }
    }

    static func hasRims(_ mesh: LayerSceneMesh, layout: Layout) -> Bool {
        layout == .region && mesh.uv.isEmpty && mesh.normals.isEmpty
    }

    /// The version covers frame/rim rules and the hemisphere sampling algorithm.
    static func fingerprint(_ scenes: [LayerSceneData], layout: Layout) -> SHA256.Digest {
        var hash = SHA256()
        func word(_ value: UInt32) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { hash.update(bufferPointer: $0) }
        }
        func vector(_ point: SIMD3<Float>) {
            word(point.x.bitPattern); word(point.y.bitPattern); word(point.z.bitPattern)
        }
        func string(_ value: String) {
            let bytes = Array(value.utf8)
            word(UInt32(bytes.count))
            bytes.withUnsafeBytes { hash.update(bufferPointer: $0) }
        }
        word(version)
        string(layout.rawValue)
        word(UInt32(scenes.count))
        for scene in scenes {
            string(scene.level)
            vector(scene.boundsMin)
            vector(scene.boundsMax)
            word(UInt32(scene.meshes.count))
            for (i, mesh) in scene.meshes.enumerated() where includes(mesh) {
                word(UInt32(i))
                word(UInt32(mesh.positions.count))
                word(UInt32(mesh.indices.count))
                word(UInt32(mesh.indices.byteWidth))
                word(hasRims(mesh, layout: layout) ? 1 : 0)
                mesh.positions.withFloatStorage { source, stride, offset in
                    vector(offset ?? .zero)
                    if stride == 3 {
                        hash.update(bufferPointer: UnsafeRawBufferPointer(start: source, count: mesh.positions.count * 12))
                    } else {
                        for point in mesh.positions { vector(point) }
                    }
                }
                mesh.indices.withUnsafeBytes { hash.update(bufferPointer: $0) }
            }
        }
        return hash.finalize()
    }

    init?(scenes: [LayerSceneData], layout: Layout, directory: URL) {
        let url = directory.appendingPathComponent(Self.filename(scenes, layout: layout))
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              data.count >= Self.headerSize, data.withUnsafeBytes({
                  $0.loadUnaligned(as: UInt32.self).littleEndian
              }) == Self.version,
              data[4..<Self.headerSize].elementsEqual(Self.fingerprint(scenes, layout: layout)) else { return nil }
        self.data = data
    }

    /// Every eligible batch is a UInt32 vertex count followed by interleaved
    /// local/all bytes, in source order with any four-vertex rims appended.
    struct Reader {
        private let data: Data
        private var offset = LayerContactAO.headerSize

        fileprivate init(_ data: Data) { self.data = data }

        mutating func next(count: Int) -> Data? {
            guard offset >= 0, data.count - offset >= 4 else { offset = -1; return nil }
            let stored = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self).littleEndian }
            offset += 4
            guard stored == count, count <= (data.count - offset) / 2 else { offset = -1; return nil }
            let end = offset + count * 2
            defer { offset = end }
            return data[offset..<end]
        }

        var isComplete: Bool { offset == data.count }
    }

    func reader() -> Reader { Reader(data) }
}

extension LayerSceneStore {
    func contactAO(for scenes: [LayerSceneData], layout: LayerContactAO.Layout) -> LayerContactAO? {
        LayerContactAO(scenes: scenes, layout: layout, directory: directory)
    }
}

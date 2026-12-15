import simd

/// Metal's short2 followed by four uchar fields. The buffer is indexed by vertex ID.
struct LayerSurfaceAttribute {
    var octNormal: SIMD2<Int16>
    var aoLocal: UInt8 = 255
    var aoAll: UInt8 = 255
    var flags: UInt8 = 0
    var reserved: UInt8 = 0

    init(normal: SIMD3<Float>, usesFloatNormal: Bool = false) {
        let n = LayerSurface.unitNormal(normal)
        let p = SIMD2(n.x, n.y) / (abs(n.x) + abs(n.y) + abs(n.z))
        let folded = (1 - abs(SIMD2(p.y, p.x))) * SIMD2<Float>(p.x < 0 ? -1 : 1, p.y < 0 ? -1 : 1)
        let oct = (n.z < 0 ? folded : p) * 32767
        octNormal = SIMD2(Int16(oct.x.rounded()), Int16(oct.y.rounded()))
        flags = usesFloatNormal ? 1 : 0
    }
}

enum LayerSurface {
    static func unitNormal(_ n: SIMD3<Float>) -> SIMD3<Float> {
        let length2 = simd_length_squared(n)
        return length2 > 0 && length2.isFinite ? n / sqrt(length2) : SIMD3(0, 1, 0)
    }

    static func smoothNormals<Vertices: RandomAccessCollection>(
        positions: Vertices, indices: LayerIndices
    ) -> [SIMD3<Float>] where Vertices.Index == Int, Vertices.Element == SIMD3<Float> {
        var normals = [SIMD3<Float>](repeating: .zero, count: positions.count)
        for i in stride(from: 0, to: indices.count - indices.count % 3, by: 3) {
            let a = Int(indices[i]), b = Int(indices[i + 1]), c = Int(indices[i + 2])
            guard max(a, b, c) < positions.count else { continue }
            let g = simd_cross(positions[c] - positions[a], positions[b] - positions[a])
            guard simd_length_squared(g) > 0, g.x.isFinite, g.y.isFinite, g.z.isFinite else { continue }
            normals[a] += g; normals[b] += g; normals[c] += g
        }
        return normals.map(unitNormal)
    }

    static func rimNormal(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ down: SIMD3<Float>) -> SIMD3<Float> {
        unitNormal(simd_cross(b - a, down - a))
    }
}

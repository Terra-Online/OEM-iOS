import Foundation
import simd

@main
enum BakeLayerAO {
    struct Surface: Sendable {
        let positions, normals: [SIMD3<Float>]
        let low, high: SIMD3<Float>
        let tree: LayerTerrainBVH

        init(_ mesh: LayerSceneMesh, frame: LayerWorldFrame, layout: LayerContactAO.Layout) throws {
            var positions = mesh.positions.map(frame.world)
            var normals = LayerSurface.smoothNormals(positions: positions, indices: mesh.indices)
            var faces = [LayerTerrainTriangle]()
            for i in stride(from: 0, to: mesh.indices.count, by: 3) {
                let a = Int(mesh.indices[i]), b = Int(mesh.indices[i + 1]), c = Int(mesh.indices[i + 2])
                guard max(a, b, c) < positions.count else { continue }
                faces.append(LayerTerrainTriangle(a: positions[a], b: positions[c], c: positions[b]))
            }
            if LayerContactAO.hasRims(mesh, layout: layout) {
                for edge in LayerTerrainBVH.exposedEdges(positions: mesh.positions, indices: mesh.indices) {
                    let a = positions[Int(edge.x)], b = positions[Int(edge.y)]
                    let c = a - SIMD3(0, 1.25, 0), d = b - SIMD3(0, 1.25, 0)
                    let normal = LayerSurface.rimNormal(a, b, c)
                    positions.append(contentsOf: [a, b, c, d])
                    normals.append(contentsOf: repeatElement(normal, count: 4))
                    faces.append(LayerTerrainTriangle(a: a, b: b, c: c, rim: true))
                    faces.append(LayerTerrainTriangle(a: b, b: d, c: c, rim: true))
                }
            }
            var low = SIMD3<Float>(repeating: .infinity), high = -low
            for p in positions {
                low = simd_min(low, p)
                high = simd_max(high, p)
            }
            self.positions = positions
            self.normals = normals
            self.low = low
            self.high = high
            tree = try LayerTerrainBVH(faces)
        }
    }

    // Cosine-weighted Hammersley points with a fixed azimuth offset.
    static let samples: [SIMD3<Float>] = (0..<8).map { i in
        let radius2 = (Float(i) + 0.5) / 8
        let reversed = ((i & 1) << 2) | (i & 2) | ((i & 4) >> 2)
        let angle = (Float(reversed) + 0.5) * (2 * .pi / 8)
        return SIMD3(sqrt(radius2) * cos(angle), sqrt(radius2) * sin(angle), sqrt(1 - radius2))
    }

    static func quantize(_ near: Int, _ far: Int) -> UInt8 {
        UInt8((min(1, Float(near * far) / (64 * 0.9)) * 255).rounded())
    }

    static func bake(_ surface: Surface, neighbors: [Surface]) -> Data {
        var output = Data(count: 4 + surface.positions.count * 2)
        output.withUnsafeMutableBytes { bytes in
            bytes.storeBytes(of: UInt32(surface.positions.count).littleEndian, as: UInt32.self)
            let result = bytes.bindMemory(to: UInt8.self)
            var scratch = [Int]()
            scratch.reserveCapacity(32)
            for i in surface.positions.indices {
                let p = surface.positions[i], n = surface.normals[i]
                let axis: SIMD3<Float> = abs(n.y) < 0.95 ? [0,1,0] : [1,0,0]
                let tangent = simd_normalize(simd_cross(axis, n))
                let bitangent = simd_cross(n, tangent)
                let bias = max(0.002, 8 * max(p.x.ulp, p.y.ulp, p.z.ulp))
                let origin = p + n * bias
                var localNear = 0, localFar = 0, allNear = 0, allFar = 0
                for s in samples {
                    let ray = LayerTerrainRay(origin: origin, direction: s.x * tangent + s.y * bitangent + s.z * n, far: 5)
                    let local = surface.tree.contactDistance(ray, limit: 5.000001, scratch: &scratch)
                    var closest = local
                    for neighbor in neighbors where closest > 0.35 {
                        closest = neighbor.tree.contactDistance(ray, limit: closest, scratch: &scratch)
                    }
                    if local > 0.35 { localNear += 1 }
                    if local > 5 { localFar += 1 }
                    if closest > 0.35 { allNear += 1 }
                    if closest > 5 { allFar += 1 }
                }
                result[4 + 2 * i] = quantize(localNear, localFar)
                result[5 + 2 * i] = quantize(allNear, allFar)
            }
        }
        return output
    }

    static func layout(_ scenes: [LayerSceneData], _ layout: LayerContactAO.Layout, directory: URL) throws -> Int {
        var low = scenes[0].boundsMin, high = scenes[0].boundsMax
        for scene in scenes.dropFirst() {
            low = simd_min(low, scene.boundsMin)
            high = simd_max(high, scene.boundsMax)
        }
        let frame = LayerWorldFrame(minimum: low, maximum: high, level: layout == .region ? scenes[0].level : "")
        let surfaces = try scenes.flatMap { $0.meshes }.filter(LayerContactAO.includes).map {
            try Surface($0, frame: frame, layout: layout)
        }
        let chunks = UnsafeMutablePointer<Data?>.allocate(capacity: surfaces.count)
        chunks.initialize(repeating: nil, count: surfaces.count)
        defer { chunks.deinitialize(count: surfaces.count); chunks.deallocate() }
        DispatchQueue.concurrentPerform(iterations: surfaces.count) { i in
            let surface = surfaces[i]
            let neighbors = surfaces.indices.compactMap { j -> Surface? in
                let other = surfaces[j]
                let padding: Float = 5.01
                guard i != j, all(surface.low - padding .<= other.high),
                      all(other.low - padding .<= surface.high) else { return nil }
                return other
            }
            chunks[i] = bake(surface, neighbors: neighbors)
        }
        var version = LayerContactAO.version.littleEndian
        var output = withUnsafeBytes(of: &version) { Data($0) }
        output.append(contentsOf: LayerContactAO.fingerprint(scenes, layout: layout))
        for i in surfaces.indices { output.append(chunks[i]!) }
        try output.write(to: directory.appendingPathComponent(LayerContactAO.filename(scenes, layout: layout)))
        return surfaces.reduce(0) { $0 + $1.positions.count }
    }

    static func main() throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let store = try LayerSceneStore(directory: directory)
        let names = CommandLine.arguments.dropFirst(2)
        var vertices = 0
        for name in names { vertices += try layout([store.load(level: name)], .region, directory: directory) }
        let regions = Set(store.destinations.map(\.regionKey))
        for region in regions.sorted() { vertices += try layout(store.overview(region: region), .mesh, directory: directory) }
        print("Baked dual-radius contact AO for \(vertices) vertices in \(names.count + regions.count) layouts.")
    }
}

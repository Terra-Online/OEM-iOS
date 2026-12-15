import Foundation
import Metal
import simd

@main
enum CheckLayerSurfaces {
    static func main() throws {
        checkNormals()
        try checkAO(directory: URL(fileURLWithPath: CommandLine.arguments[2]),
                    scratch: URL(fileURLWithPath: CommandLine.arguments[3]))
        let expected = [
            [123,123,122], [148,110,163], [85,122,176], [212,165,98],
            [110,110,110], [133,98,147], [76,109,158], [190,148,88],
        ]
        let cpu = [false, true].flatMap { dark in
            [[128,128,128], [155,114,172], [86,127,186], [223,173,101]].map { cpuPatch($0, dark: dark) }
        }
        let gpu = try metalPatches(shader: CommandLine.arguments[1])
        for (i, reference) in expected.enumerated() {
            precondition(zip(cpu[i], reference).allSatisfy { abs($0 - $1) <= 1 }, "CPU patch \(i): \(cpu[i])")
            precondition(zip(gpu[i], reference).allSatisfy { abs($0 - $1) <= 1 }, "Metal patch \(i): \(gpu[i])")
            precondition(zip(cpu[i], gpu[i]).allSatisfy { abs($0 - $1) <= 1 })
        }
        for i in [0, 4] { precondition(gpu[i].max()! - gpu[i].min()! <= 3) }
        print("sRGB patches light \(gpu.prefix(4)), dark \(gpu.suffix(4))")
        try checkShadow(shader: CommandLine.arguments[1])
    }

    static func checkAO(directory: URL, scratch: URL) throws {
        let store = try LayerSceneStore(directory: directory)
        for layout in [LayerContactAO.Layout.region, .mesh] {
            let scenes = try layout == .region ? [store.load(level: "map01_lv001")] : store.overview(region: "Wuling")
            let file = scratch.appendingPathComponent(LayerContactAO.filename(scenes, layout: layout))
            let payload = store.contactAO(for: scenes, layout: layout)!
            var reader = payload.reader()
            var counts = [Int]()
            var vertices = 0, neighborOcclusion = 0
            for scene in scenes {
                for mesh in scene.meshes where LayerContactAO.includes(mesh) {
                    let rims = LayerContactAO.hasRims(mesh, layout: layout)
                        ? LayerTerrainBVH.exposedEdges(positions: mesh.positions, indices: mesh.indices).count : 0
                    let count = mesh.positions.count + 4 * rims
                    counts.append(count)
                    guard let bytes = reader.next(count: count) else { preconditionFailure("AO vertex count mismatch") }
                    bytes.withUnsafeBytes { buffer in
                        let ao = buffer.bindMemory(to: UInt8.self)
                        for i in stride(from: 0, to: ao.count, by: 2) {
                            precondition(ao[i] >= ao[i + 1])
                            if ao[i] > ao[i + 1] { neighborOcclusion += 1 }
                        }
                    }
                    vertices += count
                }
            }
            precondition(reader.isComplete && neighborOcclusion > 0)
            precondition(LayerContactAO(scenes: scenes, layout: layout, directory: scratch) == nil)
            var corrupt = payload.data
            corrupt[0] ^= 1
            try corrupt.write(to: file)
            precondition(LayerContactAO(scenes: scenes, layout: layout, directory: scratch) == nil)
            corrupt = payload.data
            corrupt[4] ^= 1
            try corrupt.write(to: file)
            precondition(LayerContactAO(scenes: scenes, layout: layout, directory: scratch) == nil)
            corrupt = payload.data
            corrupt[36] ^= 1
            try corrupt.write(to: file)
            var invalid = LayerContactAO(scenes: scenes, layout: layout, directory: scratch)!.reader()
            precondition(invalid.next(count: counts[0]) == nil && !invalid.isComplete)
            print("AO \(layout.rawValue): \(vertices) vertices, \(neighborOcclusion) with neighbor occlusion. Missing, stale and malformed inputs handled.")
        }
    }

    static func checkNormals() {
        typealias Layout = MemoryLayout<LayerSurfaceAttribute>
        precondition(Layout.stride == 8 && Layout.size == 8)
        precondition(Layout.offset(of: \.octNormal) == 0)
        precondition(Layout.offset(of: \.aoLocal) == 4 && Layout.offset(of: \.aoAll) == 5)
        precondition(Layout.offset(of: \.flags) == 6 && Layout.offset(of: \.reserved) == 7)
        let positions: [SIMD3<Float>] = [[0,0,0], [3,0,0], [0,0,2], [4,2,3], [0,0,0], [3,0,0], [0,2,2], [0,0,0]]
        let indices = LayerIndices([0,1,2, 1,3,2, 4,5,6, 1,1,0])
        // Direct component expansion on the two connected triangles and the split triangle.
        let reference: [SIMD3<Float>] = [[0,6,0], [-4,17,-6], [-4,17,-6], [-4,11,-6],
                                         [0,6,-6], [0,6,-6], [0,6,-6], [0,1,0]]
        let actual = LayerSurface.smoothNormals(positions: positions, indices: indices)
        var error: Float = 0
        for (normal, raw) in zip(actual, reference) {
            let ref = simd_normalize(raw)
            let oct = LayerSurfaceAttribute(normal: normal).octNormal
            var n = SIMD3(Float(oct.x), Float(oct.y), 0) / 32767
            n.z = 1 - abs(n.x) - abs(n.y)
            let fold = max(0, -n.z)
            n.x += n.x < 0 ? fold : -fold
            n.y += n.y < 0 ? fold : -fold
            let unpacked = simd_normalize(n)
            error = max(error, atan2(simd_length(simd_cross(ref, unpacked)), simd_dot(ref, unpacked)) * 180 / .pi)
        }
        precondition(error < 0.25, "Max angle \(error)")
        precondition(LayerSurface.rimNormal([0,0,0], [3,0,0], [0,-1.25,0]) == [0,0,-1])
        print("Swift/MSL ABI stride 8, max packed normal error \(error)°, rim points outward")
    }

    static func cpuPatch(_ rgb: [Int], dark: Bool) -> [Int] {
        let base = SIMD3<Double>(rgb.map { let s = Double($0) / 255; return s < 0.04045 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4) })
        let view = simd_normalize(SIMD3<Double>(0.1, 1.13, 0.83))
        func direct(_ light: SIMD3<Double>, _ rgb: SIMD3<Double>) -> SIMD3<Double> {
            let h = simd_normalize(view + light)
            let a2: Double = pow(0.85, 4)
            let d = a2 / (.pi * pow(h.y * h.y * (a2 - 1) + 1, 2))
            let v = 0.5 / (light.y * sqrt(view.y * view.y * (1 - a2) + a2)
                                 + view.y * sqrt(light.y * light.y * (1 - a2) + a2))
            let f = 0.04 + 0.96 * pow(1 - simd_dot(view, h), 5)
            return rgb * light.y * ((1 - f) * base / .pi + f * d * v)
        }
        let sky: SIMD3<Double> = dark ? [0.31, 0.31, 0.315] : SIMD3(repeating: 0.42)
        let key: SIMD3<Double> = dark ? SIMD3(1, 0.99, 0.97) * 2.05 : SIMD3(1, 0.98, 0.95) * 2.45
        let fill: SIMD3<Double> = dark ? SIMD3(0.94, 0.97, 1) * 0.22 : SIMD3(0.95, 0.98, 1) * 0.32
        let lit = 0.96 * base * sky + direct([0.7790405, 0.5591929, -0.2835474], key)
            + direct(simd_normalize([-0.60, 0.62, 0.50]), fill)
        return [lit.x, lit.y, lit.z].map { p in Int((255 * (1.055 * pow(p, 1 / 2.4) - 0.055)).rounded()) }
    }

    static func checkShadow(shader: String) throws {
        let source = try String(contentsOfFile: shader, encoding: .utf8) + """

        vertex float4 shadowPatchVertex(uint id [[vertex_id]]) {
            return float4(float2(id & 1, id >> 1) * 4 - 1, 0, 1);
        }
        fragment float4 shadowPatch(float4 pixel [[position]], constant LayerShadow &shadow [[buffer(0)]],
                                    depth2d<float> map [[texture(0)]]) {
            float x = pixel.x < 1 ? 0 : pixel.x < 2 ? .8 : 1.1;
            float visibility = layerShadowVisibility(float3(x, 0, .75), layerKey, shadow, map);
            return float4(float3(visibility), 1);
        }
        """
        let device = MTLCreateSystemDefaultDevice()!
        let queue = device.makeCommandQueue()!
        let library = try device.makeLibrary(source: source, options: nil)
        let pipeline = MTLRenderPipelineDescriptor()
        pipeline.vertexFunction = library.makeFunction(name: "layerShadowVertex")
        pipeline.fragmentFunction = library.makeFunction(name: "layerShadowFragment")
        pipeline.depthAttachmentPixelFormat = .depth32Float
        let caster = try device.makeRenderPipelineState(descriptor: pipeline)
        let depthDescriptor = MTLDepthStencilDescriptor()
        depthDescriptor.depthCompareFunction = .lessEqual
        depthDescriptor.isDepthWriteEnabled = true
        let state = device.makeDepthStencilState(descriptor: depthDescriptor)!
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: 2048, height: 2048, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = [.renderTarget, .shaderRead]
        let map = device.makeTexture(descriptor: descriptor)!
        pipeline.vertexFunction = library.makeFunction(name: "shadowPatchVertex")
        pipeline.fragmentFunction = library.makeFunction(name: "shadowPatch")
        pipeline.depthAttachmentPixelFormat = .invalid
        pipeline.colorAttachments[0].pixelFormat = .bgra8Unorm
        let probe = try device.makeRenderPipelineState(descriptor: pipeline)
        let colorDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 3, height: 1, mipmapped: false)
        colorDescriptor.storageMode = .shared
        colorDescriptor.usage = .renderTarget
        let color = device.makeTexture(descriptor: colorDescriptor)!
        let depthPass = MTLRenderPassDescriptor()
        depthPass.depthAttachment.texture = map
        depthPass.depthAttachment.loadAction = .clear
        depthPass.depthAttachment.storeAction = .store
        depthPass.depthAttachment.clearDepth = 1
        let colorPass = MTLRenderPassDescriptor()
        colorPass.colorAttachments[0].texture = color
        colorPass.colorAttachments[0].loadAction = .clear
        colorPass.colorAttachments[0].storeAction = .store
        typealias Vertex = SIMD4<Float>
        var vertices = [Vertex](repeating: .zero, count: 6)   // Header
        let a = Vertex(-0.4, -0.4, 0.25, 40), b = Vertex(0.4, -0.4, 0.25, 40)
        let c = Vertex(-0.4, 0.4, 0.25, 40), d = Vertex(0.4, 0.4, 0.25, 40)
        vertices += [a, b, c, b, d, c]
        struct Uniforms { var projection = matrix_identity_float4x4; var parameters = Vertex(1.0 / 2048, 1, 0.36, 1) }
        var shadow = Uniforms()
        for (limits, expected) in [(Vertex(39, 41, 1, 0), [0, 255, 255]),
                                   (Vertex(41, 42, 1, 0), [255, 255, 255]),
                                   (Vertex.zero, [0, 255, 255])] {
            var band = limits
            let command = queue.makeCommandBuffer()!
            let depth = command.makeRenderCommandEncoder(descriptor: depthPass)!
            depth.setRenderPipelineState(caster)
            depth.setDepthStencilState(state)
            vertices.withUnsafeBytes { depth.setVertexBytes($0.baseAddress!, length: $0.count, index: 0) }
            depth.setVertexBytes(&shadow.projection, length: 64, index: 1)
            depth.setVertexBytes(&shadow.projection, length: 64, index: 2)
            depth.setFragmentBytes(&band, length: 16, index: 0)
            depth.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            depth.endEncoding()

            let render = command.makeRenderCommandEncoder(descriptor: colorPass)!
            render.setRenderPipelineState(probe)
            render.setFragmentBytes(&shadow, length: MemoryLayout<Uniforms>.stride, index: 0)
            render.setFragmentTexture(map, index: 0)
            render.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            render.endEncoding()
            command.commit()
            command.waitUntilCompleted()
            if let error = command.error { throw error }
            var data = [UInt8](repeating: 0, count: 12)
            data.withUnsafeMutableBytes {
                color.getBytes($0.baseAddress!, bytesPerRow: 12, from: MTLRegionMake2D(0, 0, 3, 1), mipmapLevel: 0)
            }
            precondition(expected == [Int(data[0]), Int(data[4]), Int(data[8])], "Shadow probe \(data)")
        }
        print("Metal PCF probe passed for opaque, band-clipped and restored casters, including out-of-bounds taps.")
    }

    static func metalPatches(shader: String) throws -> [[Int]] {
        let source = try String(contentsOfFile: shader, encoding: .utf8) + """

        vertex float4 surfacePatchVertex(uint id [[vertex_id]]) {
            return float4(float2(id & 1, id >> 1) * 4 - 1, 0, 1);
        }
        fragment float4 surfacePatch(float4 pixel [[position]]) {
            const float3 srgb[] = {float3(128), float3(155,114,172), float3(86,127,186), float3(223,173,101)};
            float3 n = decodeLayerNormal(short2(0, 32767));
            return float4(saturate(layerStudio(n, normalize(float3(.1,1.13,.83)),
                    linearRGB(srgb[int(pixel.x)] / 255), .85, floor(pixel.y), 1)), 1);
        }
        """
        let device = MTLCreateSystemDefaultDevice()!
        let library = try device.makeLibrary(source: source, options: nil)
        let pipeline = MTLRenderPipelineDescriptor()
        pipeline.vertexFunction = library.makeFunction(name: "surfacePatchVertex")
        pipeline.fragmentFunction = library.makeFunction(name: "surfacePatch")
        pipeline.colorAttachments[0].pixelFormat = .bgra8Unorm_srgb
        let state = try device.makeRenderPipelineState(descriptor: pipeline)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb, width: 4, height: 2, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .renderTarget
        let texture = device.makeTexture(descriptor: descriptor)!
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        let command = device.makeCommandQueue()!.makeCommandBuffer()!
        let encoder = command.makeRenderCommandEncoder(descriptor: pass)!
        encoder.setRenderPipelineState(state)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        if let error = command.error { throw error }
        var data = [UInt8](repeating: 0, count: 32)
        data.withUnsafeMutableBytes {
            texture.getBytes($0.baseAddress!, bytesPerRow: 16, from: MTLRegionMake2D(0, 0, 4, 2), mipmapLevel: 0)
        }
        return stride(from: 0, to: data.count, by: 4).map { [Int(data[$0 + 2]), Int(data[$0 + 1]), Int(data[$0])] }
    }
}

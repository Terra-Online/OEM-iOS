import Accelerate
import ImageIO
import MetalKit
import simd

enum LayerRenderMode: String, CaseIterable { case region, mesh, dial }

/// GPU resources are created off the main actor and shared by the color and picking passes.
struct LayerGraphics {
    let device: MTLDevice
    let queue: MTLCommandQueue
    private struct Pipelines {
        let surface, additiveDecal, sprite, shadow: MTLRenderPipelineState
        let opaqueDepth, transparentDepth: MTLDepthStencilState
    }

    private struct PipelineKey: Hashable {
        let device: ObjectIdentifier
        let samples: Int
    }

    private enum Failure: Error { case depthState }
    private static let pipelineCache = MetalPipelineCache<PipelineKey, Pipelines>()
    private static let pickingCache = MetalPipelineCache<ObjectIdentifier, MTLRenderPipelineState>()
    private static let pickingQueue = DispatchQueue(label: "layer.picking-pipeline", qos: .userInitiated)
    private let pipelines: Pipelines
    let samples: Int
    private let spriteStream = SpriteStream()
    private let pickTargets = PickTargets()
    let white: MTLTexture
    private let fallbackDepth: MTLTexture

    typealias Hit = (position: SIMD3<Float>, batch: Batch)

    /// The camera reads the same Float32 world positions used by Metal.
    struct Positions: RandomAccessCollection, @unchecked Sendable {
        let buffer: MTLBuffer
        let endIndex: Int
        private let values: UnsafePointer<SIMD4<Float>>
        var startIndex: Int { 0 }

        init(buffer: MTLBuffer, endIndex: Int) {
            self.buffer = buffer
            self.endIndex = endIndex
            let base = buffer.contents().advanced(by: MemoryLayout<Header>.stride)
            values = UnsafePointer(base.assumingMemoryBound(to: SIMD4<Float>.self))
        }

        subscript(index: Int) -> SIMD3<Float> {
            let p = values[index]
            return SIMD3(p.x, p.y, p.z)
        }
    }

    // Buffer contents and textures are immutable after prepare returns.
    struct Batch: @unchecked Sendable {
        let worldPositions: Positions
        let surfaceAttributes: MTLBuffer
        let indices: MTLBuffer
        let indexWidth, indexOffset: Int
        let count: Int
        let texture, effectsTexture: MTLTexture?
        let geometry: LayerSceneMesh
        let area: Int
        let tier: Int?
        let track: LayerMechanismTrack?
        let trackTiers: [Int]
        let percentile: SIMD2<Float>
        let center, halfExtent: SIMD3<Float>
        let tint: SIMD4<Float>
        let dialStyle: Float
        let ranges: [DrawRange]
    }

    struct DrawRange {
        let start, count: Int
        let tint: SIMD4<Float>
    }

    struct Prepared: Sendable {
        let shadowID = UUID()
        var hasShadowMechanisms = false
        var animates = false
        var batches: [Batch] = []
        var terrain: [LayerTerrainMesh] = []
        var drawRuns: [Range<Int>] = []
        var terrainExtent = LayerExtent()
        var terrainOutline = LayerTerrainOutline()
        var facilities: [LayerFacilityRenderer.Batch] = []
        var landmarks: [SIMD3<Float>] = []
        var portals: [SIMD3<Float>] = []
        var min = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var max = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        let frame: LayerWorldFrame
        var elevation: SIMD2<Float>
    }

    // Followed by float4 positions, optional packed_float3 normals, and optional float2 UVs.
    private struct Header {
        var offsets: SIMD4<UInt32>
        var textureST, colorA, colorB, surfaceStyle, lightStyle: SIMD4<Float>
    }

    private struct Uniforms {
        var range, tint, options, slice, view, surface: SIMD4<Float>
        var ao: SIMD4<Float>
    }

    private struct BodyKey: Hashable {
        let kind, model: String
        let scale, rotation: SIMD3<Float>
        let floor: Int
    }

    static func sampleCount(for device: MTLDevice) -> Int {
        device.supportsTextureSampleCount(4) ? 4 : 1
    }

    init?(device: MTLDevice) {
        self.device = device
        let samples = Self.sampleCount(for: device)
        self.samples = samples
        guard let queue = device.makeCommandQueue() else { return nil }
        self.queue = queue
        do {
            let key = PipelineKey(device: ObjectIdentifier(device), samples: samples)
            pipelines = try Self.pipelineCache.value(for: key) {
                try Self.makePipelines(device: device, samples: samples)
            }
        } catch {
            NSLog("3D Lite Metal: %@", error.localizedDescription)
            return nil
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm_srgb, width: 1, height: 1, mipmapped: false)
        guard let white = device.makeTexture(descriptor: descriptor) else { return nil }
        var pixel = UInt32.max
        white.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &pixel, bytesPerRow: 4)
        self.white = white
        descriptor.pixelFormat = .depth32Float
        descriptor.storageMode = .private
        descriptor.usage = .shaderRead
        guard let fallbackDepth = device.makeTexture(descriptor: descriptor) else { return nil }
        self.fallbackDepth = fallbackDepth
    }

    private static func makePipelines(device: MTLDevice, samples: Int) throws -> Pipelines {
        let library = try MetalShaders.library(for: device)
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = library.makeFunction(name: "layerVertex")
        desc.fragmentFunction = library.makeFunction(name: "layerFragment")
        desc.depthAttachmentPixelFormat = .depth32Float
        desc.rasterSampleCount = samples
        let color = desc.colorAttachments[0]!
        color.pixelFormat = .bgra8Unorm_srgb
        color.isBlendingEnabled = true
        color.sourceRGBBlendFactor = .sourceAlpha
        color.destinationRGBBlendFactor = .oneMinusSourceAlpha
        color.sourceAlphaBlendFactor = .one
        color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        let surface = try device.makeRenderPipelineState(descriptor: desc)
        color.destinationRGBBlendFactor = .one
        let additiveDecal = try device.makeRenderPipelineState(descriptor: desc)
        color.destinationRGBBlendFactor = .oneMinusSourceAlpha
        desc.vertexFunction = library.makeFunction(name: "layerSpriteVertex")
        desc.fragmentFunction = library.makeFunction(name: "layerSpriteFragment")
        color.sourceRGBBlendFactor = .one
        let spritePipeline = try device.makeRenderPipelineState(descriptor: desc)
        let depth = MTLDepthStencilDescriptor()
        depth.depthCompareFunction = .lessEqual
        depth.isDepthWriteEnabled = true
        guard let opaque = device.makeDepthStencilState(descriptor: depth) else { throw Failure.depthState }
        depth.isDepthWriteEnabled = false
        guard let transparent = device.makeDepthStencilState(descriptor: depth) else { throw Failure.depthState }

        let shadow = MTLRenderPipelineDescriptor()
        shadow.vertexFunction = library.makeFunction(name: "layerShadowVertex")
        shadow.fragmentFunction = library.makeFunction(name: "layerShadowFragment")
        shadow.depthAttachmentPixelFormat = .depth32Float
        let shadowPipeline = try device.makeRenderPipelineState(descriptor: shadow)

        return Pipelines(surface: surface, additiveDecal: additiveDecal, sprite: spritePipeline, shadow: shadowPipeline,
                         opaqueDepth: opaque, transparentDepth: transparent)
    }

    func prepare(_ scenes: [LayerSceneData], mode: LayerRenderMode) throws -> Prepared? {
        guard let first = scenes.first else { return nil }
        let initial = first.framingBounds(mode: mode)
        var lo = initial.min, hi = initial.max, elevation = first.elevation
        for area in scenes.dropFirst() {
            let framing = area.framingBounds(mode: mode)
            lo = simd_min(lo, framing.min)
            hi = simd_max(hi, framing.max)
            elevation = SIMD2(min(elevation.x, area.elevation.x), max(elevation.y, area.elevation.y))
        }
        #if DEBUG
        let record = LaunchOptions.layerFixture
        let startTime = CACurrentMediaTime()
        var normalTime = 0.0, terrainTime = 0.0
        #endif
        let frame = LayerWorldFrame(minimum: lo, maximum: hi, level: mode == .region ? first.level : "")
        var result = Prepared(frame: frame, elevation: elevation)
        let projectTerrain = LayerCamera.terrainProjection(level: first.level)
        let layout = LayerContactAO.Layout(rawValue: mode.rawValue)
        let ao = layout.flatMap { LayerSceneStore.bundled?.contactAO(for: scenes, layout: $0) }
        var aoReader = ao?.reader()
        var loadedAO = [Int]()
        #if DEBUG
        let aoTime = CACurrentMediaTime() - startTime
        #endif
        var textures: [String: MTLTexture] = [:]
        let loader = MTKTextureLoader(device: device)
        func loadTexture(_ path: String?) throws -> MTLTexture? {
            guard let path else { return nil }
            if let existing = textures[path] { return existing }
            guard let root = Bundle.main.resourceURL else { return nil }
            let url = root.appendingPathComponent("Assets/layers").appendingPathComponent(path)
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw CocoaError(.fileReadCorruptFile) }
            let channels = LayerSceneStore.bundled?.textureChannels(for: path)
            let compact = channels.flatMap { compactTexture(image, channels: $0) }
            let texture = try compact ?? loader.newTexture(cgImage: image, options: [.SRGB: false, .generateMipmaps: true,
                .origin: MTKTextureLoader.Origin.bottomLeft, .textureUsage: MTLTextureUsage.shaderRead.rawValue])
            textures[path] = texture
            return texture
        }
        for (index, scene) in scenes.enumerated() {
            if mode != .dial {
                result.facilities += LayerFacilityRenderer.prepare(scene: scene, device: device, world: frame.world)
            }
            let tiers = Dictionary(uniqueKeysWithValues: scene.floors.map { ($0.id, $0.number) })
            result.portals += scene.portals.map { frame.world($0.position) }
            result.landmarks += scene.landmarkFitPoints.map(frame.world)
            var bodies = [BodyKey: Batch]()
            func append(_ mesh: LayerSceneMesh, track: LayerMechanismTrack?, sharing original: Batch? = nil) throws -> Batch? {
                try Task.checkCancellation()
                guard !mesh.indices.isEmpty, !mesh.positions.isEmpty else { return nil }
                let trackTiers = track?.item.floors.compactMap { tiers[$0] } ?? []
                if let original {
                    let batch = Batch(worldPositions: original.worldPositions, surfaceAttributes: original.surfaceAttributes, indices: original.indices,
                        indexWidth: original.indexWidth, indexOffset: original.indexOffset, count: original.count, texture: original.texture,
                        effectsTexture: original.effectsTexture, geometry: mesh, area: index, tier: original.tier,
                        track: track, trackTiers: trackTiers, percentile: original.percentile, center: original.center,
                        halfExtent: original.halfExtent, tint: original.tint, dialStyle: original.dialStyle, ranges: original.ranges)
                    result.batches.append(batch)
                    return batch
                }
                let n = mesh.positions.count
                let rimEdges = mode == .region && !mesh.landmark && track == nil && mesh.uv.isEmpty && mesh.normals.isEmpty
                    ? LayerTerrainBVH.exposedEdges(positions: mesh.positions, indices: mesh.indices) : []
                let vertexCount = n + rimEdges.count * 4
                let indexCount = mesh.indices.count + rimEdges.count * 6
                let headerSize = MemoryLayout<Header>.stride
                let normalsStart = headerSize + vertexCount * 16
                let normalBytes = mesh.normals.isEmpty ? 0 : n * 12
                let uvStart = (normalsStart + normalBytes + 7) & ~7
                let length = mesh.uv.isEmpty ? normalsStart + normalBytes : uvStart + n * 8
                guard let buffer = device.makeBuffer(length: length, options: .storageModeShared) else {
                    throw CocoaError(.fileReadTooLarge)
                }
                let base = buffer.contents()
                let positions = base.advanced(by: headerSize).bindMemory(to: SIMD4<Float>.self, capacity: vertexCount)
                var minimum = SIMD3<Float>(repeating: .infinity), maximum = -minimum
                let origin = mesh.rotor?.pivot ?? .zero
                let rawBounds = mesh.bounds
                if let bounds = rawBounds {
                    let a = track == nil ? frame.world(origin + bounds.min) : bounds.min
                    let b = track == nil ? frame.world(origin + bounds.max) : bounds.max
                    minimum = simd_min(a,b)
                    maximum = simd_max(a,b)
                }
                mesh.positions.withFloatStorage { source, stride, offset in
                    let offset = offset ?? .zero
                    for i in 0..<n {
                        let v = source.advanced(by: i * stride)
                        let p = SIMD3(v[0],v[1],v[2]) + offset
                        let world = track == nil ? frame.world(origin + p) : p
                        positions[i] = SIMD4(world, origin.y + p.y)
                        if rawBounds == nil {
                            minimum = simd_min(minimum, world)
                            maximum = simd_max(maximum, world)
                        }
                    }
                }
                for (i, edge) in rimEdges.enumerated() {
                    let a = positions[Int(edge.x)], b = positions[Int(edge.y)]
                    let first = n + i * 4
                    positions[first] = a
                    positions[first + 1] = b
                    let ay = a.y - 1.25, by = b.y - 1.25
                    positions[first + 2] = SIMD4(a.x, ay, a.z, frame.gameY(ay))
                    positions[first + 3] = SIMD4(b.x, by, b.z, frame.gameY(by))
                    minimum.y = min(minimum.y, ay, by)
                }
                if normalBytes > 0 {
                    let normals = base.advanced(by: normalsStart).bindMemory(to: Float.self, capacity: n * 3)
                    mesh.normals.withFloatStorage { source, stride, _ in
                        for i in 0..<n {
                            let v = source.advanced(by: i * stride)
                            let n = SIMD3(v[0], v[1], v[2])
                            let normal = track == nil ? n * SIMD3(1, 0.625, -1) : n
                            normals[3*i] = normal.x
                            normals[3*i+1] = normal.y
                            normals[3*i+2] = normal.z
                        }
                    }
                }
                if !mesh.uv.isEmpty {
                    let uv = base.advanced(by: uvStart).bindMemory(to: SIMD2<Float>.self, capacity: n)
                    for (i, value) in mesh.uv.enumerated() { uv[i] = value }
                }
                let texture = try loadTexture(mesh.texture)
                let secondary = mesh.shader?.textures[mesh.landmark ? "_MinimapBuildingTex" : "_ContourRamp"]
                let effects = try loadTexture(secondary?.file)
                let landmark = mesh.landmark
                let material = mesh.material?.lowercased() ?? ""
                let colors = mesh.shader?.colors, params = mesh.shader?.floats
                let decalPass = mode == .dial && texture != nil
                let terrainMaterial = !landmark && mode == .dial
                let dialStyle: Float = mode != .dial ? 0 : texture != nil ? 4 : material.contains("river") ? 3
                    : material.contains("countor") || material.contains("contour") ? 2 : 1
                let tint = mesh.tint ?? SIMD4<Float>(1, 1, 1, landmark && mode != .dial ? 0.48 : 1)
                let decal = mesh.shader?.textures["_BuildingTex"]
                let uvScale = decal?.scale ?? SIMD2<Float>(1,1)
                let uvOffset = decal?.offset ?? .zero
                let header = Header(offsets: SIMD4(normalBytes > 0 ? UInt32(normalsStart) : 0,
                        mesh.uv.isEmpty ? 0 : UInt32(uvStart),
                        texture == nil ? 0 : texture?.pixelFormat == .r8Unorm ? 1 : texture?.pixelFormat == .rg8Unorm ? 2 : 4, rimEdges.isEmpty ? 0 : UInt32(n)), textureST: SIMD4(uvScale.x,uvScale.y,uvOffset.x,uvOffset.y),
                    colorA: colors?[decalPass ? "_ContentColor" : terrainMaterial ? "_MountainFresnelColor2" : "_InnerColor"] ?? SIMD4(repeating: terrainMaterial ? 0.27 : 1),
                    colorB: colors?[decalPass ? "_OutlineColor" : terrainMaterial ? "_MountainFresnelColor" : "_OuterColor"] ?? SIMD4(repeating: terrainMaterial ? 0.62 : 0.75),
                    surfaceStyle: SIMD4(params?["_HeightInterval"] ?? 10.42, params?["_TerrainColorIntensity"] ?? 0.46,
                                        params?["_ContourColorIntensity"] ?? 0.48, params?["_Lightness"] ?? 1),
                    lightStyle: SIMD4(params?[terrainMaterial ? "_TerrainFresnelMin" : "_RimMin"] ?? 0.61,
                                      params?[terrainMaterial ? "_TerrainFresnelMax" : "_RimMax"] ?? 1,
                                      params?["_Alpha"] ?? tint.w, material.contains("hull") ? 1 : 0))
                base.storeBytes(of: header, as: Header.self)
                let worldPositions = Positions(buffer: buffer, endIndex: vertexCount)
                #if DEBUG
                let normalsStarted = record ? CACurrentMediaTime() : 0
                #endif
                guard let attributes = device.makeBuffer(length: vertexCount * MemoryLayout<LayerSurfaceAttribute>.stride,
                                                         options: .storageModeShared) else { throw CocoaError(.fileReadTooLarge) }
                let surface = attributes.contents().bindMemory(to: LayerSurfaceAttribute.self, capacity: vertexCount)
                if normalBytes == 0 {
                    let normals = LayerSurface.smoothNormals(positions: worldPositions.prefix(n), indices: mesh.indices)
                    for i in 0..<n { surface[i] = LayerSurfaceAttribute(normal: normals[i]) }
                } else {
                    let normals = base.advanced(by: normalsStart).assumingMemoryBound(to: Float.self)
                    for i in 0..<n {
                        surface[i] = LayerSurfaceAttribute(normal: SIMD3(normals[3*i], normals[3*i+1], normals[3*i+2]),
                                                           usesFloatNormal: true)
                    }
                }
                for i in stride(from: n, to: vertexCount, by: 4) {
                    let normal = LayerSurface.rimNormal(worldPositions[i], worldPositions[i + 1], worldPositions[i + 2])
                    let attribute = LayerSurfaceAttribute(normal: normal)
                    for j in i..<i + 4 { surface[j] = attribute }
                }
                #if DEBUG
                if record { normalTime += CACurrentMediaTime() - normalsStarted }
                #endif
                if track == nil, layout != nil, LayerContactAO.includes(mesh),
                   let stored = aoReader?.next(count: vertexCount) {
                    loadedAO.append(result.batches.count)
                    stored.withUnsafeBytes { bytes in
                        let values = bytes.bindMemory(to: UInt8.self)
                        for i in 0..<vertexCount {
                            surface[i].aoLocal = values[2 * i]
                            surface[i].aoAll = values[2 * i + 1]
                        }
                    }
                }
                if mode == .region && track == nil {
                    #if DEBUG
                    let terrainStarted = record ? CACurrentMediaTime() : 0
                    #endif
                    var faces = [LayerTerrainTriangle]()
                    faces.reserveCapacity(indexCount / 3)
                    for i in stride(from: 0, to: mesh.indices.count - mesh.indices.count % 3, by: 3) {
                        let a = Int(mesh.indices[i]), b = Int(mesh.indices[i + 1]), c = Int(mesh.indices[i + 2])
                        guard max(a, b, c) < n else { continue }
                        faces.append(LayerTerrainTriangle(a: worldPositions[a], b: worldPositions[c], c: worldPositions[b],
                            gameElevations: SIMD3(positions[a].w, positions[c].w, positions[b].w)))
                    }
                    for i in stride(from: n, to: vertexCount, by: 4) {
                        let a = worldPositions[i], b = worldPositions[i + 1], c = worldPositions[i + 2], d = worldPositions[i + 3]
                        faces.append(LayerTerrainTriangle(a: a, b: b, c: c, rim: true,
                            gameElevations: SIMD3(positions[i].w, positions[i + 1].w, positions[i + 2].w)))
                        faces.append(LayerTerrainTriangle(a: b, b: d, c: c, rim: true,
                            gameElevations: SIMD3(positions[i + 1].w, positions[i + 3].w, positions[i + 2].w)))
                    }
                    result.terrain.append(LayerTerrainMesh(tree: try LayerTerrainBVH(faces), batch: result.batches.count, landmark: mesh.landmark))
                    #if DEBUG
                    if record { terrainTime += CACurrentMediaTime() - terrainStarted }
                    #endif
                }
                var percentile = SIMD2<Float>.zero
                if !landmark && mode == .region {
                    if let stats = mesh.terrainStatistics {
                        percentile = stats.renderPercentiles
                    } else {
                        let heights = mesh.positions.map(\.y).sorted()
                        percentile = SIMD2(heights[(n-1)/10], heights[(n-1)*9/10])
                    }
                    if track == nil {
                        for i in 0..<n {
                            let projected = projectTerrain(worldPositions[i])
                            result.terrainExtent.include(projected)
                            result.terrainOutline.include(projected)
                        }
                    }
                } else if landmark && track == nil && scene.landmarkFitPoints.isEmpty && result.landmarks.count < 8192 {
                    let step = Swift.max(1, n / 1024)
                    result.landmarks += stride(from: 0, to: n, by: step).map { worldPositions[$0] }
                }
                var ranges = Self.drawRanges(mesh, tint: tint)
                if !rimEdges.isEmpty { ranges.append(DrawRange(start: mesh.indices.count, count: rimEdges.count * 6, tint: tint)) }
                // Metal requires four-byte aligned index buffer offsets even for UInt16 draws.
                let width = !rimEdges.isEmpty || (mesh.indices.byteWidth == 2 && ranges.contains(where: { !$0.start.isMultiple(of: 2) }))
                    ? 4 : mesh.indices.byteWidth
                var indices: MTLBuffer?
                var indexOffset = 0
                if width == mesh.indices.byteWidth && rimEdges.isEmpty {
                    // Reuse file-backed pages for substantial immutable index spans. Small spans fit ordinary buffers.
                    if device.hasUnifiedMemory, mesh.indices.count * width >= 256 * 1024 {
                        mesh.indices.withMappedPages { base, length, offset, owner in
                            indices = device.makeBuffer(bytesNoCopy: base, length: length, options: .storageModeShared) { _, _ in
                                withExtendedLifetime(owner) {}
                            }
                            if indices != nil { indexOffset = offset }
                        }
                    }
                    if indices == nil {
                        indices = mesh.indices.withUnsafeBytes { bytes in
                            device.makeBuffer(bytes: bytes.baseAddress!, length: bytes.count, options: .storageModeShared)
                        }
                    }
                } else {
                    indices = device.makeBuffer(length: indexCount * 4, options: .storageModeShared)
                    if let indices {
                        let values = indices.contents().bindMemory(to: UInt32.self, capacity: indexCount)
                        for (i, value) in mesh.indices.enumerated() { values[i] = value }
                        for i in rimEdges.indices {
                            let a = UInt32(n + i * 4), j = mesh.indices.count + i * 6
                            values[j] = a; values[j + 1] = a + 1; values[j + 2] = a + 2
                            values[j + 3] = a + 1; values[j + 4] = a + 3; values[j + 5] = a + 2
                        }
                    }
                }
                guard let indices else { throw CocoaError(.fileReadTooLarge) }
                result.animates = result.animates || track != nil || mesh.rotor != nil
                if track != nil && ranges.contains(where: { $0.tint.w >= 1 }) { result.hasShadowMechanisms = true }
                let batch = Batch(worldPositions: worldPositions, surfaceAttributes: attributes, indices: indices, indexWidth: width, indexOffset: indexOffset,
                    count: indexCount, texture: texture, effectsTexture: effects, geometry: mesh, area: index,
                    tier: mesh.floor.flatMap { tiers[$0] }, track: track, trackTiers: trackTiers, percentile: percentile,
                    center: (minimum + maximum) * 0.5, halfExtent: (maximum - minimum) * 0.5,
                    tint: tint, dialStyle: dialStyle, ranges: ranges)
                result.batches.append(batch)
                return batch
            }

            for mesh in scene.meshes { _ = try append(mesh, track: nil) }
            if mode != .dial {
                for item in scene.mechanisms {
                    let track = LayerMechanismTrack(item: item, frame: frame)
                    let key = item.body.flatMap { body in
                        scene.rockModels[body.model].map { _ in BodyKey(kind: item.kind, model: body.model,
                            scale: body.scale, rotation: body.rotation, floor: item.floors.first ?? 0) }
                    }
                    if let key, let original = bodies[key] {
                        _ = try append(original.geometry, track: track, sharing: original)
                    } else if let mesh = track.geometry(scene: scene), let batch = try append(mesh, track: track), let key {
                        bodies[key] = batch
                    }
                }
            }
        }
        // Adjacent identical moving bodies retain the original primitive order in one instanced draw.
        // Keep the model matrices inside Metal's 4 KiB inline constant allocation.
        var start = 0
        while start < result.batches.count {
            let first = result.batches[start]
            var end = start + 1
            if first.track != nil {
                while end < result.batches.count, end - start < 64, result.batches[end].indices === first.indices { end += 1 }
            }
            result.drawRuns.append(start..<end)
            start = end
        }
        let a = frame.world(lo), b = frame.world(hi)
        result.min = simd_min(a,b)
        result.max = simd_max(a,b)
        if aoReader?.isComplete == false {
            for i in loadedAO {
                let batch = result.batches[i]
                let surface = batch.surfaceAttributes.contents().assumingMemoryBound(to: LayerSurfaceAttribute.self)
                for j in batch.worldPositions.indices {
                    surface[j].aoLocal = 255
                    surface[j].aoAll = 255
                }
            }
        }
        #if DEBUG
        if record {
            NSLog("[LayerPrepare] layout=%@ level=%@ prepare.ms=%.3f normals.ms=%.3f AO.open.ms=%.3f BVH.ms=%.3f AO.complete=%@",
                  mode.rawValue, first.level, (CACurrentMediaTime() - startTime) * 1000, normalTime * 1000,
                  aoTime * 1000, terrainTime * 1000, String(aoReader?.isComplete == true))
        }
        #endif
        return result
    }

    // Pack only verified grayscale assets. Unsupported ImageIO layouts use the standard loader.
    private func compactTexture(_ image: CGImage, channels: Int) -> MTLTexture? {
        guard channels == 1 || channels == 2, image.bitsPerComponent == 8, image.bitsPerPixel == 32,
              image.bitmapInfo.intersection(.byteOrderMask) == .byteOrderDefault,
              image.alphaInfo == .last || image.alphaInfo == .noneSkipLast,
              image.colorSpace?.name == CGColorSpace.sRGB, let data = image.dataProvider?.data,
              let raw = CFDataGetBytePtr(data) else { return nil }
        let w = image.width, h = image.height, row = (w * channels + 255) & ~255
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: channels == 1 ? .r8Unorm : .rg8Unorm,
            width: w, height: h, mipmapped: true)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .private
        guard let staging = device.makeBuffer(length: row * h, options: .storageModeShared),
              let texture = device.makeTexture(descriptor: descriptor),
              let command = queue.makeCommandBuffer(), let blit = command.makeBlitCommandEncoder() else { return nil }
        let destination = staging.contents()
        for y in 0..<h {
            let source = raw + (h - 1 - y) * image.bytesPerRow
            let target = destination.advanced(by: y * row)
            if channels == 1 {
                var input = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: source), height: 1, width: UInt(w), rowBytes: image.bytesPerRow)
                var output = vImage_Buffer(data: target, height: 1, width: UInt(w), rowBytes: row)
                vImageExtractChannel_ARGB8888(&input, &output, 0, vImage_Flags(kvImageDoNotTile))
            } else {
                let values = target.assumingMemoryBound(to: UInt8.self)
                for x in 0..<w {
                    values[x*2] = source[x*4]
                    values[x*2+1] = source[x*4+3]
                }
            }
        }
        blit.copy(from: staging, sourceOffset: 0, sourceBytesPerRow: row, sourceBytesPerImage: row * h,
            sourceSize: MTLSizeMake(w,h,1), to: texture, destinationSlice: 0, destinationLevel: 0,
            destinationOrigin: MTLOriginMake(0,0,0))
        blit.generateMipmaps(for: texture)
        blit.endEncoding()
        command.commit()
        return texture
    }

    private static func drawRanges(_ mesh: LayerSceneMesh, tint: SIMD4<Float>) -> [DrawRange] {
        var result = [DrawRange](), start = 0
        func append(_ start: Int, _ count: Int, _ color: SIMD4<Float>) {
            if count > 0 { result.append(DrawRange(start: start, count: count, tint: color)) }
        }
        for style in mesh.styles {
            guard style.start >= start, style.count >= 0, style.start <= mesh.indices.count - style.count else { continue }
            append(start, style.start - start, tint)
            let rgb = style.color ?? 0xffffff
            append(style.start, style.count, SIMD4(Float((rgb >> 16) & 255) / 255,
                Float((rgb >> 8) & 255) / 255, Float(rgb & 255) / 255, style.opacity ?? tint.w))
            start = style.start + style.count
        }
        append(start, mesh.indices.count - start, tint)
        return result
    }

    struct AreaFocus {
        private(set) var selected: Int?
        private var start = -Double.infinity
        private var previous = [SIMD2<Float>]()

        mutating func select(_ area: Int?, count: Int, time: Double, animated: Bool) {
            guard selected != area else { return }
            previous = (0..<count).map { value(for: $0, at: time) }
            selected = area
            start = animated ? time : -.infinity
        }

        func isAnimating(at time: Double) -> Bool { time - start < 0.18 }

        func value(for area: Int, at time: Double) -> SIMD2<Float> {
            let target: SIMD2<Float> = selected == area ? [1, 0] : selected == nil ? .zero : [0, 1]
            guard previous.indices.contains(area), isAnimating(at: time) else { return target }
            let t = Float(max(0, (time - start) / 0.18))
            return simd_mix(previous[area], target, SIMD2(repeating: t * t * (3 - 2 * t)))
        }
    }

    func encode(_ encoder: MTLRenderCommandEncoder, data: Prepared, scenes: [LayerSceneData], projection: simd_float4x4,
                mode: LayerRenderMode, floor: Int?, showsLandmarks: Bool, normalize: Bool, dark: Bool,
                elapsed: Float, elevationSlice: Float? = nil, pickPipeline: MTLRenderPipelineState? = nil, opacity: Float = 1,
                terrainOnly: Bool = false, focus: AreaFocus = AreaFocus(), timestamp: Double = 0,
                shadow: LayerShadowCache.Map? = nil) {
        guard opacity > 0 else { return }
        let pick = pickPipeline != nil
        var projection = projection
        var identity = matrix_identity_float4x4
        encoder.setVertexBytes(&projection, length: 64, index: 1)
        encoder.setVertexBytes(&identity, length: 64, index: 2)
        let direction = -SIMD3(projection[0].z, projection[1].z, projection[2].z)
        let view = simd_normalize(direction)
        encoder.setRenderPipelineState(pickPipeline ?? pipelines.surface)
        if !pick {
            var uniforms = shadow?.uniforms ?? LayerShadowCache.Uniforms()
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<LayerShadowCache.Uniforms>.stride, index: 3)
            encoder.setFragmentTexture(shadow?.texture ?? fallbackDepth, index: 2)
        }
        var usingDecal = false
        var usingModel = false
        for translucent in [false, true] {
            if pick && translucent { break }
            encoder.setDepthStencilState(translucent ? pipelines.transparentDepth : pipelines.opaqueDepth)
            for run in data.drawRuns {
                let index = run.lowerBound, batch = data.batches[index]
                let mesh = batch.geometry
                let landmark = mesh.landmark
                if pick && batch.track != nil { continue }
                if terrainOnly && (batch.track != nil || landmark) { continue }
                if landmark && !showsLandmarks && mode != .dial { continue }
                let slice = mode == .region ? elevationSlice : nil
                let span = scenes[batch.area].elevation
                let visibility = Self.surfaceVisibility(batch, mode: mode, span: span, floor: floor, slice: slice)
                let slicesBase = visibility.band != nil
                if run.count == 1, batch.track != nil, let floor, !batch.trackTiers.contains(floor) { continue }
                let muted = visibility.muted
                let decalPass = mode == .dial && batch.texture != nil
                let landmarkPass = landmark && mode != .dial
                if pick && decalPass { continue }
                if !slicesBase && translucent != (decalPass || landmarkPass || muted) { continue }
                let limits = mode == .mesh && normalize ? data.elevation : span
                let adjustment: Float = mesh.floor == 0 && mode == .region ? 0.9 : 1
                let instanceCount: Int
                if run.count > 1 {
                    instanceCount = withUnsafeTemporaryAllocation(of: simd_float4x4.self, capacity: run.count) { models in
                        var count = 0
                        for i in run {
                            let item = data.batches[i]
                            if let floor, !item.trackTiers.contains(floor) { continue }
                            let model = item.track!.transform(at: elapsed)
                            if Self.outside(item, matrix: projection * model) { continue }
                            models[count] = model
                            count += 1
                        }
                        if count > 0 { encoder.setVertexBytes(models.baseAddress!, length: count * 64, index: 2) }
                        return count
                    }
                    if instanceCount == 0 { continue }
                    usingModel = true
                } else {
                    instanceCount = 1
                    var model = Self.model(batch, frame: data.frame, elapsed: elapsed)
                    let transformed = batch.track != nil || (mesh.rotor != nil && elapsed > 0)
                    let clip = transformed ? projection * model : projection
                    if Self.outside(batch, matrix: clip) { continue }
                    if transformed || usingModel {
                        encoder.setVertexBytes(&model, length: 64, index: 2)
                        usingModel = transformed
                    }
                }
                if !pick && usingDecal != decalPass {
                    encoder.setRenderPipelineState(decalPass ? pipelines.additiveDecal : pipelines.surface)
                    usingDecal = decalPass
                }
                // Opaque floors keep writing depth throughout the portal dissolve.
                let ditherFloor = !translucent && !landmark && batch.track == nil && mode == .region
                let alpha: Float = (muted || slicesBase && translucent ? 0.13 : 1) * (ditherFloor ? 1 : opacity)
                let roughness: Float = if landmark { 0.90 } else {
                    switch batch.track?.item.kind {
                    case "rock": 0.95
                    case "board": 0.82
                    case "lotus": 0.72
                    default: 0.85
                    }
                }
                let emphasis = mode == .mesh && batch.track == nil && !landmark ? focus.value(for: batch.area, at: timestamp) : .zero
                var uniforms = Uniforms(range: SIMD4(limits.x, limits.y, adjustment, Float(index + 1)), tint: batch.tint,
                    options: SIMD4(landmark || mode == .dial || batch.track != nil ? 1 : 0, dark ? 1 : 0, alpha, batch.dialStyle),
                    slice: SIMD4(visibility.band?.x ?? 0, visibility.band?.y ?? 0,
                                 slicesBase ? (translucent ? -1 : 1) : 0, ditherFloor ? opacity : 1),
                    view: SIMD4(view, scenes[batch.area].regionKey == "Valley_4" ? 1 : 0),
                    surface: SIMD4(roughness, emphasis.x, emphasis.y, mode == .mesh ? 1 : 0),
                    ao: SIMD4(muted || slicesBase ? 0 : floor != nil && mode == .region ? 1 : 2, 0, 0, 0))
                let buffer = batch.worldPositions.buffer
                encoder.setVertexBuffer(buffer, offset: 0, index: 0)
                let indexType: MTLIndexType = batch.indexWidth == 2 ? .uint16 : .uint32
                if pick {
                    encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                    encoder.drawIndexedPrimitives(type: .triangle, indexCount: batch.count, indexType: indexType,
                                                  indexBuffer: batch.indices, indexBufferOffset: batch.indexOffset)
                    continue
                }
                encoder.setVertexBuffer(batch.surfaceAttributes, offset: 0, index: 3)
                encoder.setFragmentBuffer(buffer, offset: 0, index: 2)
                encoder.setFragmentTexture(batch.texture ?? white, index: 0)
                encoder.setFragmentTexture(batch.effectsTexture ?? white, index: 1)
                for range in batch.ranges {
                    uniforms.tint = range.tint
                    encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                    encoder.drawIndexedPrimitives(type: .triangle, indexCount: range.count, indexType: indexType,
                        indexBuffer: batch.indices, indexBufferOffset: batch.indexOffset + range.start * batch.indexWidth, instanceCount: instanceCount)
                }
            }
        }
    }

    private static func surfaceVisibility(_ batch: Batch, mode: LayerRenderMode, span: SIMD2<Float>, floor: Int?,
                                          slice: Float?) -> (band: SIMD2<Float>?, muted: Bool) {
        if let slice {
            let half = max(8, min(30, (span.y - span.x) * 0.06))
            if batch.geometry.floor == 0 && batch.percentile.y - batch.percentile.x > 2 * half {
                return (SIMD2(slice - half, slice + half), false)
            }
            return (nil, batch.track == nil && (batch.percentile.y < slice - half || batch.percentile.x > slice + half))
        }
        return (nil, batch.track == nil && mode == .region && floor != nil && batch.tier != floor)
    }

    func encodeShadow(_ encoder: MTLRenderCommandEncoder, data: Prepared, scenes: [LayerSceneData],
                      projection: simd_float4x4, mode: LayerRenderMode, floor: Int?, slice: Float?, staticPose: Float?) {
        encoder.setRenderPipelineState(pipelines.shadow)
        encoder.setDepthStencilState(pipelines.opaqueDepth)
        var projection = projection
        encoder.setVertexBytes(&projection, length: 64, index: 1)
        for batch in data.batches where !batch.geometry.landmark && batch.geometry.rotor == nil {
            let visibility = Self.surfaceVisibility(batch, mode: mode, span: scenes[batch.area].elevation,
                                                    floor: floor, slice: slice)
            guard !visibility.muted else { continue }
            var model = matrix_identity_float4x4
            if let track = batch.track {
                guard let staticPose else { continue }
                if let floor, !batch.trackTiers.contains(floor) { continue }
                model = track.transform(at: staticPose)
            }
            guard !Self.outside(batch, matrix: projection * model) else { continue }
            encoder.setVertexBytes(&model, length: 64, index: 2)
            encoder.setVertexBuffer(batch.worldPositions.buffer, offset: 0, index: 0)
            var band = SIMD4<Float>(visibility.band?.x ?? 0, visibility.band?.y ?? 0, visibility.band == nil ? 0 : 1, 0)
            encoder.setFragmentBytes(&band, length: 16, index: 0)
            let indexType: MTLIndexType = batch.indexWidth == 2 ? .uint16 : .uint32
            for range in batch.ranges where range.tint.w >= 1 {
                encoder.drawIndexedPrimitives(type: .triangle, indexCount: range.count, indexType: indexType,
                    indexBuffer: batch.indices, indexBufferOffset: batch.indexOffset + range.start * batch.indexWidth)
            }
        }
    }

    static func model(_ batch: Batch, frame: LayerWorldFrame, elapsed: Float) -> simd_float4x4 {
        var model = batch.track?.transform(at: elapsed) ?? matrix_identity_float4x4
        if let rotor = batch.geometry.rotor, elapsed > 0 {
            let pivot = frame.world(rotor.pivot)
            let axis = simd_normalize(SIMD3<Float>(-rotor.axis.x, -rotor.axis.y, rotor.axis.z))
            var angle = elapsed * rotor.speed
            if let motion = rotor.motion, !motion.angles.isEmpty {
                let frame = elapsed * motion.frameRate
                let now = Int(frame) % motion.angles.count, next = (now + 1) % motion.angles.count
                let delta = motion.angles[next] - motion.angles[now]
                angle = motion.angles[now] + atan2(sin(delta), cos(delta)) * (frame - floorf(frame))
            }
            model = simd_float4x4(simd_quatf(angle: angle, axis: axis))
            model.columns.3 = SIMD4(pivot, 1) - model * SIMD4(pivot, 0)
        }
        return model
    }

    static func terrainVisibility(_ mesh: LayerTerrainMesh, data: Prepared, span: SIMD2<Float>, floor: Int?,
                                  slice: Float?, landmarks: Bool, elapsed: Float) -> LayerTerrainVisibility {
        let batch = data.batches[mesh.batch]
        let half = max(8, min(30, (span.y - span.x) * 0.06))
        let clipsBase = slice != nil && batch.geometry.floor == 0 && batch.percentile.y - batch.percentile.x > 2 * half
        let muted = slice.map { !clipsBase && (batch.percentile.y < $0 - half || batch.percentile.x > $0 + half) }
            ?? (floor != nil && batch.tier != floor)
        let clip = clipsBase ? slice.map { SIMD2($0 - half, $0 + half) } : nil
        let visible = mesh.landmark ? landmarks && batch.ranges.contains { $0.tint.w > 0 } : !muted && batch.tint.w >= 1
        let inverse = batch.geometry.rotor != nil && elapsed > 0 ? model(batch, frame: data.frame, elapsed: elapsed).inverse : matrix_identity_float4x4
        return LayerTerrainVisibility(eligible: visible, clip: clip, inverse: inverse)
    }

    // Orthographic clip-space bounds include every vertex, including transformed moving bodies.
    private static func outside(_ batch: Batch, matrix m: simd_float4x4) -> Bool {
        let c = m * SIMD4(batch.center, 1)
        let h = batch.halfExtent
        let r = abs(m[0]) * h.x + abs(m[1]) * h.y + abs(m[2]) * h.z
        let epsilon = (abs(c) + r + abs(m[3]) + 1) * (8 * Float.ulpOfOne)
        let lo = c - r - epsilon, hi = c + r + epsilon
        return hi.x < -1 || lo.x > 1 || hi.y < -1 || lo.y > 1 || hi.z < 0 || lo.z > 1
    }

    private final class PickTargets: Sendable {
        struct Pair {
            let color, depth: MTLTexture
        }
        @MainActor var available: Pair?
        @MainActor func take(device: MTLDevice) -> Pair? {
            if let available {
                self.available = nil
                return available
            }
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: 1, height: 1, mipmapped: false)
            desc.usage = .renderTarget
            desc.storageMode = .shared
            guard let color = device.makeTexture(descriptor: desc) else { return nil }
            desc.pixelFormat = .depth32Float
            desc.storageMode = device.supportsFamily(.apple1) ? .memoryless : .private
            guard let depth = device.makeTexture(descriptor: desc) else { return nil }
            return Pair(color: color, depth: depth)
        }
    }

    private static func pickingPipeline(for device: MTLDevice) throws -> MTLRenderPipelineState {
        try pickingCache.value(for: ObjectIdentifier(device)) {
            let library = try MetalShaders.library(for: device)
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "layerHitVertex")
            descriptor.fragmentFunction = library.makeFunction(name: "layerHit")
            descriptor.colorAttachments[0].pixelFormat = .rgba32Float
            descriptor.depthAttachmentPixelFormat = .depth32Float
            return try device.makeRenderPipelineState(descriptor: descriptor)
        }
    }

    /// Only a hit test needs the single-sample floating-point pipeline.
    @MainActor func hit(at point: CGPoint, size: CGSize, matrix: simd_float4x4, data: Prepared, scenes: [LayerSceneData],
             mode: LayerRenderMode, floor: Int?, elevationSlice: Float? = nil, completion: @escaping @MainActor (Hit?) -> Void) {
        guard size.width > 0, size.height > 0 else { completion(nil); return }
        Self.pickingQueue.async { [device] in
            let result = Result { try Self.pickingPipeline(for: device) }
            DispatchQueue.main.async {
                switch result {
                case .success(let pipeline):
                    self.renderHit(pipeline: pipeline, at: point, size: size, matrix: matrix, data: data, scenes: scenes,
                                   mode: mode, floor: floor, elevationSlice: elevationSlice, completion: completion)
                case .failure(let error):
                    NSLog("3D Lite Metal picking: %@", error.localizedDescription)
                    completion(nil)
                }
            }
        }
    }

    /// Overlapping requests retain independent readback targets.
    @MainActor private func renderHit(pipeline: MTLRenderPipelineState, at point: CGPoint, size: CGSize, matrix: simd_float4x4,
             data: Prepared, scenes: [LayerSceneData], mode: LayerRenderMode, floor: Int?, elevationSlice: Float?,
             completion: @escaping @MainActor (Hit?) -> Void) {
        guard let command = queue.makeCommandBuffer(), let pair = pickTargets.take(device: device) else { completion(nil); return }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = pair.color
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.depthAttachment.texture = pair.depth
        pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.clearDepth = 1
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { completion(nil); return }
        let w = Float(size.width), h = Float(size.height)
        var crop = matrix_identity_float4x4
        crop.columns.0.x = w
        crop.columns.1.y = h
        crop.columns.3.x = w - 2 * Float(point.x)
        crop.columns.3.y = 2 * Float(point.y) - h
        encode(encoder, data: data, scenes: scenes, projection: crop * matrix, mode: mode, floor: floor,
               showsLandmarks: false, normalize: false, dark: false, elapsed: 0, elevationSlice: elevationSlice, pickPipeline: pipeline)
        encoder.endEncoding()
        command.addCompletedHandler { [pickTargets] finished in
            var pixel = SIMD4<Float>.zero
            if finished.status == .completed {
                pair.color.getBytes(&pixel, bytesPerRow: 16, from: MTLRegionMake2D(0,0,1,1), mipmapLevel: 0)
            }
            let index = Int(pixel.w) - 1
            let hit: Hit? = data.batches.indices.contains(index) ? (SIMD3(pixel.x,pixel.y,pixel.z), data.batches[index]) : nil
            Task { @MainActor in
                if pickTargets.available == nil { pickTargets.available = pair }
                completion(hit)
            }
        }
        command.commit()
    }

    @MainActor private final class SpriteStream {
        final class Slot {
            let buffer: MTLBuffer
            var lastUse: MTLCommandBuffer?
            init(_ buffer: MTLBuffer) { self.buffer = buffer }
            var writable: Bool {
                guard let lastUse else { return true }
                return lastUse.status == .completed || lastUse.status == .error
            }
        }

        private var slots = [Slot]()
        private var current: Slot?
        nonisolated init() {}

        func clear() {
            current = nil
            slots.removeAll()
        }

        func buffer(for sprites: [LayerSprite], changed: Bool, command: MTLCommandBuffer) -> MTLBuffer? {
            if !changed, let current {
                current.lastUse = command
                return current.buffer
            }
            current = nil
            let length = sprites.count * MemoryLayout<LayerSprite>.stride
            let slot: Slot
            if let available = slots.first(where: { $0.writable && $0.buffer.length >= length }) {
                slot = available
            } else {
                if let undersized = slots.firstIndex(where: { $0.writable }) { slots.remove(at: undersized) }
                guard slots.count < 3,
                      let buffer = command.device.makeBuffer(length: (length + 4095) & ~4095, options: .storageModeShared) else { return nil }
                slot = Slot(buffer)
                slots.append(slot)
            }
            sprites.withUnsafeBytes { bytes in
                slot.buffer.contents().copyMemory(from: bytes.baseAddress!, byteCount: bytes.count)
            }
            slot.lastUse = command
            current = slot
            return slot.buffer
        }
    }

    @MainActor func discardSpriteBuffers() { spriteStream.clear() }

    @MainActor func drawSprites(_ encoder: MTLRenderCommandEncoder, overlays: LayerOverlays, atlas: MarkerAtlas,
                                size: CGSize, projection: simd_float4x4, opacity: Float = 1,
                                command: MTLCommandBuffer, projectionChanged: Bool) {
        guard opacity > 0, !overlays.sprites.isEmpty, let table = atlas.table, let texture = atlas.texture, size.width > 0, size.height > 0 else { return }
        var projection = projection
        var viewport = SIMD2<Float>(Float(size.width),Float(size.height))
        var opacity = opacity
        encoder.setFragmentBytes(&opacity, length: MemoryLayout<Float>.size, index: 0)
        encoder.setRenderPipelineState(pipelines.sprite)
        encoder.setDepthStencilState(pipelines.transparentDepth)
        encoder.setVertexBuffer(table, offset: 0, index: 1)
        encoder.setVertexBytes(&projection, length: MemoryLayout<simd_float4x4>.stride, index: 2)
        encoder.setVertexBytes(&viewport, length: MemoryLayout<SIMD2<Float>>.stride, index: 3)
        encoder.setFragmentTexture(texture, index: 0)
        let stride = MemoryLayout<LayerSprite>.stride
        let count = overlays.sprites.count
        if count > 4096 / stride {
            if let buffer = spriteStream.buffer(for: overlays.sprites, changed: projectionChanged, command: command) {
                encoder.setVertexBuffer(buffer, offset: 0, index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: count)
                return
            }
        } else {
            spriteStream.clear()
        }
        // Inline storage also handles a burst with all three reusable buffers in flight.
        overlays.sprites.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            for offset in Swift.stride(from: 0, to: overlays.sprites.count, by: 4096/stride) {
                let count = min(4096/stride, overlays.sprites.count - offset)
                encoder.setVertexBytes(base.advanced(by: offset*stride), length: count*stride, index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: count)
            }
        }
    }

}

/// Mechanism meshes are in local game coordinates, while their tracks stay in the scene's display frame.
struct LayerMechanismTrack {
    let item: LayerMechanism
    let path: [SIMD3<Float>]
    let distance: [Float]
    let yaw: Float

    init(item: LayerMechanism, frame: LayerWorldFrame) {
        self.item = item
        let raw = item.path ?? item.center.map { [$0] } ?? []
        path = raw.map(frame.world)
        var stops: [Float] = [0]
        for (a,b) in zip(raw, raw.dropFirst()) { stops.append(stops.last! + simd_distance(a,b)) }
        distance = stops
        let heading = raw.dropFirst().map { $0 - raw[0] }.first { hypot($0.x,$0.z) > 0.01 }
        yaw = heading.map { atan2($0.x,$0.z) } ?? 0
    }

    func transform(at elapsed: Float) -> simd_float4x4 {
        var matrix = matrix_identity_float4x4
        guard let first = path.first else { return matrix }
        if item.kind == "wheel", let axis = item.axis, let period = item.period, period > 0 {
            let point = simd_normalize(SIMD3(-axis.x,-axis.y,axis.z))
            matrix = simd_float4x4(simd_quatf(angle: elapsed * 2 * .pi / period * (item.sign ?? 1), axis: point))
        }
        var position = first
        if path.count > 1, let length = distance.last, length > 0 {
            var d = elapsed * (item.rate ?? 0)
            var backwards = false
            if item.mode == "loop" { d.formTruncatingRemainder(dividingBy: length) }
            if item.mode == "return" {
                d.formTruncatingRemainder(dividingBy: 2*length)
                backwards = d > length
                if backwards { d = 2*length-d }
            }
            d = min(length,d)
            let i = distance.indices.dropFirst().first { distance[$0] >= d } ?? distance.count-1
            let t = (d-distance[i-1])/max(0.0001,distance[i]-distance[i-1])
            position = path[i-1]+(path[i]-path[i-1])*t
            if item.turns == true {
                let direction = path[i]-path[i-1]
                let angle = atan2(direction.x,-direction.z)-yaw+(backwards ? .pi : 0)
                matrix = simd_float4x4(simd_quatf(angle: -angle, axis: [0,1,0]))
            }
        }
        matrix.columns.3 = SIMD4(position,1)
        return matrix
    }

    func geometry(scene: LayerSceneData) -> LayerSceneMesh? {
        var positions = [SIMD3<Float>](), normals = [SIMD3<Float>](), indices = [UInt32]()
        if item.kind == "wheel", let radius = item.radius, let half = item.halfWidth, let axis = item.axis {
            let orientation = simd_quatf(from: SIMD3<Float>(0,0,1), to: simd_normalize(axis))
            let reflection = SIMD3<Float>(1, 1, -1)
            func vertex(_ p: SIMD3<Float>, normal: SIMD3<Float>) {
                positions.append(orientation.act(p) * reflection)
                normals.append(orientation.act(normal) * reflection)
            }
            let tube = max(0.16,radius*0.033)
            // Two rim tori with eight spokes match the authored wheel assembly.
            for z in [-half, half] {
                let start = UInt32(positions.count)
                for ring in 0..<48 {
                    let angle = Float(ring)*2 * .pi/48
                    for side in 0..<6 {
                        let theta = Float(side)*2 * .pi/6
                        let r = radius+tube*cos(theta)
                        vertex(SIMD3(r*cos(angle),r*sin(angle),z+tube*sin(theta)),
                               normal: SIMD3(cos(theta)*cos(angle), cos(theta)*sin(angle), sin(theta)))
                        let a = start+UInt32(ring*6+side), b = start+UInt32(((ring+1)%48)*6+side)
                        let c = start+UInt32(((ring+1)%48)*6+(side+1)%6), d = start+UInt32(ring*6+(side+1)%6)
                        indices += [a,b,c,a,c,d]
                    }
                }
            }
            func box(_ center: SIMD3<Float>, _ extents: SIMD3<Float>, _ angle: Float) {
                func rotate(_ p: SIMD3<Float>) -> SIMD3<Float> {
                    [p.x * cos(angle) - p.y * sin(angle), p.x * sin(angle) + p.y * cos(angle), p.z]
                }
                let corners = (0..<8).map { i in
                    SIMD3<Float>(i & 1 == 0 ? -1 : 1, i & 2 == 0 ? -1 : 1, i & 4 == 0 ? -1 : 1) * extents + center
                }
                let faces = [[0,1,3,2], [4,6,7,5], [0,4,5,1], [2,3,7,6], [0,2,6,4], [1,5,7,3]]
                for face in faces {
                    let base = UInt32(positions.count)
                    let a = corners[face[0]], b = corners[face[1]], c = corners[face[2]]
                    let normal = rotate(LayerSurface.unitNormal(simd_cross(c - a, b - a)))
                    for i in face { vertex(rotate(corners[i]), normal: normal) }
                    indices += [base, base + 1, base + 2, base, base + 2, base + 3]
                }
            }
            box(.zero,[tube,tube,half+tube],0)
            for i in 0..<8 {
                let angle = Float(i)*2 * .pi/8
                box([radius*0.5,0,0],[radius*0.5,tube*0.5,tube*0.5],angle)
                box([radius,0,0],[tube*0.5,radius*0.07,half],angle)
            }
        } else {
            let source = item.body.flatMap { scene.rockModels[$0.model] }
            let vertices = source?.vertices ?? item.vertices ?? []
            indices = source?.indices ?? item.indices ?? []
            guard !vertices.isEmpty else { return nil }
            let degrees = (item.body?.rotation ?? .zero) * (.pi/180)
            let rotation = simd_quatf(angle: degrees.y, axis: [0,1,0]) * simd_quatf(angle: degrees.x, axis: [1,0,0]) * simd_quatf(angle: degrees.z, axis: [0,0,1])
            for i in stride(from: 0, to: vertices.count-2, by: 3) {
                positions.append([vertices[i],vertices[i+1],vertices[i+2]])
            }
            let scale = item.body?.scale ?? SIMD3(1,1.6,1)
            let top = positions.map(\.y).max() ?? 0
            let deck = item.body == nil ? 0 : rotation.act(SIMD3(0,top*scale.y,0)).y * 0.6
            positions = positions.map { rotation.act($0*scale)*SIMD3(1,1,-1)+SIMD3(0,deck,0) }
            if let sourceNormals = source?.normals, sourceNormals.count == vertices.count,
               scale.x != 0, scale.y != 0, scale.z != 0 {
                normals = stride(from: 0, to: sourceNormals.count - 2, by: 3).map { i in
                    let normal = SIMD3(sourceNormals[i], sourceNormals[i + 1], sourceNormals[i + 2])
                    return rotation.act(normal / scale) * SIMD3(1, 1, -1)
                }
            }
        }
        guard indices.allSatisfy({ Int($0)<positions.count }), !indices.isEmpty else { return nil }
        let color: SIMD4<Float>
        switch item.kind {
        case "rock": color = [0.761,0.706,0.647,1]
        case "lotus": color = [0.514,0.886,0.792,1]
        case "board": color = [0.718,0.792,0.839,1]
        default: color = [1,1,1,0.48]
        }
        return LayerSceneMesh(positions: positions, indices: indices, floor: item.floors.first ?? 0,
                              faces: nil, styles: [], rotor: nil, material: nil, texture: nil, normals: normals,
                              shader: nil, uv: [], tint: color)
    }
}

extension LayerSceneData {
    /// The diorama's shared mountain mesh extends far outside all selectable areas.
    /// The Web camera fits the authored ground objects for each area.
    func framingBounds(mode: LayerRenderMode) -> LayerBounds {
        let fallback = LayerBounds(min: boundsMin, max: boundsMax)
        guard mode == .dial else { return fallback }
        let ground = meshes.filter { $0.texture != nil }
        let areas = ground.isEmpty ? meshes.filter { $0.material == "M_building" } : ground
        var lo = SIMD3<Float>(repeating: .infinity), hi = -lo
        for mesh in areas {
            if let bounds = mesh.bounds {
                lo = simd_min(lo, bounds.min)
                hi = simd_max(hi, bounds.max)
            } else {
                for point in mesh.positions { lo = simd_min(lo,point); hi = simd_max(hi,point) }
            }
        }
        return lo.x.isFinite ? LayerBounds(min: lo, max: hi) : fallback
    }
}

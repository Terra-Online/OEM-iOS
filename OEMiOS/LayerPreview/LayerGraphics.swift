import Accelerate
import ImageIO
import MetalKit
import simd

enum LayerRenderMode: String, CaseIterable { case region, mesh, dial }

/// GPU resources are created off the main actor and shared by the color and picking passes.
struct LayerGraphics {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let surface: MTLRenderPipelineState
    let picking: MTLRenderPipelineState
    let additiveDecal: MTLRenderPipelineState
    let spritePipeline: MTLRenderPipelineState
    let opaqueDepth: MTLDepthStencilState
    let transparentDepth: MTLDepthStencilState
    let samples: Int
    private let spriteStream = SpriteStream()
    private let pickTargets = PickTargets()
    let white: MTLTexture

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
        var animates = false
        var batches: [Batch] = []
        var drawRuns: [Range<Int>] = []
        var terrain: [Positions] = []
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
        var range, tint, options, slice, view: SIMD4<Float>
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
            let library = try device.makeLibrary(source: Self.shader, options: nil)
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
            surface = try device.makeRenderPipelineState(descriptor: desc)
            color.destinationRGBBlendFactor = .one
            additiveDecal = try device.makeRenderPipelineState(descriptor: desc)
            color.destinationRGBBlendFactor = .oneMinusSourceAlpha
            desc.vertexFunction = library.makeFunction(name: "layerSpriteVertex")
            desc.fragmentFunction = library.makeFunction(name: "layerSpriteFragment")
            color.sourceRGBBlendFactor = .one
            spritePipeline = try device.makeRenderPipelineState(descriptor: desc)
            desc.vertexFunction = library.makeFunction(name: "layerVertex")
            desc.fragmentFunction = library.makeFunction(name: "layerHit")
            desc.rasterSampleCount = 1
            color.pixelFormat = .rgba32Float
            color.isBlendingEnabled = false
            picking = try device.makeRenderPipelineState(descriptor: desc)
        } catch {
            NSLog("3D Lite Metal: %@", error.localizedDescription)
            return nil
        }
        let depth = MTLDepthStencilDescriptor()
        depth.depthCompareFunction = .lessEqual
        depth.isDepthWriteEnabled = true
        guard let opaque = device.makeDepthStencilState(descriptor: depth) else { return nil }
        opaqueDepth = opaque
        depth.isDepthWriteEnabled = false
        guard let transparent = device.makeDepthStencilState(descriptor: depth) else { return nil }
        transparentDepth = transparent
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm_srgb, width: 1, height: 1, mipmapped: false)
        guard let white = device.makeTexture(descriptor: descriptor) else { return nil }
        var pixel = UInt32.max
        white.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &pixel, bytesPerRow: 4)
        self.white = white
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
        let frame = LayerWorldFrame(minimum: lo, maximum: hi, level: mode == .region ? first.level : "")
        var result = Prepared(frame: frame, elevation: elevation)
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
            let tiers = Dictionary(uniqueKeysWithValues: scene.floors.map { ($0.id, $0.number) })
            result.portals += scene.portals.map { frame.world($0.position) }
            result.landmarks += scene.landmarkFitPoints.map(frame.world)
            var bodies = [BodyKey: Batch]()
            func append(_ mesh: LayerSceneMesh, track: LayerMechanismTrack?, sharing original: Batch? = nil) throws -> Batch? {
                try Task.checkCancellation()
                guard !mesh.indices.isEmpty, !mesh.positions.isEmpty else { return nil }
                let trackTiers = track?.item.floors.compactMap { tiers[$0] } ?? []
                if let original {
                    let batch = Batch(worldPositions: original.worldPositions, indices: original.indices,
                        indexWidth: original.indexWidth, indexOffset: original.indexOffset, count: original.count, texture: original.texture,
                        effectsTexture: original.effectsTexture, geometry: mesh, area: index, tier: original.tier,
                        track: track, trackTiers: trackTiers, percentile: original.percentile, center: original.center,
                        halfExtent: original.halfExtent, tint: original.tint, dialStyle: original.dialStyle, ranges: original.ranges)
                    result.batches.append(batch)
                    return batch
                }
                let n = mesh.positions.count
                let headerSize = MemoryLayout<Header>.stride
                let normalsStart = headerSize + n * 16
                let normalBytes = mesh.normals.isEmpty ? 0 : n * 12
                let uvStart = (normalsStart + normalBytes + 7) & ~7
                let length = mesh.uv.isEmpty ? normalsStart + normalBytes : uvStart + n * 8
                guard let buffer = device.makeBuffer(length: length, options: .storageModeShared) else {
                    throw CocoaError(.fileReadTooLarge)
                }
                let base = buffer.contents()
                let positions = base.advanced(by: headerSize).bindMemory(to: SIMD4<Float>.self, capacity: n)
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
                if normalBytes > 0 {
                    let normals = base.advanced(by: normalsStart).bindMemory(to: Float.self, capacity: n * 3)
                    mesh.normals.withFloatStorage { source, stride, _ in
                        for i in 0..<n {
                            let v = source.advanced(by: i * stride)
                            normals[3*i] = v[0]
                            normals[3*i+1] = v[1] * 0.625
                            normals[3*i+2] = -v[2]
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
                        texture == nil ? 0 : texture?.pixelFormat == .r8Unorm ? 1 : texture?.pixelFormat == .rg8Unorm ? 2 : 4, 0), textureST: SIMD4(uvScale.x,uvScale.y,uvOffset.x,uvOffset.y),
                    colorA: colors?[decalPass ? "_ContentColor" : terrainMaterial ? "_MountainFresnelColor2" : "_InnerColor"] ?? SIMD4(repeating: terrainMaterial ? 0.27 : 1),
                    colorB: colors?[decalPass ? "_OutlineColor" : terrainMaterial ? "_MountainFresnelColor" : "_OuterColor"] ?? SIMD4(repeating: terrainMaterial ? 0.62 : 0.75),
                    surfaceStyle: SIMD4(params?["_HeightInterval"] ?? 10.42, params?["_TerrainColorIntensity"] ?? 0.46,
                                        params?["_ContourColorIntensity"] ?? 0.48, params?["_Lightness"] ?? 1),
                    lightStyle: SIMD4(params?[terrainMaterial ? "_TerrainFresnelMin" : "_RimMin"] ?? 0.61,
                                      params?[terrainMaterial ? "_TerrainFresnelMax" : "_RimMax"] ?? 1,
                                      params?["_Alpha"] ?? tint.w, material.contains("hull") ? 1 : 0))
                base.storeBytes(of: header, as: Header.self)
                let worldPositions = Positions(buffer: buffer, endIndex: n)
                var percentile = SIMD2<Float>.zero
                if !landmark && mode == .region {
                    if let stats = mesh.terrainStatistics {
                        percentile = stats.renderPercentiles
                    } else {
                        let heights = mesh.positions.map(\.y).sorted()
                        percentile = SIMD2(heights[(n-1)/10], heights[(n-1)*9/10])
                    }
                    if track == nil { result.terrain.append(worldPositions) }
                } else if landmark && track == nil && scene.landmarkFitPoints.isEmpty && result.landmarks.count < 8192 {
                    let step = Swift.max(1, n / 1024)
                    result.landmarks += stride(from: 0, to: n, by: step).map { worldPositions[$0] }
                }
                let ranges = Self.drawRanges(mesh, tint: tint)
                // Metal requires four-byte aligned index buffer offsets even for UInt16 draws.
                let width = mesh.indices.byteWidth == 2 && ranges.contains(where: { !$0.start.isMultiple(of: 2) }) ? 4 : mesh.indices.byteWidth
                var indices: MTLBuffer?
                var indexOffset = 0
                if width == mesh.indices.byteWidth {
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
                    indices = device.makeBuffer(length: mesh.indices.count * 4, options: .storageModeShared)
                    if let indices {
                        let values = indices.contents().bindMemory(to: UInt32.self, capacity: mesh.indices.count)
                        for (i, value) in mesh.indices.enumerated() { values[i] = value }
                    }
                }
                guard let indices else { throw CocoaError(.fileReadTooLarge) }
                result.animates = result.animates || track != nil || mesh.rotor != nil
                let batch = Batch(worldPositions: worldPositions, indices: indices, indexWidth: width, indexOffset: indexOffset,
                    count: mesh.indices.count, texture: texture, effectsTexture: effects, geometry: mesh, area: index,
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

    func encode(_ encoder: MTLRenderCommandEncoder, data: Prepared, scenes: [LayerSceneData], projection: simd_float4x4,
                mode: LayerRenderMode, floor: Int?, showsLandmarks: Bool, normalize: Bool, dark: Bool,
                elapsed: Float, elevationSlice: Float? = nil, pick: Bool = false, opacity: Float = 1, terrainOnly: Bool = false) {
        guard opacity > 0 else { return }
        var projection = projection
        var identity = matrix_identity_float4x4
        encoder.setVertexBytes(&projection, length: 64, index: 1)
        encoder.setVertexBytes(&identity, length: 64, index: 2)
        let direction = -SIMD3(projection[0].z, projection[1].z, projection[2].z)
        let view = simd_normalize(direction)
        encoder.setRenderPipelineState(pick ? picking : surface)
        var usingDecal = false
        var usingModel = false
        for translucent in [false, true] {
            if pick && translucent { break }
            encoder.setDepthStencilState(translucent ? transparentDepth : opaqueDepth)
            for run in data.drawRuns {
                let index = run.lowerBound, batch = data.batches[index]
                let mesh = batch.geometry
                let landmark = mesh.landmark
                if pick && batch.track != nil { continue }
                if terrainOnly && (batch.track != nil || landmark) { continue }
                if landmark && !showsLandmarks && mode != .dial { continue }
                let slice = mode == .region ? elevationSlice : nil
                let span = scenes[batch.area].elevation
                let half = max(8, min(30,(span.y - span.x) * 0.06))
                let slicesBase = slice != nil && mesh.floor == 0 && batch.percentile.y - batch.percentile.x > 2 * half
                if run.count == 1, batch.track != nil, let floor, !batch.trackTiers.contains(floor) { continue }
                let muted = batch.track == nil && (slice.map { !slicesBase && (batch.percentile.y < $0-half || batch.percentile.x > $0+half) }
                    ?? (mode == .region && floor != nil && batch.tier != floor))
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
                    var model = batch.track?.transform(at: elapsed) ?? matrix_identity_float4x4
                    if let rotor = mesh.rotor, elapsed > 0 {
                        let pivot = data.frame.world(rotor.pivot)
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
                    let transformed = batch.track != nil || (mesh.rotor != nil && elapsed > 0)
                    let clip = transformed ? projection * model : projection
                    if Self.outside(batch, matrix: clip) { continue }
                    if transformed || usingModel {
                        encoder.setVertexBytes(&model, length: 64, index: 2)
                        usingModel = transformed
                    }
                }
                if !pick && usingDecal != decalPass {
                    encoder.setRenderPipelineState(decalPass ? additiveDecal : surface)
                    usingDecal = decalPass
                }
                // Opaque floors keep writing depth throughout the portal dissolve.
                let ditherFloor = !translucent && !landmark && batch.track == nil && mode == .region
                let alpha: Float = (muted || slicesBase && translucent ? 0.13 : 1) * (ditherFloor ? 1 : opacity)
                var uniforms = Uniforms(range: SIMD4(limits.x, limits.y, adjustment, Float(index + 1)), tint: batch.tint,
                    options: SIMD4(landmark || mode == .dial || batch.track != nil ? 1 : 0, dark ? 1 : 0, alpha, batch.dialStyle),
                    slice: SIMD4((slice ?? 0)-half, (slice ?? 0)+half, slicesBase ? (translucent ? -1 : 1) : 0, ditherFloor ? opacity : 1),
                    view: SIMD4(view, scenes[batch.area].regionKey == "Valley_4" ? 1 : 0))
                let buffer = batch.worldPositions.buffer
                encoder.setVertexBuffer(buffer, offset: 0, index: 0)
                let indexType: MTLIndexType = batch.indexWidth == 2 ? .uint16 : .uint32
                if pick {
                    encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                    encoder.drawIndexedPrimitives(type: .triangle, indexCount: batch.count, indexType: indexType,
                                                  indexBuffer: batch.indices, indexBufferOffset: batch.indexOffset)
                    continue
                }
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

    /// Only the touched pixel is rasterized. Overlapping requests retain independent readback targets.
    @MainActor func hit(at point: CGPoint, size: CGSize, matrix: simd_float4x4, data: Prepared, scenes: [LayerSceneData],
             mode: LayerRenderMode, floor: Int?, elevationSlice: Float? = nil, completion: @escaping @MainActor (Hit?) -> Void) {
        guard size.width > 0, size.height > 0, let command = queue.makeCommandBuffer(),
              let pair = pickTargets.take(device: device) else { completion(nil); return }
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
               showsLandmarks: false, normalize: false, dark: false, elapsed: 0, elevationSlice: elevationSlice, pick: true)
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
        encoder.setRenderPipelineState(spritePipeline)
        encoder.setDepthStencilState(transparentDepth)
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

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct Header { uint4 offsets; float4 textureST, colorA, colorB, surfaceStyle, lightStyle; };
    struct U { float4 range, tint, options, slice, view; };
    struct Raster { float4 position [[position]]; float3 world; float elevation; float2 uv; float3 normal; };
    vertex Raster layerVertex(uint id [[vertex_id]], uint instance [[instance_id]], device const uchar *bytes [[buffer(0)]],
        constant float4x4 &projection [[buffer(1)]], constant float4x4 *models [[buffer(2)]]) {
        float4x4 model = models[instance];
        device const Header &h = *reinterpret_cast<device const Header *>(bytes);
        float4 p = reinterpret_cast<device const float4 *>(bytes + sizeof(Header))[id];
        float4 world = model * float4(p.xyz, 1);
        float3 normal = 0;
        float2 uv = 0;
        if (h.offsets.x) normal = reinterpret_cast<device const packed_float3 *>(bytes + h.offsets.x)[id];
        if (h.offsets.y) uv = reinterpret_cast<device const float2 *>(bytes + h.offsets.y)[id];
        return {projection * world, world.xyz, p.w, uv * h.textureST.xy + h.textureST.zw, (model * float4(normal,0)).xyz};
    }
    struct Sprite { float4 world, rect; uint slot; float opacity; float2 padding; };
    struct Slot { float4 uv, info; };
    struct Billboard { float4 position [[position]]; float2 uv; uint slice [[flat]]; float opacity; };
    vertex Billboard layerSpriteVertex(uint vertexID [[vertex_id]], uint id [[instance_id]],
        device const Sprite *sprites [[buffer(0)]], device const Slot *table [[buffer(1)]],
        constant float4x4 &projection [[buffer(2)]], constant float2 &size [[buffer(3)]]) {
        Sprite s=sprites[id]; Slot slot=table[s.slot];
        float2 corner=float2(vertexID & 1,vertexID >> 1);
        float4 clip=projection*s.world;
        clip.xy+=(s.rect.xy+corner*s.rect.zw)*float2(2,-2)/size*clip.w;
        clip.z-=clip.w*.00025;
        return {clip,slot.uv.xy+corner*slot.uv.zw,uint(slot.info.z),s.opacity*slot.info.w};
    }
    fragment float4 layerSpriteFragment(Billboard in [[stage_in]], texture2d_array<float> atlas [[texture(0)]],
                                          constant float& opacity [[buffer(0)]]) {
        constexpr sampler smp(filter::linear, address::clamp_to_edge);
        float4 c=atlas.sample(smp,in.uv,in.slice);
        // The shared 2D atlas stores premultiplied sRGB bytes in an unorm texture.
        float3 rgb=c.rgb/max(c.a,.0001);
        c.rgb=select(rgb/12.92,pow((rgb+.055)/1.055,2.4),rgb>.04045)*c.a;
        return c * (in.opacity * opacity);
    }
    bool outsideSlice(Raster in, constant U &u) {
        bool inside=in.elevation>=u.slice.x && in.elevation<=u.slice.y;
        return (u.slice.z>0 && !inside) || (u.slice.z<0 && inside);
    }
    fragment float4 layerHit(Raster in [[stage_in]], constant U &u [[buffer(1)]]) {
        if(outsideSlice(in,u)) discard_fragment();
        return float4(in.world,u.range.w);
    }
    float3 linearRGB(float3 s) { return select(s/12.92, pow((s+0.055)/1.055,2.4), s>0.04045); }
    int bayer2(int2 p) { return ((p.x ^ p.y) << 1) | p.y; }

    fragment float4 layerFragment(Raster in [[stage_in]], constant U &u [[buffer(1)]], device const Header &material [[buffer(2)]], texture2d<float> tex [[texture(0)]], texture2d<float> effects [[texture(1)]]) {
        if(outsideSlice(in,u)) discard_fragment();
        if (u.slice.w < .999) {
            int2 p = int2(in.position.xy) & 3;
            int rank = 4 * bayer2(p & 1) + bayer2(p >> 1);
            if (u.slice.w < (float(rank) + .5) / 16.) discard_fragment();
        }
        constexpr sampler smp(filter::linear, mip_filter::linear, address::repeat);
        float3 n=normalize(cross(dfdy(in.world),dfdx(in.world)));
        if (dot(in.normal,in.normal)>0.0001) n=normalize(in.normal);
        if (dot(n,u.view.xyz)<0) n=-n;
        float t=saturate((in.elevation-u.range.x)/max(1.0,u.range.y-u.range.x));
        float3 middle=linearRGB(float3(86,127,186)/255.0);
        float3 color=t<=0.52 ? mix(linearRGB(float3(155,114,172)/255.0),middle,smoothstep(0.0,0.52,t))
            : mix(middle,linearRGB(float3(223,173,101)/255.0),smoothstep(0.52,1.0,t));
        float4 sample = 1;
        if (material.offsets.z) {
            sample = tex.sample(smp,in.uv);
            if (material.offsets.z == 1) sample = float4(sample.rrr, 1);
            else if (material.offsets.z == 2) sample = float4(sample.rrr, sample.g);
        }
        if(u.options.w>0 && material.lightStyle.w<.5) {
            float facing=saturate(dot(n,u.view.xyz));
            float lo=material.lightStyle.x, hi=material.lightStyle.y;
            float ratio=saturate((facing-lo)/(abs(hi-lo)<.00001 ? .00001 : hi-lo));
            float rim=ratio*ratio*(3-2*ratio);
            float3 rgb=mix(material.colorA.rgb,material.colorB.rgb,rim);
            float alpha=material.lightStyle.z;
            if(u.options.w==4) {
                if(sample.a<.05) discard_fragment();
                float3 content=sample.a*sample.rgb, outline=saturate(sample.a-sample.r);
                rgb=u.view.w>.5 ? content*material.colorB.rgb+outline*material.colorA.rgb : content*material.colorA.rgb+outline*material.colorB.rgb;
                if(max(rgb.r,max(rgb.g,rgb.b))<.002) discard_fragment();
                alpha*=sample.a;
            } else if (u.options.w==2 || u.options.w==3) {
                float spacing=max(.3,material.surfaceStyle.x);
                float phase=abs(fract(in.elevation/spacing+0.5)-0.5)*spacing;
                float gradient=fwidth(in.elevation);
                float coverage=(1.-smoothstep(0.,max(.04,gradient),phase))*smoothstep(.008,.14,gradient);
                float3 ramp=effects.sample(smp,float2(t,.5)).rgb;
                rgb=rgb*material.surfaceStyle.y+ramp*(material.surfaceStyle.z*coverage);
            } else {
                float line=effects.sample(smp,in.position.xy/512.).r;
                rgb+=.06*rim*line;
            }
            return float4(linearRGB(saturate(rgb*material.surfaceStyle.w)),alpha);
        }
        if (u.options.x>0.5) color=sample.rgb*linearRGB(u.tint.rgb);
        else {
            float g=fwidth(in.elevation);
            float d=abs(fract(in.elevation/12.0+0.5)-0.5)*12.0;
            float contour=(1.0-smoothstep(0.0,clamp(g,0.22,1.25),d))*smoothstep(0.06,0.34,g)*(1.0-smoothstep(3.0,8.0,g));
            color*=u.range.z*(1.0-0.3*contour);
        }
        float3 sky=mix(float3(0.91,0.94,1.0),float3(0.41,0.52,0.76),u.options.y);
        float3 key=mix(float3(1,.94,.85),float3(.64,.74,1),u.options.y);
        float hemisphere=mix(.20,.34,saturate(n.y*.5+.5));
        float sun=max(dot(n,normalize(float3(-.55,.67,.46))),0.);
        float fill=max(dot(n,normalize(float3(.45,.26,-.54))),0.);
        float3 lit=color*(sky*hemisphere + key*(.75*sun) + float3(.10,.12,.14)*fill);
        return float4(lit,u.options.z*u.tint.a*sample.a);
    }
    """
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
        var positions = [SIMD3<Float>](), indices = [UInt32]()
        if item.kind == "wheel", let radius = item.radius, let half = item.halfWidth, let axis = item.axis {
            let orientation = simd_quatf(from: SIMD3<Float>(0,0,1), to: simd_normalize(axis))
            func vertex(_ p: SIMD3<Float>) { positions.append(orientation.act(p)*SIMD3(1,1,-1)) }
            let tube = max(0.16,radius*0.033)
            // Two rim tori with eight spokes match the authored wheel assembly.
            for z in [-half, half] {
                let start = UInt32(positions.count)
                for ring in 0..<48 {
                    let angle = Float(ring)*2 * .pi/48
                    for side in 0..<6 {
                        let theta = Float(side)*2 * .pi/6
                        let r = radius+tube*cos(theta)
                        vertex(SIMD3(r*cos(angle),r*sin(angle),z+tube*sin(theta)))
                        let a = start+UInt32(ring*6+side), b = start+UInt32(((ring+1)%48)*6+side)
                        let c = start+UInt32(((ring+1)%48)*6+(side+1)%6), d = start+UInt32(ring*6+(side+1)%6)
                        indices += [a,b,c,a,c,d]
                    }
                }
            }
            func box(_ center: SIMD3<Float>, _ extents: SIMD3<Float>, _ angle: Float) {
                let base = UInt32(positions.count)
                for i in 0..<8 {
                    let p = SIMD3<Float>(i&1 == 0 ? -1 : 1,i&2 == 0 ? -1 : 1,i&4 == 0 ? -1 : 1)*extents+center
                    vertex([p.x*cos(angle)-p.y*sin(angle),p.x*sin(angle)+p.y*cos(angle),p.z])
                }
                for i: UInt32 in [0,1,3,0,3,2,4,6,7,4,7,5,0,4,5,0,5,1,2,3,7,2,7,6,0,2,6,0,6,4,1,5,7,1,7,3] { indices.append(base+i) }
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
                              faces: nil, styles: [], rotor: nil, material: nil, texture: nil, normals: [],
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


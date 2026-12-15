import Metal
@preconcurrency import QuartzCore
import simd

struct PreparedDialScene: @unchecked Sendable {
    struct Binding {
        let texture: MTLTexture
        let sampler: MTLSamplerState
    }

    struct Draw {
        let geometry: DialScenePack.Mesh
        let slot: DialScenePack.Node.Slot
        let uniforms: DialDrawUniforms
        let textures: [Binding]
        let pipeline: MTLRenderPipelineState
        let depth: MTLDepthStencilState
        let facing: MTLWinding
        let cull: MTLCullMode
        let doublePass, transparent: Bool
        let groupOrder, itemOrder, tie: Int
        let center: SIMD4<Float>
    }

    let pack: DialScenePack
    let geometry, materials, highlights: MTLBuffer
    let highlightStride, drawCalls, textureBytes: Int
    var bufferBytes: Int { max(geometry.allocatedSize, geometry.length) + max(materials.allocatedSize, materials.length) +
            max(highlights.allocatedSize, highlights.length) }
    let draws: [Draw]
    let picking: DialPicking
    let fxaa: MTLRenderPipelineState
    let colorFormat: MTLPixelFormat
    let samples: Int
}

struct DialDrawUniforms {
    var model: simd_float4x4
    var normal: simd_float3x3
    var flags, shader, materialID: UInt32
}

private struct DialFrameUniforms {
    var viewProjection: simd_float4x4
    var positionTime, viewDirection, cameraRight, cameraUp, resolution: SIMD4<Float>
}

final class DialRenderer: @unchecked Sendable {
    private struct Blend: Hashable {
        var enabled = false
        var sourceRGB: MTLBlendFactor = .one
        var destinationRGB: MTLBlendFactor = .zero
        var sourceAlpha: MTLBlendFactor = .one
        var destinationAlpha: MTLBlendFactor = .zero
        var rgb: MTLBlendOperation = .add
        var alpha: MTLBlendOperation = .add
    }

    private struct PipelineKey: Hashable {
        let color: MTLPixelFormat
        let samples: Int
        let blend: Blend
    }

    private struct DepthKey: Hashable {
        let function: MTLCompareFunction
        let write: Bool
    }

    private struct SamplerKey: Hashable {
        let min, mag, s, t: Int
    }

    private struct TextureKey: Hashable {
        let digest: String
        let format: DialScenePack.Texture.Format
        let width, height, levels: Int
    }

    private struct Targets {
        let resolved, depth: MTLTexture
        let msaa: MTLTexture?
        let samples: Int
    }

    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let lock = NSLock()
    private var library: MTLLibrary?
    private var fxaa: MTLRenderPipelineState?
    private var pipelines: [PipelineKey: MTLRenderPipelineState] = [:]
    private var depths: [DepthKey: MTLDepthStencilState] = [:]
    private var samplers: [SamplerKey: MTLSamplerState] = [:]
    // Only the canvas's main-thread encoder uses these attachments.
    private var targets: Targets?
    @MainActor var targetBytes: Int {
        guard let targets else { return 0 }
        func bytes(_ texture: MTLTexture, channels: Int) -> Int {
            #if targetEnvironment(simulator)
            if texture.allocatedSize == 0 { return texture.width * texture.height * texture.sampleCount * channels }
            #endif
            return texture.allocatedSize
        }
        let channels = targets.resolved.pixelFormat == .rgba16Float ? 8 : 4
        return bytes(targets.resolved, channels: channels) + bytes(targets.depth, channels: 4) +
            (targets.msaa.map { bytes($0, channels: channels) } ?? 0)
    }

    private let scenePass = MTLRenderPassDescriptor()
    private let postPass = MTLRenderPassDescriptor()
    private struct SortEntry {
        var index: Int
        var depth: Float = 0
    }
    private var sortScratch: [SortEntry] = []
    static let maxInFlight = 3

    struct Completion: Sendable {
        let success: Bool
        let gpuSeconds: Double?
    }
    private static let materialStride = 1280
    private static let clearColor = MTLClearColor(red: 0.02518686, green: 0.03310477, blue: 0.03820437, alpha: 1)

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.queue = queue
    }

    func prepare(_ pack: DialScenePack) async throws -> PreparedDialScene {
        try Task.checkCancellation()
        let manifest = pack.manifest
        let format: MTLPixelFormat = manifest.region == "Wuling" ? .rgba16Float : .rgba8Unorm
        let samples = [4, 2, 1].first(where: device.supportsTextureSampleCount) ?? 1
        let mapped = pack.mapping
        guard let geometry = device.makeBuffer(bytesNoCopy: mapped.address, length: mapped.pageLength,
                                               options: .storageModeShared, deallocator: { _, _ in
            withExtendedLifetime(mapped) {}
        }), let materials = device.makeBuffer(length: manifest.materials.count * Self.materialStride, options: .storageModeShared) else {
            throw DialPackError.invalid("Metal geometry or material buffer")
        }
        geometry.label = "Dial mapped geometry"
        materials.label = "Dial material constants"
        let highlightStride = (manifest.materials.count * MemoryLayout<SIMD4<Float>>.stride + 255) & ~255
        guard let highlights = device.makeBuffer(length: highlightStride * Self.maxInFlight, options: .storageModeShared) else {
            throw DialPackError.invalid("Metal highlight ring")
        }
        highlights.label = "Dial highlight ring"
        let uploadCommand: MTLCommandBuffer?
        let blit: MTLBlitCommandEncoder?
        #if targetEnvironment(simulator)
        uploadCommand = nil
        blit = nil
        #else
        guard let command = queue.makeCommandBuffer(), let encoder = command.makeBlitCommandEncoder() else {
            throw DialPackError.invalid("Metal texture upload encoder")
        }
        command.label = "Dial texture upload"
        uploadCommand = command
        blit = encoder
        #endif
        // A canceled preparation must close its encoder even when no upload is committed.
        var uploadEncoding = blit != nil
        defer { if uploadEncoding { blit?.endEncoding() } }
        var uploaded: [TextureKey: MTLTexture] = [:]
        var textureBytes = 0
        var bindings: [PreparedDialScene.Binding] = []
        for texture in manifest.textures {
            try Task.checkCancellation()
            let key = TextureKey(digest: texture.digest, format: texture.format, width: texture.width,
                                 height: texture.height, levels: texture.levels)
            let image: MTLTexture
            if let cached = uploaded[key] {
                image = cached
            } else {
                image = try upload(texture, from: pack, blit: blit)
                uploaded[key] = image
                textureBytes += image.allocatedSize == 0 ? texture.byteCount : image.allocatedSize
            }
            bindings.append(.init(texture: image, sampler: try sampler(for: texture)))
        }
        let white = try whiteBinding()
        var materialBindings: [[PreparedDialScene.Binding]] = []
        for (id, material) in manifest.materials.enumerated() {
            let values = Self.materialUniforms(material)
            values.withUnsafeBytes { bytes in
                materials.contents().advanced(by: id * Self.materialStride).copyMemory(from: bytes.baseAddress!,
                                                                                        byteCount: bytes.count)
            }
            let names = Self.textureNames(material.shader)
            materialBindings.append((0..<3).map { index in
                guard names.indices.contains(index), let key = material.textures[names[index]] else { return white }
                return bindings[key]
            })
        }

        var draws: [PreparedDialScene.Draw] = []
        for node in manifest.nodes where node.visible {
            try Task.checkCancellation()
            guard let mesh = node.mesh, let slots = node.slots, let matrix = node.normalMatrix, let center = node.sortCenter else { continue }
            let model = DialScenePack.transform(node.matrix)
            let normal = simd_float3x3(columns: (SIMD3(matrix[0], matrix[1], matrix[2]),
                                               SIMD3(matrix[3], matrix[4], matrix[5]),
                                               SIMD3(matrix[6], matrix[7], matrix[8])))
            for slot in slots where slot.count > 0 {
                let material = manifest.materials[slot.material]
                guard material.visible else { continue }
                let flags = Self.defines.enumerated().reduce(UInt32(0)) { flags, item in
                    material.defines.contains(item.element) ? flags | (1 << item.offset) : flags
                }
                let pipeline = try pipeline(for: PipelineKey(color: format, samples: samples, blend: Self.blend(material)))
                let depth = try depth(for: material)
                draws.append(.init(geometry: manifest.meshes[mesh], slot: slot,
                                   uniforms: .init(model: model, normal: normal, flags: flags,
                                                   shader: Self.shaderNumber(material.shader), materialID: UInt32(slot.material)),
                                   textures: materialBindings[slot.material], pipeline: pipeline, depth: depth,
                                   facing: node.negativeDeterminant == true ? .clockwise : .counterClockwise,
                                   cull: material.side == 0 ? .back : material.side == 1 ? .front : .none,
                                   doublePass: material.transparent && material.side == 2 && !material.forceSinglePass,
                                   transparent: material.transparent, groupOrder: node.groupOrder,
                                   itemOrder: material.itemOrder ?? node.renderOrder, tie: node.order,
                                   center: SIMD4(center[0], center[1], center[2], 1)))
            }
        }
        let scene = PreparedDialScene(pack: pack, geometry: geometry, materials: materials, highlights: highlights,
                                      highlightStride: highlightStride, drawCalls: 1 + draws.reduce(0) { $0 + ($1.doublePass ? 2 : 1) },
                                      textureBytes: max(4, white.texture.allocatedSize) + textureBytes,
                                      draws: draws, picking: DialPicking(pack), fxaa: try fxaaPipeline(), colorFormat: format, samples: samples)
        try Task.checkCancellation()
        blit?.endEncoding()
        uploadEncoding = false
        if let uploadCommand {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                uploadCommand.addCompletedHandler { command in
                    if command.status == .completed { continuation.resume() }
                    else { continuation.resume(throwing: DialPackError.invalid("Metal texture upload")) }
                }
                uploadCommand.commit()
            }
        }
        try Task.checkCancellation()
        return scene
    }

    @MainActor
    func adopt(_ scene: PreparedDialScene) {
        sortScratch = scene.draws.indices.map { SortEntry(index: $0) }
    }

    @MainActor
    func encode(_ scene: PreparedDialScene, frame camera: DialCamera.Frame, time: Float, drawable: CAMetalDrawable,
                highlights: [SIMD4<Float>], frameSlot: Int,
                presented: @escaping @Sendable (Double) -> Void,
                completed: @escaping @Sendable (Completion) -> Void) throws {
        let width = drawable.texture.width, height = drawable.texture.height
        let targets = try attachments(width: width, height: height, scene: scene)
        guard let command = queue.makeCommandBuffer() else { throw DialPackError.invalid("Metal command buffer") }
        command.label = "Dial frame"
        let pass = scenePass
        let color = pass.colorAttachments[0]!
        color.texture = targets.msaa ?? targets.resolved
        color.resolveTexture = targets.msaa == nil ? nil : targets.resolved
        color.loadAction = .clear
        color.clearColor = Self.clearColor
        color.storeAction = targets.msaa == nil ? .store : .multisampleResolve
        pass.depthAttachment.texture = targets.depth
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.clearDepth = 1
        pass.depthAttachment.storeAction = .dontCare

        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else {
            throw DialPackError.invalid("Metal scene encoder")
        }
        let world = camera.world
        var positionTime = world.columns.3
        positionTime.w = time
        var frame = DialFrameUniforms(viewProjection: camera.matrix, positionTime: positionTime,
                                      viewDirection: world.columns.2, cameraRight: world.columns.0, cameraUp: world.columns.1,
                                      resolution: SIMD4(Float(width), Float(height), 0, 0))
        encoder.setVertexBytes(&frame, length: MemoryLayout<DialFrameUniforms>.stride, index: 1)
        encoder.setFragmentBytes(&frame, length: MemoryLayout<DialFrameUniforms>.stride, index: 1)

        let highlightOffset = frameSlot * scene.highlightStride
        highlights.withUnsafeBytes { bytes in
            scene.highlights.contents().advanced(by: highlightOffset)
                .copyMemory(from: bytes.baseAddress!, byteCount: bytes.count)
        }
        encoder.setFragmentBuffer(scene.highlights, offset: highlightOffset, index: 4)

        for index in sortScratch.indices {
            sortScratch[index].depth = (frame.viewProjection * scene.draws[sortScratch[index].index].center).z
        }
        // Insertion sort retains scratch storage and exploits the preceding frame's order.
        func precedes(_ a: SortEntry, _ b: SortEntry) -> Bool {
            let left = scene.draws[a.index], right = scene.draws[b.index]
            if left.transparent != right.transparent { return !left.transparent }
            if left.groupOrder != right.groupOrder { return left.groupOrder < right.groupOrder }
            if left.itemOrder != right.itemOrder { return left.itemOrder < right.itemOrder }
            if !left.transparent && left.slot.material != right.slot.material { return left.slot.material < right.slot.material }
            if a.depth != b.depth { return left.transparent ? a.depth > b.depth : a.depth < b.depth }
            if left.tie != right.tie { return left.tie < right.tie }
            return a.index < b.index
        }
        if sortScratch.count > 1 {
            for index in 1..<sortScratch.count {
                let entry = sortScratch[index]
                var destination = index
                while destination > 0 && precedes(entry, sortScratch[destination - 1]) {
                    sortScratch[destination] = sortScratch[destination - 1]
                    destination -= 1
                }
                sortScratch[destination] = entry
            }
        }

        var lastPipeline: MTLRenderPipelineState?
        var lastDepth: MTLDepthStencilState?
        var lastFacing: MTLWinding?
        var lastCull: MTLCullMode?
        var lastVertexOffset = -1
        var lastMaterial = -1
        for entry in sortScratch {
            let draw = scene.draws[entry.index]
            if lastPipeline !== draw.pipeline {
                encoder.setRenderPipelineState(draw.pipeline)
                lastPipeline = draw.pipeline
            }
            if lastDepth !== draw.depth {
                encoder.setDepthStencilState(draw.depth)
                lastDepth = draw.depth
            }
            if lastFacing != draw.facing {
                encoder.setFrontFacing(draw.facing)
                lastFacing = draw.facing
            }
            if lastVertexOffset != draw.geometry.vertexOffset {
                encoder.setVertexBuffer(scene.geometry, offset: draw.geometry.vertexOffset, index: 0)
                lastVertexOffset = draw.geometry.vertexOffset
            }
            var uniforms = draw.uniforms
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<DialDrawUniforms>.size, index: 2)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<DialDrawUniforms>.size, index: 2)
            if lastMaterial != draw.slot.material {
                let materialOffset = draw.slot.material * Self.materialStride
                encoder.setVertexBuffer(scene.materials, offset: materialOffset, index: 3)
                encoder.setFragmentBuffer(scene.materials, offset: materialOffset, index: 3)
                for (index, binding) in draw.textures.enumerated() {
                    encoder.setFragmentTexture(binding.texture, index: index)
                    encoder.setFragmentSamplerState(binding.sampler, index: index)
                }
                lastMaterial = draw.slot.material
            }
            let width = draw.geometry.indexWidth
            let offset = draw.geometry.indexOffset + draw.slot.start * width
            let type: MTLIndexType = width == 2 ? .uint16 : .uint32
            if draw.doublePass {
                encoder.setCullMode(.front)
                encoder.drawIndexedPrimitives(type: .triangle, indexCount: draw.slot.count, indexType: type,
                                              indexBuffer: scene.geometry, indexBufferOffset: offset)
            }
            let cull = draw.doublePass ? .back : draw.cull
            if draw.doublePass || lastCull != cull {
                encoder.setCullMode(cull)
                lastCull = cull
            }
            encoder.drawIndexedPrimitives(type: .triangle, indexCount: draw.slot.count, indexType: type,
                                          indexBuffer: scene.geometry, indexBufferOffset: offset)
        }
        encoder.endEncoding()

        let postProcess = postPass
        postProcess.colorAttachments[0].texture = drawable.texture
        defer { postProcess.colorAttachments[0].texture = nil }
        postProcess.colorAttachments[0].loadAction = .dontCare
        postProcess.colorAttachments[0].storeAction = .store
        guard let post = command.makeRenderCommandEncoder(descriptor: postProcess) else {
            throw DialPackError.invalid("Metal FXAA encoder")
        }
        post.setRenderPipelineState(scene.fxaa)
        post.setFragmentTexture(targets.resolved, index: 0)
        post.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        post.endEncoding()
        #if !targetEnvironment(simulator)
        drawable.addPresentedHandler { frame in presented(frame.presentedTime) }
        command.present(drawable)
        #endif
        command.addCompletedHandler { buffer in
            let success = buffer.status == .completed
            #if DEBUG
            let duration = buffer.gpuEndTime - buffer.gpuStartTime
            let gpuSeconds = buffer.gpuStartTime > 0 && duration > 0 ? duration : nil
            #else
            let gpuSeconds: Double? = nil
            #endif
            completed(Completion(success: success, gpuSeconds: gpuSeconds))
            #if targetEnvironment(simulator)
            // Observe the next display tick after a simulator commit. Core
            // Animation completion blocks can coalesce across transactions.
            if success {
                DispatchQueue.main.async {
                    CATransaction.begin()
                    drawable.present()
                    CATransaction.commit()
                    presented(CACurrentMediaTime())
                }
            }
            #endif
        }
        command.commit()
    }

    @MainActor
    private func attachments(width: Int, height: Int, scene: PreparedDialScene) throws -> Targets {
        if let targets, targets.resolved.width == width, targets.resolved.height == height,
           targets.resolved.pixelFormat == scene.colorFormat, targets.samples == scene.samples { return targets }

        func texture(_ format: MTLPixelFormat, samples: Int, transient: Bool) throws -> MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
            descriptor.usage = transient ? .renderTarget : [.renderTarget, .shaderRead]
            #if targetEnvironment(simulator)
            descriptor.storageMode = .private
            #else
            descriptor.storageMode = transient ? .memoryless : .private
            #endif
            if samples > 1 { descriptor.textureType = .type2DMultisample }
            descriptor.sampleCount = samples
            guard let texture = device.makeTexture(descriptor: descriptor) else {
                throw DialPackError.invalid("Metal render target")
            }
            return texture
        }
        let resolved = try texture(scene.colorFormat, samples: 1, transient: false)
        let depth = try texture(.depth32Float, samples: scene.samples, transient: true)
        let msaa = scene.samples > 1 ? try texture(scene.colorFormat, samples: scene.samples, transient: true) : nil
        let result = Targets(resolved: resolved, depth: depth, msaa: msaa, samples: scene.samples)
        targets = result
        return result
    }

    private func upload(_ texture: DialScenePack.Texture, from pack: DialScenePack,
                        blit: MTLBlitCommandEncoder?) throws -> MTLTexture {
        let pixelFormat: MTLPixelFormat
        switch texture.format {
        case .rgba: pixelFormat = .rgba8Unorm
        case .srgb: pixelFormat = .rgba8Unorm_srgb
        case .red: pixelFormat = .r8Unorm
        case .redAlpha: pixelFormat = .rg8Unorm
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat, width: texture.width,
                                                                   height: texture.height, mipmapped: texture.levels > 1)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        switch texture.format {
        case .red: descriptor.swizzle = MTLTextureSwizzleChannels(red: .red, green: .red, blue: .red, alpha: .one)
        case .redAlpha: descriptor.swizzle = MTLTextureSwizzleChannels(red: .red, green: .red, blue: .red, alpha: .green)
        default: break
        }
        guard let result = device.makeTexture(descriptor: descriptor) else { throw DialPackError.invalid("Metal texture " + texture.source) }
        result.label = texture.source
        let data = try pack.mapTexture(texture)
        var width = texture.width, height = texture.height, offset = 0
        for level in 0..<texture.levels {
            let row = width * texture.format.channels
            result.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: level,
                           withBytes: data.address.advanced(by: offset), bytesPerRow: row)
            offset += row * height
            width = max(1, width / 2)
            height = max(1, height / 2)
        }
        guard let blit else { return result }
        descriptor.storageMode = .private
        guard let resident = device.makeTexture(descriptor: descriptor) else {
            throw DialPackError.invalid("Metal private texture " + texture.source)
        }
        resident.label = texture.source
        width = texture.width
        height = texture.height
        for level in 0..<texture.levels {
            blit.copy(from: result, sourceSlice: 0, sourceLevel: level, sourceOrigin: MTLOrigin(),
                      sourceSize: MTLSize(width: width, height: height, depth: 1),
                      to: resident, destinationSlice: 0, destinationLevel: level, destinationOrigin: MTLOrigin())
            width = max(1, width / 2)
            height = max(1, height / 2)
        }
        return resident
    }

    private func whiteBinding() throws -> PreparedDialScene.Binding {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 1, height: 1, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor) else { throw DialPackError.invalid("Metal white texture") }
        var white: UInt32 = 0xffffffff
        texture.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &white, bytesPerRow: 4)
        return try .init(texture: texture, sampler: sampler(for: SamplerKey(min: 1003, mag: 1003, s: 1001, t: 1001)))
    }

    private func sampler(for texture: DialScenePack.Texture) throws -> MTLSamplerState {
        try sampler(for: SamplerKey(min: texture.minFilter, mag: texture.magFilter, s: texture.wrapS, t: texture.wrapT))
    }

    private func sampler(for key: SamplerKey) throws -> MTLSamplerState {
        try lock.withLock {
            if let state = samplers[key] { return state }
            let descriptor = MTLSamplerDescriptor()
            let wrap: [MTLSamplerAddressMode] = [.repeat, .clampToEdge, .mirrorRepeat]
            descriptor.sAddressMode = wrap[key.s - 1000]
            descriptor.tAddressMode = wrap[key.t - 1000]
            descriptor.magFilter = key.mag == 1003 ? .nearest : .linear
            descriptor.minFilter = key.min <= 1005 ? .nearest : .linear
            switch key.min {
            case 1004, 1007: descriptor.mipFilter = .nearest
            case 1005, 1008: descriptor.mipFilter = .linear
            default: descriptor.mipFilter = .notMipmapped
            }
            guard let state = device.makeSamplerState(descriptor: descriptor) else { throw DialPackError.invalid("Metal sampler") }
            samplers[key] = state
            return state
        }
    }

    private func depth(for material: DialScenePack.Material) throws -> MTLDepthStencilState {
        try lock.withLock {
            let compares: [MTLCompareFunction] = [.never, .always, .less, .lessEqual, .equal, .greaterEqual, .greater, .notEqual]
            let key = DepthKey(function: material.depthTest ? compares[material.depthFunc] : .always,
                               write: material.depthTest && material.depthWrite)
            if let state = depths[key] { return state }
            let descriptor = MTLDepthStencilDescriptor()
            descriptor.depthCompareFunction = key.function
            descriptor.isDepthWriteEnabled = key.write
            guard let state = device.makeDepthStencilState(descriptor: descriptor) else { throw DialPackError.invalid("Metal depth state") }
            depths[key] = state
            return state
        }
    }

    private func metalLibrary() throws -> MTLLibrary {
        if let library { return library }
        guard let result = device.makeDefaultLibrary() else { throw DialPackError.invalid("Metal shader library") }
        library = result
        return result
    }

    private func pipeline(for key: PipelineKey) throws -> MTLRenderPipelineState {
        try lock.withLock {
            if let state = pipelines[key] { return state }
            let library = try metalLibrary()
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "dialVertex")
            descriptor.fragmentFunction = library.makeFunction(name: "dialFragment")
            descriptor.rasterSampleCount = key.samples
            descriptor.depthAttachmentPixelFormat = .depth32Float
            let color = descriptor.colorAttachments[0]!
            color.pixelFormat = key.color
            color.isBlendingEnabled = key.blend.enabled
            color.sourceRGBBlendFactor = key.blend.sourceRGB
            color.destinationRGBBlendFactor = key.blend.destinationRGB
            color.sourceAlphaBlendFactor = key.blend.sourceAlpha
            color.destinationAlphaBlendFactor = key.blend.destinationAlpha
            color.rgbBlendOperation = key.blend.rgb
            color.alphaBlendOperation = key.blend.alpha
            let state = try device.makeRenderPipelineState(descriptor: descriptor)
            pipelines[key] = state
            return state
        }
    }

    private func fxaaPipeline() throws -> MTLRenderPipelineState {
        try lock.withLock {
            if let fxaa { return fxaa }
            let library = try metalLibrary()
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "dialFXAAVertex")
            descriptor.fragmentFunction = library.makeFunction(name: "dialFXAAFragment")
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            let pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
            fxaa = pipeline
            return pipeline
        }
    }

    private static func blend(_ material: DialScenePack.Material) -> Blend {
        guard material.transparent, material.blending != 0 else { return Blend() }
        switch material.blending {
        case 1: return Blend(enabled: true, sourceRGB: .sourceAlpha, destinationRGB: .oneMinusSourceAlpha,
                             sourceAlpha: .one, destinationAlpha: .oneMinusSourceAlpha)
        case 2: return Blend(enabled: true, sourceRGB: .sourceAlpha, destinationRGB: .one,
                             sourceAlpha: .one, destinationAlpha: .one)
        case 3: return Blend(enabled: true, sourceRGB: .zero, destinationRGB: .oneMinusSourceColor,
                             sourceAlpha: .zero, destinationAlpha: .one)
        case 4: return Blend(enabled: true, sourceRGB: .zero, destinationRGB: .sourceColor,
                             sourceAlpha: .zero, destinationAlpha: .sourceAlpha)
        default:
            let factors: [MTLBlendFactor] = [.zero, .one, .sourceColor, .oneMinusSourceColor, .sourceAlpha,
                .oneMinusSourceAlpha, .destinationAlpha, .oneMinusDestinationAlpha, .destinationColor,
                .oneMinusDestinationColor, .sourceAlphaSaturated, .blendColor, .oneMinusBlendColor,
                .blendAlpha, .oneMinusBlendAlpha]
            let operations: [MTLBlendOperation] = [.add, .subtract, .reverseSubtract, .min, .max]
            return Blend(enabled: true, sourceRGB: factors[material.blendSrc - 200],
                         destinationRGB: factors[material.blendDst - 200],
                         sourceAlpha: factors[(material.blendSrcAlpha ?? material.blendSrc) - 200],
                         destinationAlpha: factors[(material.blendDstAlpha ?? material.blendDst) - 200],
                         rgb: operations[material.blendEquation - 100],
                         alpha: operations[(material.blendEquationAlpha ?? material.blendEquation) - 100])
        }
    }

    private static func textureNames(_ shader: DialScenePack.Shader) -> [String] {
        switch shader {
        case .terrain: ["_ContourRamp", "_MinimapBuildingTex", "_BuildingTex"]
        case .vfx: ["_MainTex", "_MaskTex", "_DissolveTex"]
        case .glitch: ["_MaskTex"]
        case .cross: ["_BuildingTex"]
        case .dot: ["_MainTex"]
        case .watch: ["_BaseColorMap"]
        case .hull: ["_MinimapBuildingTex"]
        case .glow: ["mask"]
        case .erosion, .basic: []
        }
    }

    private static func shaderNumber(_ shader: DialScenePack.Shader) -> UInt32 {
        switch shader {
        case .terrain: 0
        case .vfx: 1
        case .glitch: 2
        case .cross: 3
        case .dot: 4
        case .watch: 5
        case .hull: 6
        case .glow: 7
        case .erosion: 8
        case .basic: 9
        }
    }

    private static let defines = ["_USE_CONTOUR", "_USE_BUILDING", "_USE_POINTCLOUD", "_USE_OUTLINE", "_USE_OUTLINE_NATIVE",
                                  "_NATIVE_VALLEY", "_WULING_ZERO_AUX", "OUTLINE"]

    private static func materialUniforms(_ material: DialScenePack.Material) -> [SIMD4<Float>] {
        // Each entry occupies one float4 in DialShaders.metal; scalar fields use X.
        let fields = """
        _HDir _RegionMapEditor _WatchToMinimapEclosion _WatchToMinimapRadius
        _Lightness _Alpha _HeightInterval _Width _MinWidth _ContourSmooth
        _ContourFresnelMin _ContourFresnelMax _ContourFresnelIntensity
        _TerrainFresnelMin _TerrainFresnelMax _TerrainNormalSmoothness
        _MountainFresnelColor _MountainFresnelColor2 _ContourColorIntensity _TerrainColorIntensity
        _TerrainEdgeBlurIntensity _TerrainEdgeBlurSmoothness _ContourRamp_ST _RimMin _RimMax
        _InnerColor _OuterColor _MinimapBuildingTex_ST _EnableAlphaTest _AlphaClipThreshold
        _OutlineColor _ContentColor _BuildingTex_ST _PointCloudColor _QuadRadius
        _PointDissolveStart _PointDissolveEnd uDebugContour uBrightness
        _MainTex_ST _MaskTex_ST _DissolveTex_ST _TintColor _DissolveEmissiveColor
        _MainTexUVSpeed _MaskTexUVSpeed _DissolveUVSpeed _TintColorIntensity _TintColorAlpha
        _ExpThreshold _ExpIntensity _EnableUIMaskTex _EnableUIDissolve _UseMainTexAsAlpha _UseMaskTexAsAlpha
        _DissolveScheduleOffset _DissolveEdgeWidth _DissolveEdgeIntensity
        _Amount _Offset _Color _BaseColorMap_ST _BaseColor _UseBaseColorMap uHover tint basicColor
        """
        var values = fields.split(whereSeparator: \.isWhitespace).map { field -> SIMD4<Float> in
            var value = SIMD4<Float>.zero
            for (index, component) in (material.uniforms[String(field)] ?? []).prefix(4).enumerated() {
                value[index] = component
            }
            return value
        }
        let watch = material.uniforms["_WatchWorldToLocalMatrix"]
        let transform = watch.flatMap { $0.count == 16 ? DialScenePack.transform($0) : nil } ?? matrix_identity_float4x4
        values += [transform.columns.0, transform.columns.1, transform.columns.2, transform.columns.3]
        return values
    }
}

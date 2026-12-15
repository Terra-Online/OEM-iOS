import Metal
import QuartzCore
import simd

@MainActor
final class LayerShadowCache {
    static let resolution = 2048
    nonisolated static let light = SIMD3<Float>(0.7790405, 0.5591929, -0.2835474)

    struct Uniforms {
        var projection = matrix_identity_float4x4
        // Texel size in display units, depth span, normal offset cap, enabled.
        var parameters = SIMD4<Float>.zero
    }

    struct Map {
        let texture: MTLTexture
        let uniforms: Uniforms
    }

    private struct Key: Equatable {
        let geometry: UUID
        let mode: LayerRenderMode
        let floor: Int?
        let slice, staticPose: Float?
    }

    private let pass = MTLRenderPassDescriptor()
    private var texture: MTLTexture?
    private var lastKey: Key?
    private var uniforms = Uniforms()
    private var lastDraw = -Double.infinity
    private(set) var pending = false
    #if DEBUG
    private(set) var passes = 0
    #endif

    func map(command: MTLCommandBuffer, graphics: LayerGraphics, data: LayerGraphics.Prepared, scenes: [LayerSceneData],
             mode: LayerRenderMode, floor: Int? = nil, slice: Float? = nil, moving: Bool = false,
             elapsed: Float = 0, terrainOnly: Bool = false) -> Map? {
        pending = false
        guard mode != .dial, !data.batches.isEmpty else { return nil }
        let staticPose = data.hasShadowMechanisms && !moving && !terrainOnly ? elapsed : nil
        let key = Key(geometry: data.shadowID, mode: mode, floor: mode == .region ? floor : nil,
                      slice: mode == .region ? slice : nil, staticPose: staticPose)
        if key == lastKey, let texture { return Map(texture: texture, uniforms: uniforms) }

        // During slider drags coalesce rapid changes and disable sampling until
        // the map represents the current opaque band.
        let now = CACurrentMediaTime()
        if key.geometry == lastKey?.geometry, key.slice != lastKey?.slice, key.slice != nil, now - lastDraw < 0.06 {
            pending = true
            return nil
        }

        if texture == nil {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float,
                width: Self.resolution, height: Self.resolution, mipmapped: false)
            descriptor.storageMode = .private
            descriptor.usage = [.renderTarget, .shaderRead]
            texture = graphics.device.makeTexture(descriptor: descriptor)
            texture?.label = "Layers directional shadow"
            pass.depthAttachment.texture = texture
            pass.depthAttachment.loadAction = .clear
            pass.depthAttachment.clearDepth = 1
            pass.depthAttachment.storeAction = .store
        }
        guard let texture else { return nil }
        if lastKey?.geometry != key.geometry || lastKey?.mode != mode {
            uniforms = Self.project(data, mode: mode)
        }
        guard uniforms.parameters.w > 0, let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        encoder.label = "Layers directional shadow"
        graphics.encodeShadow(encoder, data: data, scenes: scenes, projection: uniforms.projection,
                              mode: mode, floor: key.floor, slice: key.slice, staticPose: staticPose)
        encoder.endEncoding()
        lastDraw = now
        lastKey = key
        #if DEBUG
        passes += 1
        if LaunchOptions.layerFixture {
            NSLog("[LayerShadow] count=%d layout=%@ floor=%@ slice=%@ staticPose=%@",
                  passes, mode.rawValue, String(describing: key.floor), String(describing: key.slice), String(describing: staticPose))
        }
        #endif
        return Map(texture: texture, uniforms: uniforms)
    }

    private static func project(_ data: LayerGraphics.Prepared, mode: LayerRenderMode) -> Uniforms {
        let z = -simd_normalize(light)
        let x = simd_normalize(simd_cross(SIMD3<Float>(0, 1, 0), z))
        let y = simd_cross(z, x)
        let basis = simd_transpose(simd_float3x3(x, y, z))
        let absoluteBasis = simd_float3x3(abs(basis[0]), abs(basis[1]), abs(basis[2]))
        var low = SIMD3<Float>(repeating: .infinity), high = -low
        func include(_ center: SIMD3<Float>, _ half: SIMD3<Float>) {
            let c = basis * center, r = absoluteBasis * half
            low = simd_min(low, c - r)
            high = simd_max(high, c + r)
        }
        for batch in data.batches {
            if let track = batch.track, !track.path.isEmpty {
                let radius = simd_length(abs(batch.center) + batch.halfExtent)
                // Include the entire motion envelope so playback never moves the projection.
                for position in track.path { include(position, SIMD3(repeating: radius)) }
            } else if let rotor = batch.geometry.rotor {
                let pivot = data.frame.world(rotor.pivot)
                let radius = simd_length(abs(batch.center - pivot) + batch.halfExtent)
                include(pivot, SIMD3(repeating: radius))
            } else {
                include(batch.center, batch.halfExtent)
            }
        }
        guard low.x.isFinite, high.x.isFinite else { return Uniforms() }
        let size = high - low
        let texel = max(size.x, size.y, 1) / Float(resolution - 16)
        let half = Float(resolution) * texel * 0.5
        let midpoint = (low + high) * (0.5 / texel)
        let center = SIMD2(midpoint.x.rounded(), midpoint.y.rounded()) * texel
        let padding = max(2, 4 * texel)
        let depth = size.z + 2 * padding
        let rowX = SIMD4(x / half, -center.x / half)
        let rowY = SIMD4(y / half, -center.y / half)
        let rowZ = SIMD4(z / depth, -(low.z - padding) / depth)
        return Uniforms(projection: simd_transpose(simd_float4x4(rowX, rowY, rowZ, SIMD4(0, 0, 0, 1))),
                        parameters: SIMD4(texel, depth, mode == .region ? 0.36 : 2, 1))
    }
}

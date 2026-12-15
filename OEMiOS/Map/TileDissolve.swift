import MetalKit
import UIKit

/// Two premultiplied scene buffers prevent the map background from contributing
/// twice during a dissolve. The layer is retained by the tile host at rest.
@MainActor final class TileDissolve {
    nonisolated static let format: MTLPixelFormat = .bgra8Unorm

    struct Artwork: Sendable {
        let path: String
        let bitmap: CGImage
    }

    struct Snapshot: Sendable {
        struct Tile: Sendable {
            let frame: CGRect
            let bitmap: CGImage
        }

        let size: CGSize
        let scale: CGFloat
        let tiles: [Tile]

        func bitmap() -> CGImage? {
            guard !Task.isCancelled else { return nil }
            let format = UIGraphicsImageRendererFormat()
            format.scale = scale
            format.opaque = false
            format.preferredRange = .standard
            return UIGraphicsImageRenderer(size: size, format: format).image { _ in
                for tile in tiles {
                    if Task.isCancelled { break }
                    UIImage(cgImage: tile.bitmap).draw(in: tile.frame)
                }
            }.cgImage
        }
    }

    /// Textures are fully prepared before transfer and then sampled read-only.
    struct Uploaded: @unchecked Sendable {
        let tiles: [String: MTLTexture]
        let snapshot: MTLTexture?
    }

    struct Tile {
        let frame: CGRect
        let texture: MTLTexture
        let dim: Bool
    }

    struct Targets {
        let old: MTLTexture
        let new: MTLTexture
        var size: CGSize { CGSize(width: new.width, height: new.height) }
    }

    let surface = CAMetalLayer()
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let scenePipeline: MTLRenderPipelineState
    private let mixPipeline: MTLRenderPipelineState
    private let drawableQueue = DispatchQueue(label: "map.tile-dissolve.drawable", qos: .userInteractive)
    private var acquiringDrawable = false

    // CAMetalLayer's drawable acquisition may wait for the compositor.
    // The layer is configured on main; only nextDrawable is called here.
    private struct DrawableSource: @unchecked Sendable {
        let layer: CAMetalLayer
    }

    func requestDrawable(_ completion: @escaping @MainActor (CAMetalDrawable?) -> Void) -> Bool {
        guard !acquiringDrawable else { return false }
        acquiringDrawable = true
        let source = DrawableSource(layer: surface)
        drawableQueue.async { [weak self] in
            let drawable = source.layer.nextDrawable()
            DispatchQueue.main.async { [weak self] in
                self?.acquiringDrawable = false
                completion(drawable)
            }
        }
        return true
    }

    static func make() -> TileDissolve? {
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        return try? TileDissolve(device: device, library: MetalShaders.library(for: device))
    }

    init(device: MTLDevice, library: MTLLibrary) throws {
        self.device = device
        guard let queue = device.makeCommandQueue() else { throw SetupError.commandQueue }
        self.queue = queue
        scenePipeline = try Self.pipeline(device: device, library: library, fragment: "tileDissolveScene", blend: true)
        mixPipeline = try Self.pipeline(device: device, library: library, fragment: "tileDissolveMix", blend: false)
        surface.device = device
        surface.pixelFormat = Self.format
        surface.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        surface.isOpaque = false
        surface.opacity = 0
        surface.maximumDrawableCount = 3
    }

    private enum SetupError: Error { case commandQueue }

    private static func pipeline(device: MTLDevice, library: MTLLibrary, fragment: String,
                                 blend: Bool) throws -> MTLRenderPipelineState {
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "tileDissolveVertex")
        descriptor.fragmentFunction = library.makeFunction(name: fragment)
        let color = descriptor.colorAttachments[0]!
        color.pixelFormat = format
        color.isBlendingEnabled = blend
        color.sourceRGBBlendFactor = .one
        color.sourceAlphaBlendFactor = .one
        color.destinationRGBBlendFactor = .oneMinusSourceAlpha
        color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        return try device.makeRenderPipelineState(descriptor: descriptor)
    }

    func upload(_ artwork: [Artwork], capturing outgoing: Snapshot? = nil) -> Task<Uploaded?, Never> {
        let device = device
        return Task.detached(priority: .userInitiated) {
            let loader = MTKTextureLoader(device: device)
            let options: [MTKTextureLoader.Option: Any] = [.SRGB: false, .textureUsage: MTLTextureUsage.shaderRead.rawValue]
            func upload(_ bitmap: CGImage) -> MTLTexture? {
                Self.directTexture(bitmap, device: device)
                    ?? (try? loader.newTexture(cgImage: bitmap, options: options))
            }

            var snapshot: MTLTexture?
            if let outgoing {
                snapshot = autoreleasepool { outgoing.bitmap().flatMap(upload) }
                guard snapshot != nil else { return nil }
            }

            var textures: [String: MTLTexture] = [:]
            for item in artwork {
                guard !Task.isCancelled, let texture = autoreleasepool(invoking: { upload(item.bitmap) }) else { return nil }
                textures[item.path] = texture
            }
            return Uploaded(tiles: textures, snapshot: snapshot)
        }
    }

    nonisolated private static func directTexture(_ bitmap: CGImage, device: MTLDevice) -> MTLTexture? {
        // TileImages owns display-ready pixels. The standard UIKit format can
        // upload directly without repeating MetalKit's image conversion.
        guard bitmap.bitsPerComponent == 8, bitmap.bitsPerPixel == 32,
              bitmap.alphaInfo == .premultipliedFirst,
              bitmap.bitmapInfo.intersection(.byteOrderMask) == .byteOrder32Little,
              let data = bitmap.dataProvider?.data,
              CFDataGetLength(data) >= bitmap.bytesPerRow * bitmap.height,
              let bytes = CFDataGetBytePtr(data) else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: bitmap.width,
                                                                  height: bitmap.height, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        texture.replace(region: MTLRegionMake2D(0, 0, bitmap.width, bitmap.height), mipmapLevel: 0,
                        withBytes: bytes, bytesPerRow: bitmap.bytesPerRow)
        return texture
    }

    func makeTargets(size: CGSize, snapshot: MTLTexture? = nil) -> Targets? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Self.format, width: Int(size.width),
                                                                  height: Int(size.height), mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .private
        guard let old = snapshot ?? device.makeTexture(descriptor: descriptor), let new = device.makeTexture(descriptor: descriptor) else { return nil }
        return Targets(old: old, new: new)
    }

    private func encoder(_ command: MTLCommandBuffer, target: MTLTexture) -> MTLRenderCommandEncoder? {
        let pass = MTLRenderPassDescriptor()
        let color = pass.colorAttachments[0]!
        color.texture = target
        color.loadAction = .clear
        color.clearColor = MTLClearColorMake(0, 0, 0, 0)
        color.storeAction = .store
        return command.makeRenderCommandEncoder(descriptor: pass)
    }

    func encodeScene(_ tiles: [Tile], viewport: CGSize, target: MTLTexture, command: MTLCommandBuffer) {
        guard let encoder = encoder(command, target: target) else { return }
        encoder.setRenderPipelineState(scenePipeline)
        for tile in tiles {
            var rect = SIMD4<Float>(Float(tile.frame.minX / viewport.width), Float(tile.frame.minY / viewport.height),
                                    Float(tile.frame.width / viewport.width), Float(tile.frame.height / viewport.height))
            var brightness: Float = tile.dim ? 0.5 : 1
            encoder.setVertexBytes(&rect, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
            encoder.setFragmentBytes(&brightness, length: MemoryLayout<Float>.stride, index: 0)
            encoder.setFragmentTexture(tile.texture, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        encoder.endEncoding()
    }

    func encodeMix(_ targets: Targets, output: MTLTexture, progress: Float, command: MTLCommandBuffer,
                   oldMaxUV: SIMD2<Float> = SIMD2(repeating: 1)) {
        guard let encoder = encoder(command, target: output) else { return }
        encoder.setRenderPipelineState(mixPipeline)
        var rect = SIMD4<Float>(0, 0, 1, 1)
        var mix = SIMD4<Float>(progress, oldMaxUV.x, oldMaxUV.y, 0)
        encoder.setVertexBytes(&rect, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        encoder.setFragmentBytes(&mix, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        encoder.setFragmentTexture(targets.old, index: 0)
        encoder.setFragmentTexture(targets.new, index: 1)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
    }

    func commandBuffer() -> MTLCommandBuffer? { queue.makeCommandBuffer() }

    /// Invert the x axis of the standard (0.4, 0, 0.2, 1) timing curve.
    static func progress(_ elapsed: Double, duration: Double) -> Float {
        let x = elapsed / duration
        if x <= 0 { return 0 }
        if x >= 1 { return 1 }
        var lower = 0.0, upper = 1.0
        for _ in 0..<16 {
            let t = (lower + upper) / 2
            let u = 1 - t
            if 1.2 * u * u * t + 0.6 * u * t * t + t * t * t < x { lower = t }
            else { upper = t }
        }
        let t = (lower + upper) / 2
        return Float(t * t * (3 - 2 * t))
    }
}

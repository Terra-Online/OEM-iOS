import Metal
import QuartzCore
import UIKit

struct MarkerInstance {
    // Keep these 16-byte fields in the same order as Instance in the shader.
    var anchor: SIMD4<Float>
    var extent: SIMD4<Float>
    var paint: SIMD4<Float>
    var motion: SIMD4<Float>
    var effects: SIMD4<Float>
    var hover: SIMD4<Float>
    var artwork: SIMD4<UInt32>
    var parts: SIMD4<UInt32>

    init(point: CGPoint, bounds: CGRect, opacity: Float, artwork: SIMD4<UInt32>,
         parts: SIMD4<UInt32> = .zero, pose: MarkerPose? = nil, offLayer: Bool = false, noFrame: Bool = false) {
        anchor = SIMD4(Float(point.x), Float(point.y), opacity * (pose?.opacity ?? 1), noFrame ? 0 : -16)
        extent = SIMD4(Float(bounds.minX), Float(bounds.minY), Float(bounds.width), Float(bounds.height))
        paint = SIMD4(pose?.imageAlpha ?? 1, pose?.subAlpha ?? 1, pose?.background ?? 0, pose?.border ?? 0)
        motion = SIMD4(pose?.ringAlpha ?? 0, pose?.ringRadius ?? 0, pose?.arrow ?? 0, pose?.invert ?? 0)
        effects = SIMD4(pose?.grayscale ?? 0, pose?.decoration ?? 0, pose?.decorationScale ?? 1, offLayer ? 1 : 0)
        hover = SIMD4(pose?.shift ?? 0, pose?.subScale ?? 1, pose?.hoverDecoration ?? 0, pose?.hoverScale ?? 1)
        self.artwork = artwork
        self.parts = parts
    }
}

struct FastMarkerInstance {
    var anchor: SIMD4<Float>
    var extent: SIMD4<Float>
    var main: SIMD4<Float>
    var artwork: SIMD4<UInt32>

    init(point: CGPoint, bounds: CGRect, center: CGPoint = .zero, image: UInt32, badge: UInt32 = 0,
         count: Bool = false, noFrame: Bool = false, opacity: Float = 1, grayscale: Float = 0, imageAlpha: Float = 1) {
        anchor = SIMD4(Float(point.x), Float(point.y), opacity, grayscale)
        extent = SIMD4(Float(bounds.minX), Float(bounds.minY), Float(bounds.width), Float(bounds.height))
        main = SIMD4(Float(center.x), Float(center.y), imageAlpha, 0)
        artwork = SIMD4(image, badge, count ? 1 : 0, noFrame ? 1 : 0)
    }
}

@MainActor final class MarkerRenderer {
    struct Run {
        let offset: Int
        let fast: Bool
        var count: Int
    }

    final class Frame {
        let storage: MTLBuffer
        fileprivate(set) var runs: [Run] = []
        private let contents: UnsafeMutableRawPointer
        private let length: Int
        private var offset = 0

        init(storage: MTLBuffer) {
            self.storage = storage
            contents = storage.contents()
            length = storage.length
        }

        func clear() {
            runs.removeAll(keepingCapacity: true)
            offset = 0
        }

        func append(_ instance: FastMarkerInstance) { append(instance, fast: true) }
        func append(_ instance: MarkerInstance) { append(instance, fast: false) }

        private func append<T>(_ instance: T, fast: Bool) {
            let stride = MemoryLayout<T>.stride
            guard offset + stride <= length else { return }
            contents.storeBytes(of: instance, toByteOffset: offset, as: T.self)
            if runs.last?.fast == fast {
                runs[runs.count - 1].count += 1
            } else {
                runs.append(Run(offset: offset, fast: fast, count: 1))
            }
            offset += stride
        }
    }

    @MainActor private final class Buffer {
        let frame: Frame
        var busy = false
        init(_ storage: MTLBuffer) { frame = Frame(storage: storage) }
    }

    let device: MTLDevice
    let queue: MTLCommandQueue
    private struct Pipelines {
        let fast: MTLRenderPipelineState
        let rich: MTLRenderPipelineState
    }

    private static let compilationQueue = DispatchQueue(label: "map.marker-pipelines", qos: .userInitiated)
    private nonisolated static let pipelineCache = MetalPipelineCache<ObjectIdentifier, Pipelines>()
    private var pipelines: Pipelines?
    private(set) var compilationError: Error?
    var isReady: Bool { pipelines != nil }
    private let pass = MTLRenderPassDescriptor()
    private var buffers: [Buffer] = []
    private var capacity = 0
    private var waiting = false
    private let drawableQueue = DispatchQueue(label: "map.marker-drawable", qos: .userInteractive)
    private var acquiringDrawable = false
    var drawableUnavailable: (() -> Void)?
    var ready: (() -> Void)?

    init(device: MTLDevice) throws {
        self.device = device
        guard let queue = device.makeCommandQueue() else { throw Failure.commandQueue }
        self.queue = queue
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        let key = ObjectIdentifier(device)
        if let cached = Self.pipelineCache.cachedValue(for: key) {
            pipelines = cached
        } else {
            Self.compilationQueue.async { [weak self] in
                let result = Result {
                    try Self.pipelineCache.value(for: key) { try Self.compile(device) }
                }
                DispatchQueue.main.async { [weak self] in
                    switch result {
                    case .success(let pipelines): self?.pipelines = pipelines
                    case .failure(let error): self?.compilationError = error
                    }
                    self?.ready?()
                }
            }
        }
    }

    private nonisolated static func compile(_ device: MTLDevice) throws -> Pipelines {
        let library = try MetalShaders.library(for: device)
        let descriptor = MTLRenderPipelineDescriptor()
        let color = descriptor.colorAttachments[0]!
        color.pixelFormat = .bgra8Unorm
        color.isBlendingEnabled = true
        color.sourceRGBBlendFactor = .one
        color.sourceAlphaBlendFactor = .one
        color.destinationRGBBlendFactor = .oneMinusSourceAlpha
        color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        descriptor.vertexFunction = library.makeFunction(name: "fastVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "fastFragment")
        let fast = try device.makeRenderPipelineState(descriptor: descriptor)
        descriptor.vertexFunction = library.makeFunction(name: "markerVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "markerFragment")
        return Pipelines(fast: fast, rich: try device.makeRenderPipelineState(descriptor: descriptor))
    }

    private enum Failure: Error { case commandQueue }

    func prepare(capacity requested: Int) {
        guard requested > capacity else { return }
        let capacity = max(256, requested, capacity * 2)
        var buffers: [Buffer] = []
        for _ in 0..<3 {
            guard let storage = device.makeBuffer(length: capacity * MemoryLayout<MarkerInstance>.stride,
                                                  options: .storageModeShared) else { return }
            buffers.append(Buffer(storage))
        }
        self.capacity = capacity
        self.buffers = buffers
    }

    func requestDrawable(from layer: CAMetalLayer, receive: @escaping @MainActor (CAMetalDrawable) -> Void) {
        guard isReady, !acquiringDrawable else { return }
        guard buffers.contains(where: { !$0.busy }) else {
            waiting = !buffers.isEmpty
            return
        }
        acquiringDrawable = true
        #if DEBUG
        let requested = MapPanProbe.isActive ? CACurrentMediaTime() : 0
        #endif
        drawableQueue.async { [weak self] in
            let drawable = layer.nextDrawable()
            #if DEBUG
            let acquired = requested > 0 ? CACurrentMediaTime() : 0
            #endif
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.acquiringDrawable = false
                if let drawable {
                    #if DEBUG && !targetEnvironment(simulator)
                    if requested > 0 {
                        drawable.addPresentedHandler { presented in
                            let elapsed = presented.presentedTime - requested
                            if elapsed > 0 {
                                DispatchQueue.main.async { MapPanProbe.record("markers.requestToPresent", seconds: elapsed) }
                            }
                        }
                    }
                    #endif
                    receive(drawable)
                    #if DEBUG
                    if requested > 0 {
                        MapPanProbe.record("markers.acquire", seconds: acquired - requested)
                        MapPanProbe.record("markers.requestToSubmit", seconds: CACurrentMediaTime() - requested)
                    }
                    #endif
                } else { self.drawableUnavailable?() }
            }
        }
    }

    func draw(drawable: CAMetalDrawable, size: CGSize, atlas: MarkerAtlas,
              onRendered: (@MainActor @Sendable () -> Void)? = nil, fill: (Frame) -> Void) {
        guard let buffer = buffers.first(where: { !$0.busy }) else {
            waiting = !buffers.isEmpty
            return
        }
        #if DEBUG
        let started = MapPanProbe.isActive ? CACurrentMediaTime() : 0
        defer { if started > 0 { MapPanProbe.record("markers.draw", seconds: CACurrentMediaTime() - started) } }
        #endif
        guard let command = queue.makeCommandBuffer() else { return }
        buffer.frame.clear()
        fill(buffer.frame)
        pass.colorAttachments[0].texture = drawable.texture
        defer { pass.colorAttachments[0].texture = nil }
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return }
        encode(encoder, size: size, atlas: atlas, frame: buffer.frame)
        encoder.endEncoding()
        buffer.busy = true
        command.addCompletedHandler { [weak self, weak buffer] completed in
            let rendered = completed.status == .completed
            #if DEBUG
            let gpuTime = started > 0 ? completed.gpuEndTime - completed.gpuStartTime : 0
            #endif
            DispatchQueue.main.async { [weak self, weak buffer] in
                #if DEBUG
                if gpuTime > 0 { MapPanProbe.record("markers.gpu", seconds: gpuTime) }
                #endif
                buffer?.busy = false
                if rendered { onRendered?() }
                self?.retryIfWaiting()
            }
        }
        command.present(drawable)
        command.commit()
    }

    private func retryIfWaiting() {
        guard waiting else { return }
        waiting = false
        ready?()
    }

    func encode(_ encoder: MTLRenderCommandEncoder, size: CGSize, atlas: MarkerAtlas, instances: MTLBuffer, count: Int) {
        guard count > 0 else { return }
        let frame = Frame(storage: instances)
        frame.runs = [Run(offset: 0, fast: false, count: count)]
        encode(encoder, size: size, atlas: atlas, frame: frame)
    }

    func encode(_ encoder: MTLRenderCommandEncoder, size: CGSize, atlas: MarkerAtlas, frame: Frame) {
        guard !frame.runs.isEmpty, let pipelines, let table = atlas.table, let texture = atlas.texture else { return }
        var viewport = SIMD2(Float(size.width), Float(size.height))
        var slotCount = UInt32(table.length / MemoryLayout<MarkerAtlas.Slot>.stride)
        encoder.setVertexBytes(&viewport, length: MemoryLayout.size(ofValue: viewport), index: 1)
        encoder.setVertexBuffer(table, offset: 0, index: 2)
        encoder.setVertexBytes(&slotCount, length: MemoryLayout.size(ofValue: slotCount), index: 3)
        encoder.setFragmentBuffer(table, offset: 0, index: 1)
        encoder.setFragmentBytes(&slotCount, length: MemoryLayout.size(ofValue: slotCount), index: 2)
        encoder.setFragmentTexture(texture, index: 0)
        for run in frame.runs {
            encoder.setRenderPipelineState(run.fast ? pipelines.fast : pipelines.rich)
            encoder.setVertexBuffer(frame.storage, offset: run.offset, index: 0)
            if !run.fast { encoder.setFragmentBuffer(frame.storage, offset: run.offset, index: 0) }
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: run.count)
        }
    }

}

@MainActor enum MarkerBitmapFallback {
    static func draw(_ v: MarkerInstance, atlas: MarkerAtlas, context: CGContext) {
        func sprite(_ key: UInt32, x: CGFloat = 0, y: CGFloat = 0, size: CGFloat? = nil,
                    alpha: Float = 1, tint: Float? = nil, grayscale: Float = 0, invert: Float = 0) {
            guard alpha > 0, let bitmap = atlas.image(key) else { return }
            let info = atlas.slot(key).info
            let width = size ?? CGFloat(info.x), height = size ?? CGFloat(info.y)
            let rect = CGRect(x: x - width / 2, y: y - height / 2, width: width, height: height)
            let image = UIImage(cgImage: bitmap)
            guard tint != nil || grayscale > 0 || invert > 0 else {
                image.draw(in: rect, blendMode: .normal, alpha: CGFloat(alpha))
                return
            }
            context.saveGState()
            context.setAlpha(CGFloat(alpha))
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            image.draw(in: rect)
            if let tint {
                let c = CGFloat(tint)
                context.setFillColor(UIColor(red: (248 + 7 * c) / 255, green: (248 - 52 * c) / 255,
                                             blue: (248 - 208 * c) / 255, alpha: 1).cgColor)
                context.setBlendMode(.multiply)
                context.clip(to: rect)
                context.fill(rect)
            }
            if grayscale > 0 {
                context.setBlendMode(.saturation)
                context.setFillColor(UIColor(white: 0, alpha: CGFloat(grayscale)).cgColor)
                context.fill(rect)
            }
            if invert > 0 {
                context.setBlendMode(.difference)
                context.setFillColor(UIColor(white: 1, alpha: CGFloat(invert)).cgColor)
                context.fill(rect)
            }
            image.draw(in: rect, blendMode: .destinationIn, alpha: 1)
            context.endTransparencyLayer()
            context.restoreGState()
        }

        context.saveGState()
        context.translateBy(x: CGFloat(v.anchor.x), y: CGFloat(v.anchor.y))
        context.setAlpha(CGFloat(v.anchor.z))
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        if v.parts.w == 0 {
            sprite(v.artwork.x)
        } else {
            let noFrame = v.anchor.w == 0
            context.translateBy(x: 0, y: CGFloat(v.anchor.w + v.hover.x))
            sprite(v.parts.x, tint: v.paint.z)
            sprite(v.parts.y, tint: v.paint.w)
            if v.motion.x > 0 {
                let radius = CGFloat(v.motion.y)
                context.setStrokeColor(UIColor(white: 248 / 255, alpha: CGFloat(v.motion.x)).cgColor)
                context.setLineWidth(2)
                context.strokeEllipse(in: CGRect(x: -radius, y: -radius, width: radius * 2, height: radius * 2))
            }
            sprite(v.artwork.x, alpha: v.paint.x, grayscale: v.effects.x, invert: v.motion.w)
            if v.parts.z != 0 {
                context.saveGState()
                if v.artwork.y != 0 { context.rotate(by: -.pi / 2 * CGFloat(v.motion.z)) }
                let y = 21.5 + (v.artwork.y == 0 ? CGFloat(v.motion.z) * 2 : 0)
                sprite(v.parts.z, y: y, tint: v.paint.w)
                context.restoreGState()
            }
            if v.artwork.y != 0 {
                context.saveGState()
                context.setAlpha(CGFloat(v.paint.y))
                context.beginTransparencyLayer(auxiliaryInfo: nil)
                sprite(v.artwork.z, x: 36, size: 25 * CGFloat(v.effects.z), alpha: v.effects.y)
                sprite(v.parts.w >> 2, x: 36, size: 30 * CGFloat(v.hover.w), alpha: v.hover.z)
                sprite(v.artwork.y, x: 36, size: 40 * CGFloat(v.hover.y), grayscale: v.effects.w)
                context.endTransparencyLayer()
                context.restoreGState()
            }
            if v.artwork.w != 0 {
                let width = CGFloat(atlas.slot(v.artwork.w).info.x) - 10
                if (v.parts.w & 3) == 2 {
                    sprite(v.artwork.w, x: (noFrame ? 23 : 24) - width / 2, y: noFrame ? -14 : -15)
                } else {
                    sprite(v.artwork.w, x: noFrame ? 0 : 23.2 - width / 2, y: noFrame ? -17 : -15.2)
                }
            }
        }
        context.endTransparencyLayer()
        context.restoreGState()
    }
}

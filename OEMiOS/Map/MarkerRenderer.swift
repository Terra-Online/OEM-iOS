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
    private static var cache: [UInt64: Pipelines] = [:]
    private var pipelines: Pipelines?
    private(set) var compilationError: Error?
    var isReady: Bool { pipelines != nil }
    private let pass = MTLRenderPassDescriptor()
    private var buffers: [Buffer] = []
    private var capacity = 0
    private var waiting = false
    private var drawableRetry = false
    var ready: (() -> Void)?

    init(device: MTLDevice) throws {
        self.device = device
        guard let queue = device.makeCommandQueue() else { throw Failure.commandQueue }
        self.queue = queue
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        if let cached = Self.cache[device.registryID] {
            pipelines = cached
        } else {
            Self.compilationQueue.async { [weak self] in
                let result = Result { try Self.compile(device) }
                DispatchQueue.main.async { [weak self] in
                    if case .success(let pipelines) = result {
                        Self.cache[device.registryID] = pipelines
                        self?.pipelines = pipelines
                    }
                    if case .failure(let error) = result { self?.compilationError = error }
                    self?.ready?()
                }
            }
        }
    }

    private nonisolated static func compile(_ device: MTLDevice) throws -> Pipelines {
        let library = try device.makeLibrary(source: shader, options: nil)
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

    func draw(layer: CAMetalLayer, size: CGSize, atlas: MarkerAtlas,
              fill: (Frame) -> Void) {
        guard isReady, !drawableRetry else { return }
        guard let buffer = buffers.first(where: { !$0.busy }) else {
            waiting = !buffers.isEmpty
            return
        }
        #if DEBUG
        let started = MapPanProbe.isActive ? CACurrentMediaTime() : 0
        defer { if started > 0 { MapPanProbe.record("markers.draw", seconds: CACurrentMediaTime() - started) } }
        #endif
        guard let drawable = layer.nextDrawable() else {
            waiting = true
            drawableRetry = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 60) { [weak self] in
                guard let self else { return }
                self.drawableRetry = false
                self.retryIfWaiting()
            }
            return
        }
        guard let command = queue.makeCommandBuffer() else { return }
        buffer.frame.clear()
        fill(buffer.frame)
        pass.colorAttachments[0].texture = drawable.texture
        defer { pass.colorAttachments[0].texture = nil }
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return }
        encode(encoder, size: size, atlas: atlas, frame: buffer.frame)
        encoder.endEncoding()
        buffer.busy = true
        command.addCompletedHandler { [weak self, weak buffer] _ in
            DispatchQueue.main.async { [weak self, weak buffer] in
                buffer?.busy = false
                self?.retryIfWaiting()
            }
        }
        command.present(drawable)
        command.commit()
    }

    private func retryIfWaiting() {
        guard waiting, !drawableRetry else { return }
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

    private nonisolated static let shader = """
    #include <metal_stdlib>
    using namespace metal;

    struct Instance {
        float4 anchor, extent, paint, motion, effects, hover;
        uint4 artwork, parts;
    };
    struct Slot { float4 uv, info; };
    struct FastInstance {
        float4 anchor, extent, main;
        uint4 artwork;
    };
    struct Vertex {
        float4 position [[position]];
        float2 local;
        uint instance [[flat]];
    };
    struct FastVertex {
        float4 position [[position]];
        float4 uv;
        float4 mainBounds [[flat]];
        float4 badgeBounds [[flat]];
        uint2 slices [[flat]];
        half4 paint [[flat]];
    };

    constexpr sampler sampling(filter::linear, address::clamp_to_edge);
    float4 position(float2 pixel, float2 viewport) {
        return float4(pixel / viewport * float2(2, -2) + float2(-1, 1), 0, 1);
    }
    float2 localPosition(uint corner, float4 extent) {
        return extent.xy + float2(corner & 1, corner >> 1) * extent.zw;
    }
    float2 badgeCenter(Slot badge, bool count, bool noFrame) {
        const float width = badge.info.x - 10;
        const float x = count ? (noFrame ? 23 : 24) - width * 0.5 : noFrame ? 0 : 23.2 - width * 0.5;
        const float y = count ? (noFrame ? -14 : -15) : noFrame ? -17 : -15.2;
        return float2(x, y);
    }
    half4 over(half4 color, half4 base) { return color + base * (1.0h - color.a); }
    half3 tint(half value) { return mix(half3(248, 248, 248), half3(255, 196, 40), value) / 255.0h; }
    half4 filterIcon(half4 color, half grayscale, half invert) {
        const half lightness = dot(color.rgb, half3(0.2126h, 0.7152h, 0.0722h));
        color.rgb = mix(color.rgb, half3(lightness), grayscale);
        color.rgb = mix(color.rgb, color.a - color.rgb, invert);
        return color;
    }
    float2 vertexUV(Slot slot, float2 local) {
        return slot.uv.xy + (local / max(slot.info.xy, 1.0) + 0.5) * slot.uv.zw;
    }
    bool containsUV(float4 bounds, float2 uv) {
        return all(uv >= bounds.xy) && all(uv <= bounds.xy + bounds.zw);
    }

    vertex FastVertex fastVertex(uint corner [[vertex_id]], uint index [[instance_id]],
                                 device const FastInstance* instances [[buffer(0)]], constant float2& viewport [[buffer(1)]],
                                 device const Slot* slots [[buffer(2)]], constant uint& slotCount [[buffer(3)]]) {
        const FastInstance item = instances[index];
        const Slot main = slots[item.artwork.x < slotCount ? item.artwork.x : 0];
        const float2 local = localPosition(corner, item.extent);
        FastVertex result;
        result.position = position(item.anchor.xy + local, viewport);
        result.uv = float4(vertexUV(main, local - item.main.xy), 0, 0);
        result.mainBounds = main.info.w > 0 ? main.uv : float4(-1, -1, 0, 0);
        result.badgeBounds = 0;
        result.slices = uint2(uint(main.info.z), 0);
        result.paint = half4(half(item.anchor.z), half(item.anchor.w), 0, half(item.main.z));
        if (item.artwork.y != 0 && item.artwork.y < slotCount) {
            const Slot badge = slots[item.artwork.y];
            result.uv.zw = vertexUV(badge, local - float2(0, item.artwork.w ? 0 : -16)
                                  - badgeCenter(badge, item.artwork.z, item.artwork.w));
            result.badgeBounds = badge.uv;
            result.slices.y = uint(badge.info.z);
            result.paint.z = half(badge.info.w);
        }
        return result;
    }

    fragment half4 fastFragment(FastVertex input [[stage_in]], texture2d_array<half> atlas [[texture(0)]]) {
        half4 result = 0;
        if (containsUV(input.mainBounds, input.uv.xy)) {
            result = atlas.sample(sampling, input.uv.xy, input.slices.x);
            if (input.paint.y > 0) result = filterIcon(result, input.paint.y, 0);
            result *= input.paint.w;
        }
        if (input.paint.z > 0 && containsUV(input.badgeBounds, input.uv.zw)) {
            result = over(atlas.sample(sampling, input.uv.zw, input.slices.y), result);
        }
        return result * input.paint.x;
    }

    vertex Vertex markerVertex(uint corner [[vertex_id]], uint index [[instance_id]],
                               device const Instance* instances [[buffer(0)]], constant float2& viewport [[buffer(1)]]) {
        const Instance item = instances[index];
        const float2 local = localPosition(corner, item.extent);
        return {position(item.anchor.xy + local, viewport), local, index};
    }
    half4 sprite(texture2d_array<half> atlas, Slot slot, float2 position, float2 size) {
        const float2 uv = position / size + 0.5;
        if (slot.info.w == 0 || any(uv < 0) || any(uv > 1)) return half4(0);
        return atlas.sample(sampling, slot.uv.xy + uv * slot.uv.zw, uint(slot.info.z));
    }
    fragment half4 markerFragment(Vertex input [[stage_in]], device const Instance* instances [[buffer(0)]],
                                  device const Slot* slots [[buffer(1)]], constant uint& slotCount [[buffer(2)]],
                                  texture2d_array<half> atlas [[texture(0)]]) {
        const Instance v = instances[input.instance];
        const Slot image = slots[v.artwork.x < slotCount ? v.artwork.x : 0];
        if (v.parts.w == 0) {
            return sprite(atlas, image, input.local, max(image.info.xy, 1.0)) * half(v.anchor.z);
        }

        float2 p = input.local - float2(0, v.anchor.w + v.hover.x);
        half4 result = 0;
        if (v.parts.x != 0 && v.parts.x < slotCount) {
            half4 frame = sprite(atlas, slots[v.parts.x], p, float2(64));
            frame.rgb *= tint(half(v.paint.z));
            result = frame;
            const Slot border = slots[v.parts.y < slotCount ? v.parts.y : 0];
            half4 line = sprite(atlas, border, p, float2(38));
            line.rgb *= tint(half(v.paint.w));
            result = over(line, result);
            if (v.motion.x > 0) {
                const float edge = abs(length(p) - v.motion.y);
                const float aa = max(0.1, fwidth(edge)) * 0.5;
                const float alpha = v.motion.x * (1 - smoothstep(1 - aa, 1 + aa, edge));
                result = over(half4(tint(0) * half(alpha), half(alpha)), result);
            }
        }

        const float size = v.anchor.w == 0 ? 50 : 32;
        const half4 icon = sprite(atlas, image, p, float2(size));
        result = over(filterIcon(icon, half(v.effects.x), half(v.motion.w)) * half(v.paint.x), result);
        if (v.parts.z != 0 && v.parts.z < slotCount) {
            float2 arrow = p;
            if (v.artwork.y != 0 && v.motion.z > 0) {
                const float angle = v.motion.z * 1.57079632679;
                const float c = cos(angle), s = sin(angle);
                arrow = float2(c * p.x - s * p.y, s * p.x + c * p.y);
            } else { arrow.y -= 2 * v.motion.z; }
            half4 pointer = sprite(atlas, slots[v.parts.z], arrow - float2(0, 21.5), float2(22, 19));
            pointer.rgb *= tint(half(v.paint.w));
            result = over(pointer, result);
        }
        if (v.artwork.y != 0 && v.artwork.y < slotCount) {
            const float2 offset = p - float2(36, 0);
            half4 decoration = 0;
            if (v.effects.y > 0) {
                const Slot selection = slots[v.artwork.z < slotCount ? v.artwork.z : 0];
                decoration = sprite(atlas, selection, offset, float2(25 * v.effects.z)) * half(v.effects.y);
            }
            if (v.hover.z > 0) {
                const uint hoverIndex = v.parts.w >> 2;
                const Slot hover = slots[hoverIndex < slotCount ? hoverIndex : 0];
                const half4 highlight = sprite(atlas, hover, offset, float2(30 * v.hover.w)) * half(v.hover.z);
                decoration = over(highlight, decoration);
            }
            const half4 subIcon = sprite(atlas, slots[v.artwork.y], offset, float2(40 * v.hover.y));
            result = over(over(filterIcon(subIcon, half(v.effects.w), 0), decoration) * half(v.paint.y), result);
        }
        if (v.artwork.w != 0 && v.artwork.w < slotCount) {
            const Slot badge = slots[v.artwork.w];
            const bool count = (v.parts.w & 3) == 2;
            const bool noFrame = v.anchor.w == 0;
            result = over(sprite(atlas, badge, p - badgeCenter(badge, count, noFrame), max(badge.info.xy, 1.0)), result);
        }
        return result * half(v.anchor.z);
    }
    """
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

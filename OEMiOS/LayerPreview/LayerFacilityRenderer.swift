import MetalKit
import simd

/// Facilities share the terrain depth attachment. Stroke widths and endpoint sizes are in screen points.
@MainActor final class LayerFacilityRenderer {
    private typealias Point = SIMD3<Float>
    private struct Vertex {
        var start, end, shape: SIMD4<Float>
    }
    private struct Key: Hashable {
        let kind: String
        let tiers: [Int]
    }
    private struct Batch {
        let key: Key
        let vertices: MTLBuffer
        let count: Int
        let instanced: Bool
        let light, dark: SIMD4<Float>
    }
    private let device: MTLDevice
    private let pipeline: MTLRenderPipelineState
    private let depth: MTLDepthStencilState?
    private var batches: [Batch] = []

    nonisolated init(device: MTLDevice, colorFormat: MTLPixelFormat, depthFormat: MTLPixelFormat, sampleCount: Int) throws {
        self.device = device
        let library = try device.makeLibrary(source: Self.shader, options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.label = "Layer facilities"
        descriptor.vertexFunction = library.makeFunction(name: "facilityVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "facilityFragment")
        descriptor.rasterSampleCount = sampleCount
        descriptor.depthAttachmentPixelFormat = depthFormat
        if depthFormat == .depth32Float_stencil8 { descriptor.stencilAttachmentPixelFormat = depthFormat }
        let attachment = descriptor.colorAttachments[0]!
        attachment.pixelFormat = colorFormat
        attachment.isBlendingEnabled = true
        attachment.sourceRGBBlendFactor = .sourceAlpha
        attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
        attachment.sourceAlphaBlendFactor = .one
        attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        let state = MTLDepthStencilDescriptor()
        state.depthCompareFunction = .lessEqual
        state.isDepthWriteEnabled = false
        depth = device.makeDepthStencilState(descriptor: state)
    }

    func clear() { batches.removeAll() }

    func add(scene: LayerSceneData, world: (SIMD3<Float>) -> SIMD3<Float>) {
        let tiers = Dictionary(scene.floors.map { ($0.id, $0.number) }, uniquingKeysWith: { first, _ in first })
        var groups: [Key: [Vertex]] = [:]
        func key(_ kind: String, _ floors: [Int]) -> Key {
            Key(kind: kind, tiers: Array(Set(floors.compactMap { tiers[$0] })).sorted())
        }
        for link in scene.connections {
            let group = key(link.kind, link.floors)
            let raw = link.positions
            let points = raw.map { p in world(link.kind == "zipline" ? p + Point(0, 0.25, 0) : p) }
            if link.kind == "bridge" || link.kind == "rainbowBridge" {
                Self.bridge(points: points, surface: link.surface, into: &groups[group, default: []])
                continue
            }
            let launch = link.kind == "jumpMachine" || link.kind == "launch"
            var track = points
            if launch && raw.count == 2 {
                let a = raw[0], b = raw[1]
                let apex = link.apex ?? max(a.y, b.y) + 3
                let rise = sqrt(max(0, apex - a.y)) + sqrt(max(0, apex - b.y))
                track = (0...24).map { index in
                    let t = Float(index) / 24
                    return world(a + (b - a) * t + Point(0, rise * rise * t * (1 - t), 0))
                }
            } else if link.kind == "jumpMachine", points.count == 1 {
                track = (0...16).map { index in
                    let angle = Float(index) * .pi / 8
                    return points[0] + Point(6 * cos(angle), 0.75, 6 * sin(angle))
                }
            }
            let dashed = launch || link.kind == "zipline"
            Self.stroke(track, width: dashed ? 1.5 : 1.3, period: dashed ? 7 : 0, into: &groups[group, default: []])
            let triangle = link.kind == "rope" || link.kind == "waterLift"
            let shape: Float = launch ? 3 : triangle ? 1 : 2
            for stop in points {
                Self.cap(stop, shape: shape, diameter: launch ? 5.5 : triangle ? 8 : 7, into: &groups[group, default: []])
            }
        }
        for item in scene.mechanisms {
            var track = (item.path ?? []).map(world)
            if item.kind == "wheel", let axis = item.axis, let radius = item.radius, let center = item.center,
               simd_length_squared(axis) > 0 {
                let rotation = simd_quatf(from: Point(0, 0, 1), to: simd_normalize(axis))
                track = (0...64).map { index in
                    let angle = Float(index) * .pi / 32
                    let offset = rotation.act(Point(radius * cos(angle), radius * sin(angle), 0))
                    return world(center) + offset * Point(1, 1, -1)
                }
            }
            Self.stroke(track, width: 1.5, period: 6, into: &groups[key("mechanism", item.floors), default: []])
        }
        for (key, vertices) in groups where !vertices.isEmpty {
            let buffer = vertices.withUnsafeBufferPointer { values in
                device.makeBuffer(bytes: values.baseAddress!, length: values.count * MemoryLayout<Vertex>.stride)
            }
            if let buffer {
                let instanced = key.kind != "bridge" && key.kind != "rainbowBridge"
                let rainbow: Float = key.kind == "rainbowBridge" ? 1 : 0
                batches.append(Batch(key: key, vertices: buffer, count: vertices.count, instanced: instanced,
                    light: SIMD4(color(key.kind, dark: false), rainbow), dark: SIMD4(color(key.kind, dark: true), rainbow)))
            }
        }
    }

    private static let corners: [SIMD2<Float>] = [[0, -1], [1, -1], [0, 1], [0, 1], [1, -1], [1, 1]]
    private static func stroke(_ points: [Point], width: Float, period: Float, into result: inout [Vertex]) {
        var distance: Float = 0
        for (a, b) in zip(points, points.dropFirst()) {
            let length = simd_distance(a, b)
            guard length > 0.0001 else { continue }
            result.append(Vertex(start: SIMD4(a, width), end: SIMD4(b, distance + length), shape: SIMD4(distance, 0, 0, period)))
            distance += length
        }
    }

    private static func cap(_ p: Point, shape: Float, diameter: Float, into result: inout [Vertex]) {
        result.append(Vertex(start: SIMD4(p, diameter), end: .zero, shape: SIMD4(0, 0, shape, 0)))
    }

    private static func bridge(points: [Point], surface: LayerSurfaceIndices?, into result: inout [Vertex]) {
        func vertex(_ p: Point, _ uv: SIMD2<Float>, edged: Bool) -> Vertex {
            Vertex(start: SIMD4(p, 0), end: .zero, shape: SIMD4(uv.x, uv.y, edged ? 4 : 5, 0))
        }
        if let surface {
            for index in surface.indices where Int(index) < points.count {
                let p = points[Int(index)]
                result.append(vertex(p, SIMD2(p.x, p.z), edged: false))
            }
            return
        }
        var distance: Float = 0
        for (a, b) in zip(points, points.dropFirst()) {
            let side = Point(-(b.z - a.z), 0, b.x - a.x)
            guard simd_length_squared(side) > 0.0001 else { continue }
            let normal = simd_normalize(side) * 1.6
            let length = simd_distance(a, b)
            for corner in corners {
                let base = corner.x == 0 ? a : b
                let uv = SIMD2(distance + corner.x * length, (corner.y + 1) * 1.6)
                result.append(vertex(base + normal * corner.y, uv, edged: true))
            }
            distance += length
        }
    }

    private func color(_ kind: String, dark: Bool) -> SIMD3<Float> {
        let rgb: SIMD3<Float>
        switch kind {
        case "rope": rgb = dark ? [255, 252, 81] : [255, 139, 56]
        case "waterLift": rgb = dark ? [255, 229, 36] : [189, 29, 32]
        case "zipline": rgb = [255, 196, 40]
        case "lift": rgb = [255, 162, 50]
        case "launch": rgb = [172, 156, 224]
        case "jumpMachine": rgb = [217, 98, 72]
        case "mechanism": rgb = [163, 242, 239]
        default: rgb = dark ? [228, 228, 228] : [51, 51, 51]
        }
        return rgb / 255
    }

    func draw(encoder: MTLRenderCommandEncoder, camera: LayerCamera, size: CGSize,
              floor: Int?, dark: Bool, hidden: Set<String> = [], opacity: Float = 1) {
        guard opacity > 0, size.width > 0, size.height > 0, !batches.isEmpty else { return }
        encoder.setRenderPipelineState(pipeline)
        encoder.setDepthStencilState(depth)
        encoder.setCullMode(.none)
        var opacity = opacity
        encoder.setFragmentBytes(&opacity, length: MemoryLayout<Float>.size, index: 1)
        var matrix = camera.matrix
        let dashScale = max(0.65, simd_length(SIMD3(matrix[0].y, matrix[1].y, matrix[2].y)) * Float(size.height) * 0.5)
        var screen = SIMD4(Float(size.width), Float(size.height), dashScale, 0)
        encoder.setVertexBytes(&matrix, length: MemoryLayout<simd_float4x4>.stride, index: 1)
        var previousMode: Bool?
        for batch in batches {
            if hidden.contains(batch.key.kind) { continue }
            if let floor, !batch.key.tiers.contains(floor) { continue }
            if previousMode != batch.instanced {
                screen.w = batch.instanced ? 1 : 0
                encoder.setVertexBytes(&screen, length: MemoryLayout<SIMD4<Float>>.stride, index: 2)
                previousMode = batch.instanced
            }
            var ink = dark ? batch.dark : batch.light
            encoder.setFragmentBytes(&ink, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
            encoder.setVertexBuffer(batch.vertices, offset: 0, index: 0)
            if batch.instanced {
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: batch.count)
            } else {
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: batch.count)
            }
        }
    }

    nonisolated private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct FacilityVertex { float4 a, b, shape; };
    struct FacilityVarying { float4 position [[position]]; float2 uv; float2 xz; float dash; float shape; };
    vertex FacilityVarying facilityVertex(uint index [[vertex_id]], uint instance [[instance_id]], device const FacilityVertex* vertices [[buffer(0)]],
                                           constant float4x4& matrix [[buffer(1)]], constant float4& screen [[buffer(2)]]) {
        FacilityVertex v = vertices[screen.w > 0 ? instance : index];
        if (screen.w > 0) {
            float2 corner = float2(index & 1, (index >> 1) * 2.0 - 1.0);
            if (v.shape.z == 0) {
                v.b.w = corner.x == 0 ? v.shape.x : v.b.w;
            } else {
                corner.x = corner.x * 2.0 - 1.0;
            }
            v.shape.xy = corner;
        }
        float4 p = matrix * float4(v.a.xyz, 1);
        float2 uv = v.shape.xy;
        if (v.shape.z == 0) {
            float4 q = matrix * float4(v.b.xyz, 1);
            float2 delta = (q.xy - p.xy) * screen.xy;
            float2 side = float2(-delta.y, delta.x) / max(length(delta), 1e-6);
            p = mix(p, q, v.shape.x);
            p.xy += side * (v.shape.y * v.a.w) / screen.xy;
            uv.x = v.b.w * screen.z;
        } else if (v.shape.z < 4) {
            p.xy += v.shape.xy * v.a.w / screen.xy;
        }
        p.z -= 0.000002;
        return { p, uv, v.a.xz, v.shape.w, v.shape.z };
    }
    fragment float4 facilityFragment(FacilityVarying v [[stage_in]], constant float4& ink [[buffer(0)]],
                                     constant float& opacity [[buffer(1)]]) {
        float alpha = 1.0;
        float3 color = ink.rgb;
        if (v.shape < 0.5 && v.dash > 0 && fmod(v.uv.x, v.dash) > 4.0) discard_fragment();
        if (v.shape == 1 && abs(v.uv.x) > (1.0 - v.uv.y) * 0.5) discard_fragment();
        if (v.shape == 2 && dot(v.uv, v.uv) > 1) discard_fragment();
        if (v.shape >= 4) {
            float phase = (v.uv.x - v.uv.y) / 1.45;
            float pixel = max(fwidth(phase), 0.001);
            float stripe = 1 - smoothstep(0.22 - pixel * 0.5, 0.22 + pixel * 0.5, abs(fract(phase) - 0.5));
            stripe = mix(stripe, 0.44f, smoothstep(0.25, 0.8, pixel));
            alpha = mix(0.12f, 0.87f, stripe);
            if (v.shape == 4 && min(v.uv.y, 3.2 - v.uv.y) < 0.25) alpha = 1;
            if (ink.w > 0) {
                float phaseTint = dot(v.xz, float2(0.042, 0.030)) + 0.10 * sin(0.072 * v.xz.y);
                float3 hue = 0.5 + 0.5 * cos(6.28318 * (phaseTint + float3(0, 0.667, 0.333)));
                color = mix(color, hue, 0.58f);
            }
        }
        return float4(color, alpha * opacity);
    }
    """
}


import MetalKit
import simd

/// Facilities share the terrain depth attachment. Stroke widths and endpoint sizes are in screen points.
@MainActor final class LayerFacilityRenderer {
    private typealias Point = SIMD3<Float>
    private struct Vertex {
        var start, end, shape: SIMD4<Float>
    }
    struct Key: Hashable {
        let kind: String
        let tiers: [Int]
    }
    // The GPU buffer is fully populated before this batch leaves the preparation task.
    struct Batch: @unchecked Sendable {
        let key: Key
        let vertices: MTLBuffer
        let count: Int
        let instanced: Bool
        let light, dark: SIMD4<Float>
    }
    private struct Pipeline {
        let state: MTLRenderPipelineState
        let depth: MTLDepthStencilState?
    }

    private struct PipelineKey: Hashable {
        let device: ObjectIdentifier
        let colorFormat, depthFormat: MTLPixelFormat
        let sampleCount: Int
    }

    private nonisolated static let pipelineCache = MetalPipelineCache<PipelineKey, Pipeline>()
    private let pipeline: Pipeline

    nonisolated init(device: MTLDevice, colorFormat: MTLPixelFormat, depthFormat: MTLPixelFormat, sampleCount: Int) throws {
        let key = PipelineKey(device: ObjectIdentifier(device), colorFormat: colorFormat,
                              depthFormat: depthFormat, sampleCount: sampleCount)
        pipeline = try Self.pipelineCache.value(for: key) {
            try Self.makePipeline(device: device, colorFormat: colorFormat, depthFormat: depthFormat, sampleCount: sampleCount)
        }
    }

    private nonisolated static func makePipeline(device: MTLDevice, colorFormat: MTLPixelFormat,
                                                  depthFormat: MTLPixelFormat, sampleCount: Int) throws -> Pipeline {
        let library = try MetalShaders.library(for: device)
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
        let pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        let state = MTLDepthStencilDescriptor()
        state.depthCompareFunction = .lessEqual
        state.isDepthWriteEnabled = false
        return Pipeline(state: pipeline, depth: device.makeDepthStencilState(descriptor: state))

    }

    nonisolated static func prepare(scene: LayerSceneData, device: MTLDevice,
                                    world: (SIMD3<Float>) -> SIMD3<Float>) -> [Batch] {
        var batches: [Batch] = []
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
        return batches
    }

    private nonisolated static let corners: [SIMD2<Float>] = [[0, -1], [1, -1], [0, 1], [0, 1], [1, -1], [1, 1]]
    private nonisolated static func stroke(_ points: [Point], width: Float, period: Float, into result: inout [Vertex]) {
        var distance: Float = 0
        for (a, b) in zip(points, points.dropFirst()) {
            let length = simd_distance(a, b)
            guard length > 0.0001 else { continue }
            result.append(Vertex(start: SIMD4(a, width), end: SIMD4(b, distance + length), shape: SIMD4(distance, 0, 0, period)))
            distance += length
        }
    }

    private nonisolated static func cap(_ p: Point, shape: Float, diameter: Float, into result: inout [Vertex]) {
        result.append(Vertex(start: SIMD4(p, diameter), end: .zero, shape: SIMD4(0, 0, shape, 0)))
    }

    private nonisolated static func bridge(points: [Point], surface: LayerSurfaceIndices?, into result: inout [Vertex]) {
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

    private nonisolated static func color(_ kind: String, dark: Bool) -> SIMD3<Float> {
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

    func draw(encoder: MTLRenderCommandEncoder, batches: [Batch], camera: LayerCamera, size: CGSize,
              floor: Int?, dark: Bool, hidden: Set<String> = [], opacity: Float = 1) {
        guard opacity > 0, size.width > 0, size.height > 0, !batches.isEmpty else { return }
        encoder.setRenderPipelineState(pipeline.state)
        encoder.setDepthStencilState(pipeline.depth)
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

}

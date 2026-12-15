import MetalKit
import simd

struct LayerTrackerDecoration {
    private var y = LayerSpring(), opacity = LayerSpring()
    private var previous: Double?
    private var pulseStart = -Double.infinity
    private var wasMoving = false
    private(set) var height: Float?
    private var visible: Float = 0
    private(set) var pulse: Float = 0
    var groundY: Float { y.value }
    var alpha: Float { opacity.value }

    mutating func hit(_ value: Float?) {
        if let value {
            if height == nil || opacity.value == 0 { y.snap(value) }
            height = value
            visible = 1
        } else { visible = 0 }
    }

    mutating func update(cursor: LayerTrackerCursorPose, now: Double, reduced: Bool) -> Bool {
        let dt = Float(max(0, (now - (previous ?? now)) / 1000))
        previous = now
        if reduced || cursor.moving { pulseStart = -.infinity }
        else if wasMoving { pulseStart = now }
        wasMoving = cursor.moving
        let phase = (now - pulseStart) / 1200
        pulse = phase < 1 ? Float(pow(sin(Double.pi * phase), 2)) : 0
        let fading = opacity.step(visible, dt: dt, time: 0.10, instant: reduced)
        var settling = false
        if let height { settling = y.step(min(height, cursor.position.y), dt: dt, time: 0.14, instant: reduced) }
        y.constrain(-.infinity, cursor.position.y)
        return phase < 1 || fading || (visible > 0 && settling)
    }
}

struct LayerTrackerCursorRenderer {
    private struct Key: Hashable { let device: ObjectIdentifier; let samples: Int }
    private struct Vertex {
        var point, normal: SIMD4<Float>
        init(_ xyz: SIMD3<Float>, normal: SIMD3<Float> = .zero, alpha: Float = 1) {
            point = SIMD4(xyz, alpha)
            self.normal = SIMD4(normal, 0)
        }
    }
    private struct Uniforms {
        var projection, model: simd_float4x4
        var color, emissive, material, view: SIMD4<Float>
    }
    private struct Geometry {
        let buffer: MTLBuffer
        let core, casing, shadow, ring, stem: Range<Int>
    }
    private struct Resources {
        let solid, blend: MTLRenderPipelineState
        let write, overlay, rim: MTLDepthStencilState
        let geometry: Geometry
    }
    private enum Failure: Error { case missingResource }
    private static let cache = MetalPipelineCache<Key, Resources>()
    private let resources: Resources

    init(device: MTLDevice, samples: Int) throws {
        resources = try Self.cache.value(for: Key(device: ObjectIdentifier(device), samples: samples)) {
            guard let library = device.makeDefaultLibrary() else { throw Failure.missingResource }
            func pipeline(blend: Bool) throws -> MTLRenderPipelineState {
                let descriptor = MTLRenderPipelineDescriptor()
                descriptor.label = blend ? "Layer locator alpha" : "Layer locator badge"
                descriptor.vertexFunction = library.makeFunction(name: "layerLocatorVertex")
                descriptor.fragmentFunction = library.makeFunction(name: "layerLocatorFragment")
                descriptor.rasterSampleCount = samples
                descriptor.depthAttachmentPixelFormat = .depth32Float
                let color = descriptor.colorAttachments[0]!
                color.pixelFormat = .bgra8Unorm_srgb
                if blend {
                    color.isBlendingEnabled = true
                    color.sourceRGBBlendFactor = .sourceAlpha
                    color.destinationRGBBlendFactor = .oneMinusSourceAlpha
                    color.sourceAlphaBlendFactor = .one
                    color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
                }
                return try device.makeRenderPipelineState(descriptor: descriptor)
            }
            func depth(_ comparison: MTLCompareFunction, write: Bool) throws -> MTLDepthStencilState {
                let descriptor = MTLDepthStencilDescriptor()
                descriptor.depthCompareFunction = comparison
                descriptor.isDepthWriteEnabled = write
                guard let depth = device.makeDepthStencilState(descriptor: descriptor) else { throw Failure.missingResource }
                return depth
            }
            return try Resources(solid: pipeline(blend: false), blend: pipeline(blend: true),
                                 write: depth(.lessEqual, write: true), overlay: depth(.lessEqual, write: false),
                                 rim: depth(.greater, write: false), geometry: Self.makeGeometry(device))
        }
    }

    private static func makeGeometry(_ device: MTLDevice) throws -> Geometry {
        let outer: [SIMD2<Float>] = [[0, 0.6], [0.405, -0.4], [0, -0.21], [-0.405, -0.4]]
        func inset(_ distance: Float) -> [SIMD2<Float>] {
            let normals = outer.indices.map { i -> SIMD2<Float> in
                let d = outer[(i + 1) % 4] - outer[i]
                return simd_normalize(SIMD2(d.y, -d.x))
            }
            return outer.indices.map { i in
                let a = normals[(i + 3) % 4], b = normals[i]
                let determinant = a.x * b.y - a.y * b.x
                return outer[i] + SIMD2(b.y - a.y, a.x - b.x) * (distance / determinant)
            }
        }
        let bevel = inset(0.016), inner = inset(0.06)
        let bottom: Float = 0.04, midBottom: Float = 0.056, midTop: Float = 0.114, top: Float = 0.13
        func p(_ xz: SIMD2<Float>, _ y: Float) -> SIMD3<Float> { [xz.x, y, xz.y] }
        var vertices = [Vertex]()
        func face(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>, alpha: SIMD3<Float> = SIMD3(repeating: 1)) {
            let n = simd_normalize(simd_cross(b - a, c - a))
            vertices.append(Vertex(a, normal: n, alpha: alpha.x))
            vertices.append(Vertex(b, normal: n, alpha: alpha.y))
            vertices.append(Vertex(c, normal: n, alpha: alpha.z))
        }
        face(p(inner[0], top), p(inner[1], top), p(inner[2], top))
        face(p(inner[0], top), p(inner[2], top), p(inner[3], top))
        face(p(inner[0], bottom), p(inner[2], bottom), p(inner[1], bottom))
        face(p(inner[0], bottom), p(inner[3], bottom), p(inner[2], bottom))
        let core = 0..<vertices.count
        for i in outer.indices {
            let j = (i + 1) % 4
            face(p(bevel[i], top), p(bevel[j], top), p(inner[j], top))
            face(p(bevel[i], top), p(inner[j], top), p(inner[i], top))
            face(p(bevel[i], top), p(outer[i], midTop), p(outer[j], midTop))
            face(p(bevel[i], top), p(outer[j], midTop), p(bevel[j], top))
            face(p(outer[i], midTop), p(outer[i], midBottom), p(outer[j], midBottom))
            face(p(outer[i], midTop), p(outer[j], midBottom), p(outer[j], midTop))
            face(p(outer[i], midBottom), p(bevel[i], bottom), p(bevel[j], bottom))
            face(p(outer[i], midBottom), p(bevel[j], bottom), p(outer[j], midBottom))
            face(p(bevel[i], bottom), p(inner[j], bottom), p(bevel[j], bottom))
            face(p(bevel[i], bottom), p(inner[i], bottom), p(inner[j], bottom))
        }
        let casing = core.upperBound..<vertices.count
        func circle(_ i: Int, count: Int, radius: Float, y: Float = 0) -> SIMD3<Float> {
            let a = Float(i) * (2 * .pi / Float(count))
            return [cos(a) * radius, y, -sin(a) * radius]
        }
        for i in 0..<32 {
            face(.zero, circle(i, count: 32, radius: 1.05), circle(i + 1, count: 32, radius: 1.05), alpha: [0.30, 0, 0])
        }
        let shadow = casing.upperBound..<vertices.count
        for i in 0..<36 {
            let a = circle(i, count: 36, radius: 0.72), b = circle(i, count: 36, radius: 0.80)
            let c = circle(i + 1, count: 36, radius: 0.72), d = circle(i + 1, count: 36, radius: 0.80)
            face(a, b, d); face(a, d, c)
        }
        let ring = shadow.upperBound..<vertices.count
        for i in 0..<8 {
            let a = circle(i, count: 8, radius: 0.035), b = circle(i + 1, count: 8, radius: 0.035)
            let c = a + [0, 1, 0], d = b + [0, 1, 0]
            face(a, c, b); face(b, c, d)
        }
        let stem = ring.upperBound..<vertices.count
        guard let buffer = vertices.withUnsafeBytes({
            device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
        }) else { throw Failure.missingResource }
        return Geometry(buffer: buffer, core: core, casing: casing, shadow: shadow, ring: ring, stem: stem)
    }

    func draw(_ encoder: MTLRenderCommandEncoder, cursor: LayerTrackerCursorPose, decoration: LayerTrackerDecoration,
              projection: simd_float4x4, ppu: Float, frame: LayerWorldFrame, dark: Bool) {
        let geometry = resources.geometry
        let view = simd_normalize(-SIMD3(projection[0].z, projection[1].z, projection[2].z))
        encoder.setVertexBuffer(geometry.buffer, offset: 0, index: 0)
        var pose = cursor.position
        pose.y += decoration.pulse * min(0.12, 0.8 / max(ppu, 1e-6))
        let scale = boundIcon(30 / max(ppu, 1e-6))
        let yaw = simd_quatf(angle: cursor.heading, axis: SIMD3(0, 1, 0))
        let pitch = simd_quatf(angle: -min(.pi / 10, max(-.pi / 10, cursor.pitch)), axis: SIMD3(1, 0, 0))
        let rotation = simd_float4x4(yaw * pitch)
        func model(_ translation: SIMD3<Float>, _ scale: SIMD3<Float>, rotation: simd_float4x4 = matrix_identity_float4x4) -> simd_float4x4 {
            simd_float4x4(rotation.columns.0 * scale.x, rotation.columns.1 * scale.y, rotation.columns.2 * scale.z, SIMD4(translation, 1))
        }
        func rgb(_ value: Int, alpha: Float = 1) -> SIMD4<Float> {
            SIMD4(Float((value >> 16) & 255), Float((value >> 8) & 255), Float(value & 255), alpha * 255) / 255
        }
        func emit(_ range: Range<Int>, model: simd_float4x4, color: SIMD4<Float>, emissive: SIMD4<Float> = .zero,
                  material: SIMD4<Float> = .zero) {
            var uniforms = Uniforms(projection: projection, model: model, color: color, emissive: emissive,
                                    material: material, view: SIMD4(view, 0))
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: range.lowerBound, vertexCount: range.count)
        }
        let badge = model(pose, SIMD3(repeating: scale), rotation: rotation)
        encoder.setFrontFacing(.counterClockwise)
        encoder.setCullMode(.back)
        encoder.setRenderPipelineState(resources.solid)
        encoder.setDepthStencilState(resources.write)
        emit(geometry.core, model: badge, color: rgb(dark ? 0xffffff : 0xfafaf8),
             emissive: rgb(dark ? 0xf2f2ee : 0xffffff, alpha: dark ? 0.28 : 0.18), material: [0.48, 0.02, 1, 0])
        emit(geometry.casing, model: badge, color: rgb(dark ? 0x454543 : 0x2f2f2d),
             emissive: rgb(dark ? 0x242422 : 0, alpha: dark ? 0.24 : 0), material: [0.36, 0.22, 1, 0])
        encoder.setRenderPipelineState(resources.blend)
        if decoration.alpha > 0 {
            let ground = SIMD3(pose.x, decoration.groundY, pose.z)
            let ring = dark ? 0xf5d442 : 0xc49506
            encoder.setDepthStencilState(resources.overlay)
            emit(geometry.shadow, model: model(ground + [0, 0.025, 0], SIMD3(repeating: 1)),
                 color: rgb(dark ? 0x000914 : 0x101927, alpha: decoration.alpha))
            emit(geometry.ring, model: model(ground + [0, 0.045, 0], SIMD3(repeating: 1)),
                 color: rgb(ring, alpha: (0.58 - 0.18 * decoration.pulse) * decoration.alpha))
            let clearance = frame.gameY(cursor.position.y) - frame.gameY(ground.y)
            let t = max(0, min(1, (clearance - 0.25) / 0.2))
            let reveal = t * t * (3 - 2 * t)
            if reveal > 0 {
                let length = (pose.y - ground.y) * reveal
                emit(geometry.stem, model: model(pose - [0, length, 0], [1, length, 1]),
                     color: rgb(ring, alpha: 0.55 * decoration.alpha * reveal))
            }
        }
        encoder.setDepthStencilState(resources.rim)
        encoder.setDepthBias(-2, slopeScale: -1, clamp: 0)
        emit(geometry.core.lowerBound..<geometry.casing.upperBound, model: badge,
             color: rgb(dark ? 0xfff0a0 : 0x333330, alpha: 0.24))
        encoder.setDepthBias(0, slopeScale: 0, clamp: 0)
        encoder.setCullMode(.none)
    }
}

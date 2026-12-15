import CoreGraphics
import simd

struct DialContacts {
    enum Gesture { case orbit, pan }
    struct Contact {
        let id: Int
        var point: CGPoint
    }

    private var first: Contact?
    private var second: Contact?
    private var ignored = 0
    private var press: CGPoint?
    private var gesture = Gesture.orbit
    var active: Bool { first != nil || second != nil || ignored > 0 }

    mutating func begin(_ id: Int, at point: CGPoint, gesture: Gesture, camera: inout DialCamera) {
        if !active {
            self.gesture = gesture
            first = Contact(id: id, point: point)
            press = gesture == .orbit ? point : nil
            camera.beginGesture(orbit: gesture == .orbit)
        } else {
            press = nil
            if second == nil, first != nil, ignored == 0 {
                second = Contact(id: id, point: point)
            } else {
                ignored += 1
            }
        }
    }

    mutating func move(_ id: Int, to point: CGPoint, camera: inout DialCamera) {
        let movingFirst = first?.id == id
        guard let contact = movingFirst ? first : second, contact.id == id else { return }
        let delta = CGPoint(x: point.x - contact.point.x, y: point.y - contact.point.y)
        if let press, hypot(point.x - press.x, point.y - press.y) > 6 { self.press = nil }
        if movingFirst { first?.point = point } else { second?.point = point }
        guard ignored == 0, delta != .zero else { return }
        if let other = (movingFirst ? second : first)?.point {
            camera.pinch(before: hypot(contact.point.x - other.x, contact.point.y - other.y),
                         after: hypot(point.x - other.x, point.y - other.y),
                         at: CGPoint(x: (contact.point.x + other.x) / 2, y: (contact.point.y + other.y) / 2),
                         by: CGPoint(x: delta.x / 2, y: delta.y / 2))
        } else if gesture == .orbit {
            camera.orbit(by: delta)
        } else {
            camera.pan(by: delta)
        }
    }

    mutating func end(_ id: Int, at point: CGPoint) -> Bool {
        let tracked = first?.id == id || second?.id == id
        guard tracked else { ignored = max(0, ignored - 1); return false }
        let activates = press.map { hypot(point.x - $0.x, point.y - $0.y) <= 6 } ?? false
        press = nil
        if first?.id == id {
            first = second
            second = nil
        } else {
            second = nil
        }
        return activates
    }

    mutating func cancel() { self = DialContacts() }
}

struct DialPicking: Sendable {
    private struct Target: Sendable {
        let area: Int
        let inverse: simd_float4x4
        let mesh: DialScenePack.Mesh
        let slots: [DialScenePack.Node.Slot]
    }

    private struct Ray {
        let origin, direction: SIMD3<Float>

        func transformed(by matrix: simd_float4x4) -> Ray {
            Ray(origin: (matrix * SIMD4(origin, 1)).xyz, direction: (matrix * SIMD4(direction, 0)).xyz)
        }

        func intersects(minimum: SIMD3<Float>, maximum: SIMD3<Float>, limit: Float) -> Bool {
            var near: Float = 0
            var far = limit
            for axis in 0..<3 {
                if direction[axis] == 0 {
                    if origin[axis] < minimum[axis] || origin[axis] > maximum[axis] { return false }
                } else {
                    let a = (minimum[axis] - origin[axis]) / direction[axis]
                    let b = (maximum[axis] - origin[axis]) / direction[axis]
                    near = max(near, min(a, b))
                    far = min(far, max(a, b))
                    if near > far { return false }
                }
            }
            return true
        }

        func triangle(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>, side: Int) -> Float? {
            let first = b - a, second = c - a
            let p = simd_cross(direction, second)
            let determinant = simd_dot(first, p)
            let epsilon: Float = 1e-7
            switch side {
            case 0: guard determinant > epsilon else { return nil }
            case 1: guard determinant < -epsilon else { return nil }
            default: guard abs(determinant) > epsilon else { return nil }
            }
            let offset = origin - a
            let u = simd_dot(offset, p) / determinant
            guard u >= 0, u <= 1 else { return nil }
            let q = simd_cross(offset, first)
            let v = simd_dot(direction, q) / determinant
            guard v >= 0, u + v <= 1 else { return nil }
            let distance = simd_dot(second, q) / determinant
            return distance >= 0 ? distance : nil
        }
    }

    private let pack: DialScenePack
    private let platforms, landmarks, buildings: [Target]

    init(_ pack: DialScenePack) {
        self.pack = pack
        let manifest = pack.manifest
        let owners = Dictionary(uniqueKeysWithValues: manifest.areas.enumerated().map { ($1.subregion, $0) })
        var platforms: [Target] = [], landmarks: [Target] = [], buildings: [Target] = []
        for node in manifest.nodes where node.visible {
            guard let pick = node.pick, let area = owners[pick], let meshID = node.mesh, let slots = node.slots,
                  manifest.meshes[meshID].bvhOffset != nil else { continue }
            let target = Target(area: area, inverse: DialScenePack.transform(node.matrix).inverse,
                                mesh: manifest.meshes[meshID], slots: slots)
            if node.name == "DijiangHull" || node.name == "WeekraidPlatform" ||
                (!manifest.areas[area].native && node.renderOrder == 19) {
                platforms.append(target)
            } else if !manifest.areas[area].native {
                landmarks.append(target)
            } else {
                // The exporter inherits building ownership and excludes outline-only meshes.
                buildings.append(target)
            }
        }
        self.platforms = platforms
        self.landmarks = landmarks
        self.buildings = buildings
    }

    func pick(at point: CGPoint, frame: DialCamera.Frame) -> Int? {
        let x = Float(2 * point.x / frame.viewport.width - 1)
        let y = Float(1 - 2 * point.y / frame.viewport.height)
        let near = frame.inverse * SIMD4(x, y, 0, 1)
        let far = frame.inverse * SIMD4(x, y, 1, 1)
        let line = far.xyz / far.w - near.xyz / near.w
        let depth = simd_length(line)
        let ray = Ray(origin: near.xyz / near.w, direction: line / depth)
        let platform = nearest(platforms, ray: ray, limit: depth)
        if let landmark = nearest(landmarks, ray: ray, limit: platform?.distance ?? depth,
                                  excluding: platform?.area) { return landmark.area }
        return platform?.area ?? nearest(buildings, ray: ray, limit: depth)?.area
    }

    private func nearest(_ targets: [Target], ray: Ray, limit: Float, excluding: Int? = nil) -> (area: Int, distance: Float)? {
        var closest = limit
        var area: Int?
        let data = pack.mapping.bytes
        func vector(_ offset: Int) -> SIMD3<Float> {
            SIMD3(data.load(fromByteOffset: offset, as: Float.self),
                  data.load(fromByteOffset: offset + 4, as: Float.self),
                  data.load(fromByteOffset: offset + 8, as: Float.self))
        }
        for target in targets where target.area != excluding {
            let mesh = target.mesh
            guard let base = mesh.bvhOffset else { continue }
            // Testing in mesh space also reverses world winding for mirrored
            // instances, just as the renderer's negativeDeterminant facing does.
            let local = ray.transformed(by: target.inverse)
            func vertex(_ index: Int) -> SIMD3<Float> {
                let offset = mesh.indexOffset + index * mesh.indexWidth
                let value = mesh.indexWidth == 2 ? Int(data.load(fromByteOffset: offset, as: UInt16.self))
                    : Int(data.load(fromByteOffset: offset, as: UInt32.self))
                return vector(mesh.vertexOffset + value * DialScenePack.vertexStride)
            }
            func visit(_ offset: Int) {
                guard local.intersects(minimum: vector(offset), maximum: vector(offset + 12), limit: closest) else { return }
                let left = data.load(fromByteOffset: offset + 32, as: Int32.self)
                if left >= 0 {
                    visit(base + Int(left) * 40)
                    visit(base + Int(data.load(fromByteOffset: offset + 36, as: Int32.self)) * 40)
                    return
                }
                let start = Int(data.load(fromByteOffset: offset + 24, as: Int32.self)) * 3
                let end = start + Int(data.load(fromByteOffset: offset + 28, as: Int32.self)) * 3
                for slot in target.slots {
                    let first = max(start, slot.start), last = min(end, slot.start + slot.count)
                    let material = pack.manifest.materials[slot.material]
                    guard first < last, material.visible, !material.defines.contains("OUTLINE") else { continue }
                    for index in stride(from: first, to: last, by: 3) {
                        if let distance = local.triangle(vertex(index), vertex(index + 1), vertex(index + 2), side: material.side),
                           distance < closest {
                            closest = distance
                            area = target.area
                        }
                    }
                }
            }
            visit(base)
        }
        return area.map { ($0, closest) }
    }
}

private extension SIMD4 where Scalar == Float {
    var xyz: SIMD3<Float> { SIMD3(x, y, z) }
}

struct DialHighlights {
    struct Attribute {
        let area, material, component: Int
        let base, active, duration: Float
    }

    let attributes: [Attribute]
    private var transitions: [Transition]
    private(set) var values: [SIMD4<Float>]
    private(set) var hovered: Int?
    private(set) var isMoving = false

    private struct Transition {
        var from, to: Float
        var start: Double = 0
    }

    init(_ manifest: DialScenePack.Manifest) {
        func levelKey(_ level: String) -> String {
            level.hasPrefix("map01_") || level.hasPrefix("map02_") ? String(level.dropFirst(6)) : level
        }
        let areas = Dictionary(uniqueKeysWithValues: manifest.areas.enumerated().map { (levelKey($1.level), $0) })
        attributes = manifest.tracks.compactMap { track in
            guard let area = areas[levelKey(track.level)],
                  let component = ["_Lightness": 0, "_Alpha": 1, "uHover": 2][track.property] else { return nil }
            return Attribute(area: area, material: track.material, component: component, base: track.base,
                             active: track.active, duration: track.duration > 0 ? track.duration : 1 / 6)
        }
        transitions = attributes.map { Transition(from: $0.base, to: $0.base) }
        values = manifest.materials.map { material in
            SIMD4(material.uniforms["_Lightness"]?.first ?? 0, material.uniforms["_Alpha"]?.first ?? 0,
                  material.uniforms["uHover"]?.first ?? 0, 0)
        }
    }

    mutating func select(_ area: Int?, at time: Double, immediate: Bool) {
        guard hovered != area else { return }
        advance(at: time)
        let previous = hovered
        hovered = area
        for (index, attribute) in attributes.enumerated() where attribute.area == previous || attribute.area == area {
            let current = values[attribute.material][attribute.component]
            let target = attribute.area == area ? attribute.active : attribute.base
            transitions[index] = immediate ? Transition(from: target, to: target)
                : Transition(from: current, to: target, start: time)
            if immediate { values[attribute.material][attribute.component] = target }
        }
        advance(at: time)
    }

    mutating func advance(at time: Double) {
        isMoving = false
        for (index, attribute) in attributes.enumerated() {
            let transition = transitions[index]
            guard transition.from != transition.to else { continue }
            let t = min(1, max(0, Float(time - transition.start) / attribute.duration))
            let ease = t * t * (3 - 2 * t)
            values[attribute.material][attribute.component] = transition.from + (transition.to - transition.from) * ease
            if t == 1 { transitions[index].from = transition.to } else { isMoving = true }
        }
    }
}

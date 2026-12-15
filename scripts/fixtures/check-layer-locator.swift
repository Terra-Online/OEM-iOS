import Foundation
import simd

@main struct CheckLayerLocator {
    static func main() throws {
        let root = URL(fileURLWithPath: "OEMiOS/Resources/Assets", isDirectory: true)
        let store = try LayerSceneStore(directory: root.appendingPathComponent("layers"))
        struct Rules: Decodable { let geometry: [String: LayerLocatorGeometry] }
        let rules = try JSONDecoder().decode(Rules.self, from: Data(contentsOf: root.appendingPathComponent("locator-rules.json")))
        let destinations = store.destinations.map(LayerDestination.init)
        let resolver = LayerLocatorResolver(destinations: destinations, geometry: rules.geometry, metadata: { try store.portalEntry(level: $0) })
        let binding = LocatorBinding(sessionID: UUID(), uid: "fixture", role: "1", server: 1,
                                     endpoint: URL(string: "https://example.test")!)
        func packet(_ level: String, _ map: String, hint: String? = nil, sequence: UInt64 = 1,
                    x: Double = 0, y: Double = 0) -> LocatorPacket {
            LocatorPacket(position: [1, 2, 3], levelId: level, mapId: map, lat: -y, lng: x,
                          profile: "fixture", regionKey: nil, subregion: hint, sequence: sequence,
                          receivedAtMs: Double(sequence) * 1000, binding: binding)
        }
        func expect(_ packet: LocatorPacket, _ target: LayerLocatorTarget) throws {
            let actual = try resolver.resolve(packet, current: nil)
            precondition(actual == target, "\(packet.levelId), \(packet.mapId): \(actual) ≠ \(target)")
        }
        func destination(_ level: String) -> LayerDestination { destinations.first { $0.level == level }! }

        try expect(packet("base01_lv001", "base01"), .layers(destination("base01_lv001"), exact: true))
        try expect(packet("base01_lv002", "base01"), .planar(region: "Dijiang"))
        try expect(packet("base01_lv002", "base01_lv003"), .unresolved)
        try expect(packet("base01_lv002", "map01"), .unresolved)
        try expect(packet("", "dung01"), .layers(destination("dung01_wrdg001"), exact: true))
        try expect(packet("", ""), .unresolved)
        try expect(packet("map01_lv001", "map02"), .unresolved)
        try expect(packet("map01_lv001", "map01_lv002"), .unresolved)
        try expect(packet("map01", "unknown"), .unresolved)
        try expect(packet("map01", "map01", hint: "WL_1"), .unresolved)

        let area = destinations.first { $0.subregion == "VL_1" }!
        let previous = packet("map01", "map01", hint: "VL_1")
        let inferred = packet("map01", "map01", hint: "VL_1", sequence: 2)
        try expect(inferred, .layers(area, exact: false))
        precondition(resolver.confirms(previous, destination: area, current: inferred))
        precondition(!resolver.confirms(previous, destination: area, current: packet("map01", "map01", hint: "VL_1", sequence: 3)))
        let tower = try resolver.resolve(packet("indie_dg007", "map02"), current: nil)
        precondition(tower == .layers(LayerDestination(level: "indie_dg007", regionKey: "Wuling", subregion: "WL_4"), exact: true))
        precondition(packet("base01", "base01").sample(level: "base01_lv001").position == [-3, 2, 1])
        let emptyDeck = LayerLocatorResolver(destinations: [], geometry: rules.geometry, metadata: { _ in nil })
        let absentMain = try emptyDeck.resolve(packet("base01", "base01"), current: nil)
        precondition(absentMain == .planar(region: "Dijiang"))

        let graphRoot = destination("map01_lv001")
        let middle = "indie_dg099", goal = "indie_dg098", differentArea = "indie_dg097"
        func metadata(_ level: String, edges: [String]) throws -> LayerSceneStore.PortalEntry {
            let links = edges.map { ["target": $0, "regionKey": graphRoot.regionKey, "subregion": graphRoot.subregion] }
            return try JSONDecoder().decode(LayerSceneStore.PortalEntry.self, from: JSONSerialization.data(withJSONObject: [
                "level": level, "regionKey": graphRoot.regionKey, "subregion": graphRoot.subregion, "portals": links,
            ]))
        }
        let graph = [graphRoot.level: try metadata(graphRoot.level, edges: [middle]),
                     middle: try metadata(middle, edges: [graphRoot.level, goal])]
        let cyclic = LayerLocatorResolver(destinations: [graphRoot], geometry: rules.geometry, metadata: { graph[$0] })
        let traversed = try cyclic.resolve(packet(goal, "map01", hint: graphRoot.subregion), current: nil)
        precondition(traversed == .layers(LayerDestination(level: goal, regionKey: graphRoot.regionKey, subregion: graphRoot.subregion), exact: true))
        let unreachable = try cyclic.resolve(packet(differentArea, "map01", hint: graphRoot.subregion), current: nil)
        precondition(unreachable == .unresolved)

        let outline: [[Double]] = [[0, 0], [10, 0], [10, 10], [0, 10]]
        let hole: [[Double]] = [[3, 3], [7, 3], [7, 7], [3, 7]]
        let a = LayerLocatorGeometry.Area(id: "A", name: "A", polygon: [outline, hole], bounds: nil)
        let b = LayerLocatorGeometry.Area(id: "B", name: "B", polygon: [outline, hole], bounds: nil)
        let fallback = LayerLocatorGeometry.Area(id: "C", name: "C", polygon: nil, bounds: [[0, 0], [100, 100]])
        let testGeometry = LayerLocatorGeometry(coordZoom: 1, subregions: ["B", "A", "C"], areas: [b, a, fallback])
        precondition(testGeometry.subregion(lat: -0.5, lng: 0) == "A")
        precondition(testGeometry.subregion(lat: -2, lng: 2) == nil)
        precondition(testGeometry.subregion(lat: -1.5, lng: 2) == nil)
        precondition(testGeometry.subregion(lat: -7, lng: 7) == nil)
        let deep = LayerLocatorGeometry.Area(id: "Z", name: "Z", polygon: [outline], bounds: nil)
        let shallow = LayerLocatorGeometry.Area(id: "A", name: "A", polygon: [[[0, 0], [10, 0], [10, 3], [0, 3]]], bounds: nil)
        let overlap = LayerLocatorGeometry(coordZoom: 0, subregions: ["A", "Z"], areas: [shallow, deep])
        precondition(overlap.subregion(lat: -2.5, lng: 5) == "Z")

        for k: Float in [1, 1.5] {
            let width = LayerFraming.scale(size: [400, 900], fill: [0.88, 0.88], extent: [800, 25], horizontal: k)
            let height = LayerFraming.scale(size: [400, 900], fill: [0.88, 0.88], extent: [25, 500], horizontal: k)
            precondition(abs(width - 0.44 * k) < 1e-6)
            precondition(abs(height - 1.584) < 1e-6)
            precondition(abs(LayerFraming.limitPortals(width, size: [400, 900], span: [1000, 10]) - 0.364) < 1e-6)
        }
        print("Layer locator routing, authored index traversal, polygon edges, holes, ties, confirmation and framing checks passed.")
        try verifyTracker(binding: binding)
        try verifyTerrain()
    }

    static func verifyTracker(binding: LocatorBinding) throws {
        struct Goldens: Decodable {
            struct Event: Decodable { let time: Double; let position: SIMD3<Float> }
            struct Frame: Decodable { let time: Double; let event: Int; let capture: Bool; let values: [Float] }
            let stepSizes: [Float]
            let springValues: [[Float]]
            let events: [Event]
            let cases: [[Frame]]
        }
        let file = URL(fileURLWithPath: CommandLine.arguments[1])
        let goldens = try JSONDecoder().decode(Goldens.self, from: Data(contentsOf: file))
        var spring = LayerSpring(value: 1.5, velocity: -0.5)
        for (i, dt) in goldens.stepSizes.enumerated() {
            spring.step(8, dt: dt, time: 0.55, rate: 12, error: 0.01, speed: 0.03)
            precondition(abs(spring.value - goldens.springValues[i][0]) < 1e-5)
            precondition(abs(spring.velocity - goldens.springValues[i][1]) < 1e-5)
        }
        let world = LayerWorldFrame(minimum: .zero, maximum: .zero, level: "fixture")
        let layout = LayerTrackerFrame(width: 402, height: 874, left: 0, bottom: 120, frameHeight: 400,
                                       minZoom: 0.3, maxZoom: 16, reducedMotion: false, near: 0.1, far: 6000)
        let view = LayerTrackerViewState(mode: .tracking, follow: true, centered: true, binding: binding)
        for frames in goldens.cases {
            let tracker = LayerTrackerCamera(world: world, direction: [0, 0, 1], span: 200)
            tracker.setView(view)
            var pose = LayerTrackerPose(eye: [0, 100, 200], target: .zero, zoom: 1)
            var event = 0
            for frame in frames {
                if frame.event != event {
                    let packet = goldens.events[event]
                    event = frame.event
                    precondition(tracker.setSample(TrackerSample(level: "fixture", position: packet.position,
                                                                 sequence: UInt64(event), receivedAtMs: packet.time)))
                }
                let result = tracker.update(now: frame.time, frame: layout, current: pose, canWrite: true)
                pose = result.pose ?? pose
                guard frame.capture, let cursor = result.cursor else { continue }
                let actual = [cursor.position.x, cursor.position.y, cursor.position.z, cursor.heading, cursor.pitch,
                              pose.eye.x, pose.eye.y, pose.eye.z, pose.target.x, pose.target.y, pose.target.z, pose.zoom]
                for (i, pair) in zip(actual, frame.values).enumerated() {
                    let error = i == 3 ? abs(atan2(sin(pair.0 - pair.1), cos(pair.0 - pair.1))) : abs(pair.0 - pair.1)
                    precondition(error < 0.025, "Web golden at \(frame.time) field \(i): \(pair)")
                }
            }
        }
        let tower = LayerWorldFrame(minimum: [0, -25, 0], maximum: [0, 2500, 0], level: "indie_dg007")
        for y: Float in [-25, 0, 299.9, 300, 300.1, 1220, 2139.9, 2140, 2500] {
            precondition(abs(tower.gameY(tower.worldY(y)) - y) < 5e-4)
        }
        precondition(abs(tower.worldY(2140) - tower.worldY(300) - 160) < 1e-4)
        precondition(abs(tower.offsetWorldY(tower.worldY(299), metres: 2) - tower.worldY(301)) < 1e-4)

        let tracker = LayerTrackerCamera(world: world, direction: [0, 0, 1], span: 30)
        tracker.setView(view)
        var pose = LayerTrackerPose(eye: [0, 20, 45], target: .zero, zoom: 1)
        func packet(_ seq: UInt64, at: Double, y: Float) {
            precondition(tracker.setSample(TrackerSample(level: "fixture", position: [0, y, 0], sequence: seq, receivedAtMs: at)))
        }
        packet(1, at: 0, y: 0)
        tracker.setSupport(sequence: 1, clearance: 0, now: 0)
        packet(2, at: 830, y: 4)
        tracker.setSupport(sequence: 2, clearance: 4, now: 830)
        precondition(tracker.flight == .airborne)
        pose = tracker.update(now: 1000, frame: layout, current: pose, canWrite: true).pose!
        tracker.hold()
        precondition(tracker.update(now: 1010, frame: layout, current: pose, canWrite: true).pose == nil)
        tracker.beginManual(.pan, pose: pose)
        tracker.release(settle: true, pose: pose)
        tracker.finishInput(pose: pose)
        precondition(tracker.update(now: 1020, frame: layout, current: pose, canWrite: true).pose == nil)
        packet(3, at: 1800, y: 4.25)
        tracker.setSupport(sequence: 3, clearance: 0.2, now: 1800)
        precondition(tracker.flight == .airborne)
        _ = tracker.update(now: 2400, frame: layout, current: pose, canWrite: true)
        precondition(tracker.flight != .airborne)
        packet(4, at: 2600, y: 8)
        tracker.setSupport(sequence: 4, clearance: 4, now: 2600)
        precondition(tracker.flight == .airborne)
        _ = tracker.update(now: 6600, frame: layout, current: pose, canWrite: true)
        precondition(tracker.flight != .airborne)
        let reduced = LayerTrackerFrame(width: 400, height: 800, left: 20, bottom: 80, frameHeight: 120,
                                        minZoom: 0.3, maxZoom: 16, reducedMotion: true, near: 0.1, far: 6000)
        tracker.setView(LayerTrackerViewState(mode: .detached, binding: binding))
        packet(5, at: 6700, y: 10)
        let still = tracker.update(now: 6700, frame: reduced, current: pose, canWrite: true)
        precondition(still.pose == nil && still.cursor?.position.y == 16 && !still.animating)
        precondition(!tracker.setSample(TrackerSample(level: "fixture", position: .zero, sequence: 4, receivedAtMs: 6600)))
        let replacement = LocatorBinding(sessionID: binding.sessionID, uid: binding.uid, role: "different-role",
                                         server: binding.server, endpoint: binding.endpoint)
        tracker.setView(LayerTrackerViewState(mode: .tracking, follow: true, binding: replacement))
        precondition(tracker.sample == nil)
        let independent = world.translation(from: tower, sourceLevel: "map01_lv001", destinationLevel: "indie_dg007",
                                            portal: nil, fallback: [12, 3, -2])
        precondition(independent == [12, 3, -2])
        print("Web tracker goldens match Swift at 30, 60, 120 Hz and irregular clocks. Tower, flight, gesture interruption and Reduce Motion checks passed.")
    }

    static func verifyTerrain() throws {
        let floor = LayerTerrainTriangle(a: [-10, 0, -10], b: [0, 0, 10], c: [10, 0, -10])
        let underside = LayerTerrainTriangle(a: floor.a + [0, 2, 0], b: floor.c + [0, 2, 0], c: floor.b + [0, 2, 0])
        let rim = LayerTerrainTriangle(a: floor.a + [0, 3, 0], b: floor.b + [0, 3, 0], c: floor.c + [0, 3, 0], rim: true)
        let steep = LayerTerrainTriangle(a: [-1, 0, -1], b: [0, 20, 0.001], c: [1, 0, -1])
        precondition(floor.supportsPlayer && !rim.supportsPlayer && !underside.supportsPlayer && !steep.supportsPlayer)
        let tree = try LayerTerrainBVH([floor, underside, rim])
        let landmark = try LayerTerrainBVH([floor])
        let meshes = [LayerTerrainMesh(tree: tree, batch: 0, landmark: false), LayerTerrainMesh(tree: landmark, batch: 1, landmark: true)]
        let budget = LayerTerrainBudget()
        let query = LayerTerrainQuery()
        var time = 0.0
        func cast(_ kind: LayerTerrainQuery.Kind, clip: SIMD2<Float>? = nil, translated: Bool = false) -> Float? {
            var model = matrix_identity_float4x4
            model.columns.3.y = translated ? -4 : 0
            query.start(LayerTerrainRay(origin: [0, 5, 0], direction: [0, -1, 0]), kind: kind,
                        visibility: [LayerTerrainVisibility(eligible: true, clip: clip),
                                     LayerTerrainVisibility(eligible: translated, inverse: model)])
            for _ in 0..<100 {
                time += 1000
                budget.begin(time)
                switch query.advance(meshes, budget: budget) {
                case .pending: continue
                case .hit(let d): return d
                case .miss: return nil
                }
            }
            preconditionFailure("Unexpected traversal deferral")
        }
        precondition(cast(.support) == 5)
        precondition(cast(.decoration) == 2)
        precondition(cast(.support, clip: [0.5, 2.5]) == nil)
        precondition(cast(.sight, translated: true) == 1)

        let dense = try LayerTerrainBVH(Array(repeating: floor, count: 4096))
        let batch = [LayerTerrainMesh(tree: dense, batch: 0, landmark: false)]
        query.start(LayerTerrainRay(origin: [0, 5, 0], direction: [0, -1, 0]), kind: .support,
                    visibility: [LayerTerrainVisibility(eligible: true)])
        budget.begin(time + 1000)
        guard case .pending = query.advance(batch, budget: budget) else { preconditionFailure("Dense mesh did not suspend") }
        for i in 2...15 {
            budget.begin(time + Double(i) * 1000)
            if case .hit(let distance) = query.advance(batch, budget: budget) {
                precondition(distance == 5)
                print("BVH support, clipping, rim exclusion, transformed sight and inner-mesh suspension checks passed.")
                return
            }
        }
        preconditionFailure("Dense mesh did not resume")
    }
}

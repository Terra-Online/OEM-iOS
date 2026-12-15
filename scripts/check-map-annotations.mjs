// Compile the production renderer and exercise its camera and cluster contracts without UI automation.
import { readFile, mkdtemp, writeFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const map = name => path.join(root, 'OEMiOS/Map', name + '.swift');
const [surface, overlays, annotations] = await Promise.all([
  readFile(map('MapSurface'), 'utf8'),
  readFile(map('MapOverlayGeometry'), 'utf8'),
  readFile(map('MapAnnotations'), 'utf8'),
]);
// Expiration is scheduled by a display link in the app. Keep it independent of
// the live grid even when the harness has no window.
const tick = annotations.slice(annotations.indexOf('private func tick()'), annotations.indexOf('private func render()'));
assert.match(tick, /retiring\.removeAll/);
assert.match(tick, /transitions\.removeAll/);
assert.doesNotMatch(tick, /spatialIndex|MarkerSpatialIndex|markers\.items|replaceMarkers/);
const directory = await mkdtemp(path.join(tmpdir(), 'oem-map-annotations-'));
try {
  const file = path.join(directory, 'Check.swift');
  const executable = path.join(directory, 'check');
  await writeFile(file, `import Metal
import SwiftUI
import UIKit

enum OEMResources {
    static func image(_ path: String) -> UIImage? {
        let transparent = path.hasSuffix("/transparent.webp")
        guard transparent || path.hasSuffix("/test.webp") || path.contains("/capacity-") else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 32, height: 32), format: format).image { ctx in
            if transparent { ctx.cgContext.clip(to: CGRect(x: 5, y: 3, width: 22, height: 23)) }
            ctx.cgContext.setFillColor(UIColor.red.cgColor)
            ctx.cgContext.fill(CGRect(x: 0, y: 0, width: 32, height: 16))
            ctx.cgContext.setFillColor(UIColor.blue.cgColor)
            ctx.cgContext.fill(CGRect(x: 0, y: 16, width: 32, height: 16))
        }
    }
}
enum OEMPalette { static let accent = Color(red: 1, green: 1, blue: 0); static let charcoal = Color.black }
enum OEMType {
    static func countFont(_ size: CGFloat) -> UIFont { .systemFont(ofSize: size) }
    static func text(_ value: String, size: CGFloat, emphasis: Bool, locale: String) -> AttributedString {
        AttributedString(value)
    }
    static func mapSiteText(_ value: String, size: CGFloat, locale: String) -> AttributedString {
        AttributedString(value)
    }
}
enum Catalog {
    struct Point: Sendable {
        let id: String
        let x: Double
        let y: Double
        var type = "collectible"
    }
}
${overlays.slice(overlays.indexOf('struct MapPlaceLabel:'), overlays.indexOf('struct MapOverlayGeometry:'))}
${surface.slice(surface.indexOf('private struct MarkerGroup: Sendable {'))}

private func reference(_ points: [Catalog.Point], scale: Double) -> [[String]] {
    var groups: [(x: Double, y: Double, points: [Catalog.Point])] = []
    var cells: [String: [Int]] = [:]
    func cell(_ c: Double) -> Int { Int(floor(c * scale / 60)) }
    func key(_ x: Double, _ y: Double) -> String { "\\(cell(x)):\\(cell(y))" }
    for point in points {
        let cx = cell(point.x), cy = cell(point.y)
        var nearest: Int?, distance = 3_600.0
        for x in (cx - 1)...(cx + 1) {
            for y in (cy - 1)...(cy + 1) {
                for i in cells["\\(x):\\(y)"] ?? [] {
                    let g = groups[i]
                    let squared = (pow(point.x - g.x, 2) + pow(point.y - g.y, 2)) * scale * scale
                    if squared < distance { distance = squared; nearest = i }
                }
            }
        }
        if let i = nearest {
            let oldKey = key(groups[i].x, groups[i].y)
            groups[i].points.append(point)
            let members = groups[i].points
            groups[i].x = members.reduce(0) { $0 + $1.x } / Double(members.count)
            groups[i].y = members.reduce(0) { $0 + $1.y } / Double(members.count)
            let newKey = key(groups[i].x, groups[i].y)
            if oldKey != newKey {
                cells[oldKey]?.removeAll(where: { $0 == i })
                cells[newKey, default: []].append(i)
            }
        } else {
            cells[key(point.x, point.y), default: []].append(groups.count)
            groups.append((point.x, point.y, [point]))
        }
    }
    return groups.map { $0.points.map(\\.id) }
}

@main struct Check {
    @MainActor private static func waitForAtlas(_ atlas: MarkerAtlas, slots: [UInt32], timeout: TimeInterval = 8) {
        let deadline = Date().addingTimeInterval(timeout)
        while slots.contains(where: { atlas.slot($0).info.w == 0 }) && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        precondition(slots.allSatisfy { atlas.slot($0).info.w > 0 })
    }

    @MainActor private static func checkLabelRequests() {
        let atlas = MarkerAtlas(device: nil, queue: nil, changed: {})
        defer { atlas.dispose() }
        func label(_ title: String) -> UInt32 {
            atlas.register(.label(MapLabelArtwork(title: title, language: "en", rightToLeft: false,
                                                   dark: false, isSub: true)))
        }
        let old = label("Previous viewport"), current = label("Current viewport")
        atlas.requestLabel(old)
        atlas.flush()
        atlas.beginLabelRequests()
        atlas.flush()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        atlas.requestLabel(current)
        atlas.flush()
        waitForAtlas(atlas, slots: [current])
        precondition(atlas.slot(old).info.w == 0, "An unseen label must wait for a new request")
        atlas.requestLabel(old)
        atlas.flush()
        waitForAtlas(atlas, slots: [old])

        let artwork = MapLabelArtwork(title: "Current viewport", language: "en", rightToLeft: false,
                                      dark: false, isSub: true)
        precondition(artwork.cachedBitmap != nil)
        var uploads = 0
        let revisit = MarkerAtlas(device: nil, queue: nil, changed: { uploads += 1 })
        defer { revisit.dispose() }
        let first = revisit.register(.label(artwork))
        let second = revisit.register(.label(MapLabelArtwork(title: "Previous viewport", language: "en",
                                                              rightToLeft: false, dark: false, isSub: true)))
        revisit.requestLabel(first)
        revisit.requestLabel(second)
        revisit.flush()
        waitForAtlas(revisit, slots: [first, second])
        precondition(uploads == 1, "Cached labels should share one upload on region reentry")
        MapLabelArtwork.discardBitmaps()
        precondition(artwork.cachedBitmap == nil && revisit.slot(first).info.w == 1)
    }

    @MainActor private static func checkGPU(device: MTLDevice) throws {
        let renderer = try MarkerRenderer(device: device)
        let atlas = MarkerAtlas(device: device, queue: renderer.queue, changed: {})
        let image = atlas.register(.image("test", sub: false, contain: false))
        let player = atlas.register(.player)
        let tier = atlas.register(.tier(6))
        precondition(image == atlas.register(.image("test", sub: false, contain: false)))
        atlas.flush()
        let deadline = Date().addingTimeInterval(8)
        while (!renderer.isReady || atlas.slot(tier).info.w == 0) && Date() < deadline {
            if let error = renderer.compilationError { throw error }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        precondition(renderer.isReady && atlas.slot(tier).info.w == 1, "Pipelines and atlas slots must be ready")
        let markerBounds = CGRect(x: -32, y: -50, width: 64, height: 69)
        let instances = [
            MarkerInstance(point: CGPoint(x: 32, y: 48), bounds: markerBounds, opacity: 1,
                artwork: SIMD4(image, 0, 0, 0), parts: SIMD4(0, 0, 0, 1)),
            MarkerInstance(point: CGPoint(x: 96, y: 48), bounds: markerBounds, opacity: 0.3,
                artwork: SIMD4(image, 0, 0, 0), parts: SIMD4(0, 0, 0, 1)),
            MarkerInstance(point: CGPoint(x: 32, y: 32), bounds: CGRect(x: -20, y: -20, width: 40, height: 40),
                opacity: 1, artwork: SIMD4(player, 0, 0, 0)),
        ]
        let storage = instances.withUnsafeBufferPointer {
            device.makeBuffer(bytes: $0.baseAddress!, length: $0.count * MemoryLayout<MarkerInstance>.stride)!
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: 128, height: 64, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .renderTarget
        let output = device.makeTexture(descriptor: descriptor)!
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = output
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        let command = renderer.queue.makeCommandBuffer()!
        let encoder = command.makeRenderCommandEncoder(descriptor: pass)!
        renderer.encode(encoder, size: CGSize(width: 128, height: 64), atlas: atlas, instances: storage, count: instances.count)
        encoder.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        precondition(command.status == .completed)
        func pixel(_ x: Int, _ y: Int) -> SIMD4<UInt8> {
            var bytes = SIMD4<UInt8>.zero
            output.getBytes(&bytes, bytesPerRow: 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
            return bytes
        }
        precondition(pixel(32, 19) == SIMD4(0, 0, 255, 255), "Image top row and normal anchor")
        precondition(pixel(32, 45) == SIMD4(255, 0, 0, 255), "Image bottom row")
        precondition(pixel(32, 32) == SIMD4(0, 255, 255, 255), "Player must composite after the marker")
        let dimmed = pixel(96, 19)
        precondition(dimmed.x == 0 && dimmed.y == 0 && (76...77).contains(dimmed.z) && dimmed.z == dimmed.w,
                     "Group opacity must be premultiplied")
        precondition(pixel(2, 2) == .zero)
        checkPipelines(renderer: renderer, atlas: atlas, tier: tier, player: player)
        atlas.dispose()
        checkAtlasCapacity(renderer)
    }

    @MainActor private static func checkAtlasCapacity(_ renderer: MarkerRenderer) {
        let atlas = MarkerAtlas(device: renderer.device, queue: renderer.queue, changed: {})
        let capacity = MarkerAtlas.compositeCapacity
        precondition(capacity >= 450, "Composite capacity must cover every region")
        let originals = (0..<592).map { atlas.register(.image("capacity-\\($0)", sub: false, contain: false)) }
        let packed = (0..<capacity).map { atlas.register(.staticMarker(image: "capacity-\\($0)")) }
        let overflow = atlas.register(.staticMarker(image: "capacity-overflow"))
        let base = atlas.register(.image("capacity-overflow", sub: false, contain: false))
        precondition(packed.allSatisfy { $0 != 0 } && overflow == 0)
        atlas.flush()
        waitForAtlas(atlas, slots: originals + packed + [base], timeout: 20)
        precondition(atlas.slot(overflow).info.w == 0 && atlas.slot(base).info.w == 1,
                     "A rejected composite must leave original artwork available")
        atlas.dispose()
        print("Atlas capacity: 592 original images and \\(capacity) composites uploaded, with original artwork for overflow")
    }

    @MainActor private static func checkPipelines(renderer: MarkerRenderer, atlas: MarkerAtlas, tier: UInt32, player: UInt32) {
        let icon = atlas.register(.image("transparent", sub: false, contain: false))
        let noFrameIcon = atlas.register(.image("transparent", sub: false, contain: true))
        let frame = atlas.register(.frame), border = atlas.register(.border), pointer = atlas.register(.pointer)
        let countBadge = atlas.register(.count(123, noFrame: true))
        let plain = atlas.register(.staticMarker(image: "transparent"))
        let completed = atlas.register(.completedMarker(image: "transparent", offLayer: true))
        let required = [icon, noFrameIcon, frame, border, pointer, countBadge, plain, completed]
        atlas.flush()
        waitForAtlas(atlas, slots: required)
        let size = CGSize(width: 128, height: 96)
        let pixelWidth = Int(size.width * 2), pixelHeight = Int(size.height * 2)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: pixelWidth, height: pixelHeight, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .renderTarget
        let output = renderer.device.makeTexture(descriptor: descriptor)!
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = output
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        let storage = renderer.device.makeBuffer(length: 2_048, options: .storageModeShared)!
        func render(_ append: (MarkerRenderer.Frame) -> Void) -> [UInt8] {
            let instances = MarkerRenderer.Frame(storage: storage)
            append(instances)
            let command = renderer.queue.makeCommandBuffer()!
            let encoder = command.makeRenderCommandEncoder(descriptor: pass)!
            renderer.encode(encoder, size: size, atlas: atlas, frame: instances)
            encoder.endEncoding()
            command.commit()
            command.waitUntilCompleted()
            precondition(command.status == .completed)
            var bytes = [UInt8](repeating: 0, count: pixelWidth * pixelHeight * 4)
            output.getBytes(&bytes, bytesPerRow: pixelWidth * 4, from: MTLRegionMake2D(0, 0, pixelWidth, pixelHeight), mipmapLevel: 0)
            return bytes
        }
        func pixel(_ bytes: [UInt8], _ x: Int, _ y: Int) -> ArraySlice<UInt8> {
            let i = (y * pixelWidth + x) * 4
            return bytes[i..<i + 4]
        }
        func parity(_ a: [UInt8], _ b: [UInt8], label: String, tolerance: Int, allowedOutliers: Int = 0) {
            let differences = zip(a, b).map { abs(Int($0) - Int($1)) }
            let maxError = differences.max()!
            if maxError > tolerance {
                let i = differences.firstIndex(of: maxError)! / 4
                preconditionFailure("\\(label): difference \\(maxError) at (\\(i % pixelWidth),\\(i / pixelWidth)) fast \\(Array(a[i*4..<i*4+4])), rich \\(Array(b[i*4..<i*4+4]))")
            }
            let outliers = differences.filter { $0 > 2 }.count
            precondition(outliers <= allowedOutliers, "Too many channels differed by more than two levels: \\(outliers)")
            print("\\(label): maximum channel delta \\(maxError)/255, \\(outliers) channels above 2/255")
        }
        let pinBounds = MarkerAtlas.pinBounds
        let noFrameBounds = CGRect(x: -25, y: -25, width: 50, height: 50)
        precondition(pinBounds.width == 46 && pinBounds.height == 52)
        precondition(atlas.slot(plain).info.x == Float(pinBounds.width) && atlas.slot(plain).info.y == Float(pinBounds.height))
        precondition(MemoryLayout<FastMarkerInstance>.stride == 64 && MemoryLayout<MarkerInstance>.stride == 128)
        let richBounds = CGRect(x: -32, y: -50, width: 64, height: 69)
        func pin(at point: CGPoint, done: Bool, offLayer: Bool, badge: UInt32) -> (FastMarkerInstance, MarkerInstance) {
            let art = MarkerArtwork(image: "transparent", subIcon: nil, count: 1, tier: 6, noFrame: false,
                                    offLayer: offLayer, completed: done, highlighted: false)
            let pose = MarkerPose(art)
            let info = atlas.slot(badge).info
            let bounds = badge == 0 ? pinBounds : pinBounds.union(
                MarkerBadge.bounds(width: info.x, height: info.y, count: false, noFrame: false).offsetBy(dx: 0, dy: -16))
            let fast = FastMarkerInstance(point: point, bounds: bounds, center: CGPoint(x: 0, y: pinBounds.midY),
                image: done ? completed : plain, badge: badge, opacity: pose.opacity, grayscale: done ? 0 : pose.grayscale)
            let rich = MarkerInstance(point: point, bounds: richBounds, opacity: 1, artwork: SIMD4(icon, 0, 0, badge),
                                     parts: SIMD4(frame, border, pointer, 1), pose: pose)
            return (fast, rich)
        }
        let anchor = CGPoint(x: 64, y: 56)
        let (fast, rich) = pin(at: anchor, done: false, offLayer: false, badge: 0)
        let baked = render { $0.append(fast) }, layered = render { $0.append(rich) }
        var coverage = CGRect.null
        for y in 0..<pixelHeight {
            for x in 0..<pixelWidth where layered[(y * pixelWidth + x) * 4 + 3] > 0 {
                coverage = coverage.union(CGRect(x: CGFloat(x) / 2 - anchor.x, y: CGFloat(y) / 2 - anchor.y,
                                                 width: 0.5, height: 0.5))
            }
        }
        // The 2x footprint of the rich pin must fit comfortably inside the bake.
        precondition(pinBounds.insetBy(dx: 1, dy: 1).contains(coverage),
                     "Pin footprint \\(coverage) must fit inside \\(pinBounds) with a 1 pt margin")
        print("Pin footprint \\(coverage)")
        parity(baked, layered, label: "Baked framed pin", tolerance: 2)
        precondition(pixel(baked, 128, 128).last! > 220, "The pointer extends below the anchor")
        precondition(Array(pixel(baked, 128, 52))[2] > 200, "Image orientation and anchor")
        let (tierFast, tierRich) = pin(at: CGPoint(x: 64.17, y: 56.21), done: false, offLayer: true, badge: tier)
        parity(render { $0.append(tierFast) }, render { $0.append(tierRich) },
               label: "Fractional framed pin, grayscale and tier badge", tolerance: 45, allowedOutliers: 600)
        let (doneFast, doneRich) = pin(at: anchor, done: true, offLayer: true, badge: tier)
        parity(render { $0.append(doneFast) }, render { $0.append(doneRich) },
               label: "Completed framed pin and tier badge", tolerance: 2)

        let art = MarkerArtwork(image: "transparent", subIcon: nil, count: 123, tier: 0, noFrame: true,
                                offLayer: true, completed: true, highlighted: false)
        let pose = MarkerPose(art)
        let info = atlas.slot(countBadge).info
        let bounds = noFrameBounds.union(MarkerBadge.bounds(width: info.x, height: info.y, count: true, noFrame: true))
        precondition(bounds.contains(noFrameBounds) && bounds.height < 59 && bounds.maxX < 32)
        let flatFast = FastMarkerInstance(point: anchor, bounds: bounds, image: noFrameIcon, badge: countBadge,
                                          count: true, noFrame: true, grayscale: pose.grayscale, imageAlpha: pose.imageAlpha)
        let flatRich = MarkerInstance(point: anchor, bounds: CGRect(x: -32, y: -39, width: 64, height: 71),
                                      opacity: 1, artwork: SIMD4(noFrameIcon, 0, 0, countBadge),
                                      parts: SIMD4(0, 0, 0, 2), pose: pose, noFrame: true)
        let flat = render { $0.append(flatFast) }
        parity(flat, render { $0.append(flatRich) }, label: "Completed frameless pin, grayscale and count badge", tolerance: 2)
        let iconPixel = Array(pixel(flat, 128, 116))
        precondition(Int(iconPixel.prefix(3).max()!) - Int(iconPixel.prefix(3).min()!) <= 1 &&
                     (127...128).contains(iconPixel[3]), "Frameless icon grayscale and 50% opacity: \\(iconPixel)")

        let player = FastMarkerInstance(point: anchor, bounds: CGRect(x: -20, y: -20, width: 40, height: 40), image: player)
        let ordered = render {
            $0.append(fast)
            $0.append(doneRich)
            $0.append(flatFast)
            $0.append(player)
            precondition($0.runs.map(\\.fast) == [true, false, true] && $0.runs.map(\\.count) == [1, 1, 2])
        }
        let reordered = render { $0.append(fast); $0.append(flatFast); $0.append(doneRich); $0.append(player) }
        precondition(ordered != reordered, "Interleaving must preserve compositing order")
        precondition(Array(pixel(ordered, 128, 112)) == [0, 255, 255, 255], "Player must draw last")
    }

    private static func snapshots() -> (MarkerSnapshot, MarkerSnapshot) {
        precondition(!Thread.isMainThread)
        let art = MarkerArtwork(image: "test", subIcon: nil, count: 1, tier: 0, noFrame: false,
                                offLayer: false, completed: false, highlighted: false)
        let anchors: [MarkerItem.Anchor] = [(140.0, 200.0), (220, 200), (10_000, 200), (10_100, 200)]
            .enumerated().map { i, xy in
                let id = String(i)
                let p = Catalog.Point(id: id, x: xy.0, y: xy.1)
                return .init(id: "marker:" + id, point: CGPoint(x: p.x, y: p.y), payload: .point(p))
            }
        let clusters: [MarkerItem.Anchor] = [
            .init(id: "cluster:near", point: CGPoint(x: 180, y: 200), payload: .cluster(["0", "1"])),
            .init(id: "cluster:far", point: CGPoint(x: 10_050, y: 200), payload: .cluster(["2", "3"])),
        ]
        return (
            MarkerSnapshot(revision: 1, region: "test", zoom: 0, animated: false,
                           items: clusters.map { MarkerItem(anchor: $0, artwork: art, title: nil) },
                           layout: .init(clusters)),
            MarkerSnapshot(revision: 2, region: "test", zoom: 0, animated: true,
                           items: anchors.map { MarkerItem(anchor: $0, artwork: art, title: nil) },
                           layout: .init(anchors))
        )
    }

    @MainActor private static func checkSnapshots() async {
        let (clustered, expanded) = await Task.detached { snapshots() }.value
        precondition(clustered.layout.memberToIndex["1"] == 0 && clustered.layout.memberToIndex["3"] == 1)
        precondition(expanded.layout.idToIndex["marker:1"] == 1 && expanded.layout.memberToIndex["3"] == 3)
        let near = MapCamera(size: CGSize(width: 402, height: 874), origin: .zero, factor: 1)
        let far = MapCamera(size: near.size, origin: CGPoint(x: -9_900, y: 0), factor: 1)
        let presentation = MapPresentation(camera: near, region: "test")
        let plane = MapAnnotations.Plane()
        plane.update(labels: [], markers: clustered, player: nil, region: "test", zoom: 0,
                     presentation: presentation) { _ in }
        precondition(plane.marker(at: CGPoint(x: 180, y: 190)) == "cluster:near",
                     "The snapshot must be hittable before its entries are materialized")
        plane.update(labels: [], markers: expanded, player: nil, region: "test", zoom: 0,
                     presentation: presentation) { _ in }
        precondition(plane.marker(at: CGPoint(x: 180, y: 190)) == "marker:1",
                     "Tap expansion should make entering markers hittable at their moving anchors")
        plane.update(labels: [], markers: expanded, player: MapAnnotation(id: "player", point: .zero, content: .player),
                     region: "test", zoom: 0, presentation: presentation) { _ in }
        precondition(plane.marker(at: CGPoint(x: 180, y: 190)) == "marker:1",
                     "An overlay-only update must preserve the live transition")
        presentation.present(far, region: "test")
        precondition(plane.marker(at: CGPoint(x: 150, y: 190)) == nil &&
                     plane.marker(at: CGPoint(x: 100, y: 190)) == "marker:2",
                     "Markers outside the transition area should be immediately hittable at their destination")
        try? await Task.sleep(for: .milliseconds(350))
        presentation.present(near, region: "test")
        precondition(plane.marker(at: CGPoint(x: 180, y: 190)) == nil &&
                     plane.marker(at: CGPoint(x: 140, y: 190)) == "marker:0")
        func activeAtlas() -> MarkerAtlas? {
            Mirror(reflecting: plane).children.first { $0.label == "atlas" }?.value as? MarkerAtlas
        }
        let atlas = activeAtlas()
        precondition(atlas != nil)
        plane.update(labels: [], markers: expanded, player: nil, region: "test", zoom: 0,
                     presentation: presentation, activeTier: -1) { _ in }
        let live = Mirror(reflecting: plane).children.first { $0.label == "markers" }?.value as? MarkerSnapshot
        precondition(live?.layout === expanded.layout && live?.revision == expanded.revision)
        precondition(activeAtlas() === atlas, "A floor change must retain its marker layout and atlas")
        presentation.present(near, region: "other")
        plane.update(labels: [], markers: expanded, player: nil, region: "other", zoom: 0,
                     presentation: presentation) { _ in }
        precondition(plane.marker(at: CGPoint(x: 140, y: 190)) == nil, "Old-region snapshots must be suppressed")
        presentation.present(near, region: "test")
        plane.update(labels: [], markers: expanded, player: nil, region: "test", zoom: 0,
                     presentation: presentation) { _ in }
        precondition(activeAtlas() === atlas, "The atlas must survive a region round trip")
        plane.dispose()
    }

    @MainActor static func main() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else { preconditionFailure("Metal device required for pixel checks") }
        checkLabelRequests()
        try checkGPU(device: device)

        let expected: [(Int, UInt32, UInt32)] = [
            (1, 0xfdff95, 0), (2, 0xffe524, 0), (3, 0xff8b38, 0), (4, 0xec7740, 0),
            (5, 0xd96248, 0), (6, 0xbd1d20, 0xf8f8f8), (-1, 0x3262c9, 0xf8f8f8),
            (-2, 0x1d48bd, 0xf8f8f8), (-3, 0x3427bc, 0xf8f8f8), (-4, 0x431dbe, 0xf8f8f8)
        ]
        for (tier, background, text) in expected {
            let colors = MarkerBadge.colors(tier)
            precondition(colors.background == background && colors.text == text)
        }

        let world = [CGPoint(x: -130, y: 40), CGPoint(x: 180, y: 180), CGPoint(x: 10, y: 20),
                     CGPoint(x: 5, y: 130), CGPoint(x: -129, y: 41)]
            + (0..<7_000).map { CGPoint(x: 1_024 + $0 * 131, y: 1_024 + $0 * 131) }
        let index = MarkerSpatialIndex(points: world)
        var visited: [Int] = []
        let visible = CGRect(x: -170, y: 0, width: 500, height: 250)
        index.visit(in: visible) { visited.append($0) }
        precondition(visited == [0, 1, 2, 3, 4], "Only intersecting cells should be visited in draw order")
        precondition(index.last(in: visible) { $0 != 4 } == 3)
        precondition(index.last(in: visible) { _ in false } == nil)
        precondition(markerCellKey(-1, 0) != markerCellKey(0, -1))

        let dense: [CGPoint] = (0..<8_033).map { i in
            let x = ((i * 271) % 49 - 24) * 128 + i % 128
            let y = ((i * 541) % 37 - 18) * 128 + i % 64
            return CGPoint(x: x, y: y)
        }
        let denseIndex = MarkerSpatialIndex(points: dense)
        for rect in [CGRect(x: -5_000, y: -5_000, width: 10_000, height: 10_000),
                     CGRect(x: -2_500, y: -2_100, width: 5_000, height: 4_000),
                     CGRect(x: -255, y: -129, width: 512, height: 256), .zero,
                     CGRect(x: 20_000, y: 20_000, width: 500, height: 500)] {
            func cell(_ x: CGFloat) -> CGFloat { floor(x / 128) }
            let expected = dense.indices.filter { i in
                let p = dense[i]
                return (cell(rect.minX)...cell(rect.maxX)).contains(cell(p.x))
                    && (cell(rect.minY)...cell(rect.maxY)).contains(cell(p.y))
            }
            var actual: [Int] = []
            denseIndex.visit(in: rect) { actual.append($0) }
            let last = denseIndex.last(in: rect) { $0 % 2 == 0 }
            precondition(actual == expected && last == expected.last(where: { $0 % 2 == 0 }),
                         "Queries must preserve inclusive grid culling and exact draw order")
        }

        let points: [Catalog.Point] = (0..<2_000).map { i in
            let x = (i * 271) % 1_701 - 850
            let y = (i * 541) % 1_301 - 650
            return Catalog.Point(id: String(i), x: Double(x), y: Double(y))
        }
        for scale in [0.5, 1.0, 2.0, 4.0] {
            let groups = MarkerGroup.cluster(points, scale: scale)
            precondition(groups.map { $0.points.map(\\.id) } == reference(points, scale: scale), "Cluster parity")
            let collected = Set(["1", "4", "7"])
            let ordered = MarkerGroup.ordered(groups, collected: collected, collectible: ["collectible"])
            func band(_ group: MarkerGroup) -> Int {
                group.points.count > 1 ? 2 : collected.contains(group.points[0].id) ? 0 : 1
            }
            for (a, b) in zip(ordered, ordered.dropFirst()) {
                precondition(band(a) <= band(b))
                if band(a) == 2 { precondition(a.y <= b.y) }
            }
        }

        let legacy = Catalog.Point(id: "legacy", x: 0, y: 0, type: "non-collectible")
        let active = MarkerGroup(points: [legacy], x: 0, y: 0)
        let completed = MarkerGroup(points: [points[0]], x: points[0].x, y: points[0].y)
        let ordered = MarkerGroup.ordered([active, completed], collected: [legacy.id, points[0].id],
                                          collectible: ["collectible"])
        precondition(ordered.map { $0.points[0].id } == [points[0].id, legacy.id],
                     "Legacy non-collectible progress must sort with active markers")

        let initial = MapCamera(size: CGSize(width: 402, height: 874), origin: .zero, factor: 1)
        let presentation = MapPresentation(camera: initial, region: "test")
        var plane: MapAnnotations.Plane? = MapAnnotations.Plane()
        weak let reference = plane
        plane!.frame = CGRect(origin: .zero, size: initial.size)
        let point = CGPoint(x: 100, y: 200)
        func marker(_ id: String, noFrame: Bool) -> MapAnnotation {
            MapAnnotation(id: id, point: point, content: .marker(MarkerArtwork(image: "test", subIcon: nil,
                count: 1, tier: 6, noFrame: noFrame, offLayer: false, completed: false, highlighted: false)))
        }
        let label = MapAnnotation(id: "label", point: point, content: .label(MapLabelArtwork(title: "Test", language: "en",
            rightToLeft: false, dark: false, isSub: true)))
        plane!.update(items: [marker("normal", noFrame: false), marker("front", noFrame: true), label],
                      region: "test", zoom: 0, presentation: presentation, animated: false)
        for sample in 0..<120 {
            let camera = MapCamera(size: initial.size, origin: CGPoint(x: Double(sample) / 4, y: -Double(sample) / 8),
                                   factor: 1 + Double(sample) * 0.002)
            presentation.present(camera, region: "test")
            let expected = camera.project(point)
            precondition(plane!.marker(at: CGPoint(x: expected.x, y: expected.y - 29)) == "front")
            precondition(plane!.marker(at: CGPoint(x: expected.x, y: expected.y - 31)) == "normal")
            precondition(plane!.marker(at: CGPoint(x: expected.x + 24, y: expected.y + 24)) == "front")
            precondition(plane!.marker(at: CGPoint(x: expected.x + 26, y: expected.y)) == nil)
        }
        presentation.present(initial, region: "other")
        precondition(plane!.marker(at: CGPoint(x: 100, y: 190)) == nil, "Departed annotations must stop taking taps")
        presentation.present(initial, region: "test")
        plane!.dispose()
        presentation.present(initial, region: "other")
        precondition(plane!.marker(at: CGPoint(x: 100, y: 190)) == nil)
        plane = nil
        precondition(reference == nil, "The annotation view must release with atlas work pending")
        await checkSnapshots()
        print("Map annotations passed: Metal pixel output, spatial culling, reverse draw-order hits, tier colors, cluster parity, off-main snapshots, viewport transitions, overlay reuse, expiration and disposal")
    }
}
`);
  const sdk = execFileSync('xcrun', ['--sdk', 'macosx', '--show-sdk-path'], { encoding: 'utf8' }).trim();
  const architecture = execFileSync('uname', ['-m'], { encoding: 'utf8' }).trim();
  const air = path.join(directory, 'MarkerRenderer.air');
  execFileSync('xcrun', ['--sdk', 'macosx', 'metal', '-c', path.join(root, 'OEMiOS/Map/MarkerRenderer.metal'),
    '-o', air], { stdio: 'inherit' });
  execFileSync('xcrun', ['--sdk', 'macosx', 'metallib', air, '-o', path.join(directory, 'default.metallib')],
    { stdio: 'inherit' });
  execFileSync('xcrun', ['swiftc', '-parse-as-library', '-target', `${architecture}-apple-ios17.0-macabi`, '-sdk', sdk,
    '-F', path.join(sdk, 'System/iOSSupport/System/Library/Frameworks'),
    '-Xlinker', '-rpath', '-Xlinker', '/System/iOSSupport/System/Library/Frameworks',
    ...['MapPresentation', 'MapAnnotations', 'MarkerAtlas', 'MarkerRenderer', 'MarkerMotion', 'MarkerSpatialIndex'].map(map),
    path.join(root, 'OEMiOS/Shared/MetalShaders.swift'), file, '-o', executable], { stdio: 'inherit' });
  execFileSync(executable, [], { stdio: 'inherit' });
} finally {
  await rm(directory, { recursive: true, force: true });
}

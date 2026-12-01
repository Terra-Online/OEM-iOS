// Run the production tile preparation on real WebPs without simulator UI.
import assert from 'node:assert/strict';
import { readFile, mkdtemp, writeFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { execFileSync } from 'node:child_process';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const source = await readFile(path.join(root, 'OEMiOS/Map/MapSurface.swift'), 'utf8');
const start = source.indexOf('private enum TileImages {');
const end = source.indexOf('private struct MapBackground:', start);
assert.ok(start >= 0 && end > start, 'Tile image preparation source boundary changed');
const presentation = await readFile(path.join(root, 'OEMiOS/Map/MapPresentation.swift'), 'utf8');
const tiles = source.slice(source.indexOf('private struct MapTiles:'), source.indexOf('private struct TilePlane:'));
assert.match(tiles, /if let previous = imagery\.previous \{[\s\S]+?\.blendMode\(\.plusLighter\)[\s\S]+?\.compositingGroup\(\)[\s\S]+?else if let current = imagery\.current \{\s*layer\(current\)/,
  'Steady-state tiles must present their plane without an isolated crossfade');
const planeStart = source.indexOf('private struct TilePlane:');
const planeEnd = source.indexOf('private struct TileRequest:', planeStart);
const tileStart = source.indexOf('    struct Tile: Identifiable, Hashable {', planeEnd);
const tileEnd = source.indexOf('    struct Grid:', tileStart);
assert.ok(presentation.includes('struct MapCamera:') && planeStart >= 0 && planeEnd > planeStart
  && tileStart >= 0 && tileEnd > tileStart, 'Native tile plane source boundary changed');
const directory = await mkdtemp(path.join(tmpdir(), 'oem-tile-images-'));
try {
  const file = path.join(directory, 'Check.swift');
  const executable = path.join(directory, 'check');
  await writeFile(file, `import UIKit
import SwiftUI
import Accelerate
import Darwin

enum OEMResources {
    static let hasLimitedMemory = ProcessInfo.processInfo.physicalMemory <= 4 * 1024 * 1024 * 1024
    static let cache = NSCache<NSString, UIImage>()
    static func uncachedImage(_ path: String) -> UIImage? { UIImage(contentsOfFile: path) }
}
${presentation}
private struct TileRequest { ${source.slice(tileStart, tileEnd)} }
${source.slice(planeStart, planeEnd)}
${source.slice(start, end)}

func reference(_ image: UIImage, dim: Bool = false) -> UIImage {
    let format = UIGraphicsImageRendererFormat()
    format.scale = image.scale; format.opaque = false; format.preferredRange = .standard
    return UIGraphicsImageRenderer(size: image.size, format: format).image { context in
        let bounds = CGRect(origin: .zero, size: image.size)
        if dim { context.cgContext.beginTransparencyLayer(auxiliaryInfo: nil) }
        image.draw(in: bounds)
        if dim {
            context.cgContext.setBlendMode(.sourceAtop)
            context.cgContext.setFillColor(UIColor.black.withAlphaComponent(0.5).cgColor)
            context.cgContext.fill(bounds)
            context.cgContext.endTransparencyLayer()
        }
    }
}
func pixels(_ image: UIImage) -> [UInt8] {
    let space = CGColorSpaceCreateDeviceRGB()
    var format = vImage_CGImageFormat(bitsPerComponent: 8, bitsPerPixel: 32,
        colorSpace: Unmanaged.passUnretained(space),
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
        version: 0, decode: nil, renderingIntent: .defaultIntent)
    var buffer = vImage_Buffer()
    precondition(vImageBuffer_InitWithCGImage(&buffer, &format, nil, image.cgImage!, vImage_Flags(kvImageNoFlags)) == kvImageNoError)
    defer { free(buffer.data) }
    var result: [UInt8] = []
    for y in 0..<Int(buffer.height) {
        let row = buffer.data.advanced(by: y * buffer.rowBytes).assumingMemoryBound(to: UInt8.self)
        result.append(contentsOf: UnsafeBufferPointer(start: row, count: Int(buffer.width) * 4))
    }
    return result
}
func check(_ original: UIImage, key: String) {
    let prepared = DispatchQueue.global(qos: .userInitiated).sync { TileImages.prepare(original, path: key) }
    precondition(prepared.cgImage != nil && prepared.cgImage!.utType == nil,
                 "Tiles must own bitmap pixels rather than an encoded WebP image provider")
    precondition(prepared.imageOrientation == .up && prepared.scale == original.scale && prepared.size == original.size)
    precondition(pixels(prepared) == pixels(reference(original)), "Displayed color and alpha must be preserved")
    precondition(TileImages.prepare(original, path: key) === prepared, "Repeated requests must reuse the prepared bitmap")
    precondition(OEMResources.cache.object(forKey: key as NSString) == nil,
                 "Tile preparation must leave the shared resource cache empty")
}
precondition(TileImages.cache.totalCostLimit == (OEMResources.hasLimitedMemory ? 32 : 48) * 1024 * 1024)
for filename in CommandLine.arguments.dropFirst() {
    let original = UIImage(contentsOfFile: filename)!
    precondition(original.cgImage!.utType as String? == "org.webmproject.webp")
    let dimmed = DispatchQueue.global(qos: .userInitiated).sync { TileImages.load(path: filename, dim: true)! }
    precondition(TileImages.load(path: filename, dim: true) === dimmed)
    let maxDifference = zip(pixels(dimmed), pixels(reference(original, dim: true))).map { abs(Int($0) - Int($1)) }.max() ?? 0
    precondition(maxDifference <= 1, "Direct WebP dimming must preserve source-atop color and alpha")
    precondition(TileImages.cache.object(forKey: filename as NSString) == nil, "Dim loading must allocate only its requested variant")
    check(original, key: filename)
    precondition(TileImages.load(path: filename, dim: false) === TileImages.cache.object(forKey: filename as NSString))
}
let format = UIGraphicsImageRendererFormat()
format.scale = 2; format.opaque = false; format.preferredRange = .standard
let original = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 12), format: format).image { context in
    UIColor.red.withAlphaComponent(0.5).setFill(); context.fill(CGRect(x: 0, y: 0, width: 12, height: 6))
    UIColor.blue.withAlphaComponent(0.25).setFill(); context.fill(CGRect(x: 12, y: 6, width: 12, height: 6))
}
for (index, orientation) in [UIImage.Orientation.up, .down, .left, .right, .upMirrored, .downMirrored, .leftMirrored, .rightMirrored].enumerated() {
    check(UIImage(cgImage: original.cgImage!, scale: original.scale, orientation: orientation), key: "orientation-" + String(index))
}
let normal = TileImages.prepare(original, path: "dim-base")
let dimmed = DispatchQueue.global().sync { TileImages.prepare(normal, path: "dim-base", dim: true) }
let normalPixels = pixels(normal), dimPixels = pixels(dimmed)
for offset in stride(from: 0, to: normalPixels.count, by: 4) {
    precondition(normalPixels[offset + 3] == dimPixels[offset + 3], "Dimming must preserve alpha")
    for channel in 0..<3 {
        precondition(abs(Double(dimPixels[offset + channel]) - Double(normalPixels[offset + channel]) * 0.5) <= 1)
    }
}
precondition(OEMResources.cache.object(forKey: "dim-base") == nil, "Neither variant belongs in the shared resource cache")
precondition(TileImages.prepare(normal, path: "dim-base", dim: true) === dimmed)

let camera = MapCamera(size: CGSize(width: 24, height: 24), origin: .zero, factor: 1)
private let base = TileRequest.Tile(x: 0, y: 0, path: "base", side: 24, isBase: true)
private let floorTile = TileRequest.Tile(x: 0, y: 0, path: "floor", side: 24, isBase: false)
private let plane = TilePlane.Plane(frame: CGRect(origin: .zero, size: camera.size))
plane.update(entries: [floorTile, base], images: ["base": dimmed, "floor": normal], camera: camera, displayScale: 2)
let renderedComposite = UIGraphicsImageRenderer(size: camera.size, format: format).image { context in
    plane.layer.render(in: context.cgContext)
}
let referenceComposite = UIGraphicsImageRenderer(size: camera.size, format: format).image { context in
    let bounds = CGRect(origin: .zero, size: camera.size)
    context.cgContext.beginTransparencyLayer(auxiliaryInfo: nil)
    normal.draw(in: bounds)
    context.cgContext.setBlendMode(.sourceAtop)
    context.cgContext.setFillColor(UIColor.black.withAlphaComponent(0.5).cgColor)
    context.cgContext.fill(bounds)
    context.cgContext.endTransparencyLayer()
    normal.draw(in: bounds)
}
let renderedPixels = pixels(renderedComposite), referencePixels = pixels(referenceComposite)
let maxDifference = zip(renderedPixels, referencePixels).map { abs(Int($0) - Int($1)) }.max() ?? 0
precondition(maxDifference <= 1,
             "Native base/floor order and alpha must match source-atop Canvas composition")
func tileLayers() -> [CALayer] { plane.layer.sublayers!.flatMap { $0.sublayers ?? [] } }
let layers = tileLayers()
let contents = layers.map { $0.contents as AnyObject? }
let shifted = MapCamera(size: camera.size, origin: CGPoint(x: 8.25, y: -3.5), factor: 1)
plane.update(entries: [floorTile, base], images: ["base": dimmed, "floor": normal], camera: shifted, displayScale: 2)
precondition(tileLayers().count == layers.count)
for index in layers.indices {
    precondition(tileLayers()[index] === layers[index] && layers[index].contents as AnyObject? === contents[index],
                 "Camera updates must retain layer identity and unchanged contents")
    precondition(layers[index].animationKeys()?.isEmpty != false, "Camera updates may not animate tile edges")
}
precondition(!plane.isUserInteractionEnabled && plane.clipsToBounds)
for factor in [0.72, 1, 1.31, 4, 16] {
    for scale in [1.0, 2, 3] {
        for index in -5...5 {
            let camera = MapCamera(size: CGSize(width: 658, height: 1130), origin: CGPoint(x: -147.25, y: 98.125), factor: factor)
            let left = TileRequest.Tile(x: index, y: index, path: "left", side: 50, isBase: true)
            let right = TileRequest.Tile(x: index + 1, y: index, path: "right", side: 50, isBase: true)
            let below = TileRequest.Tile(x: index, y: index + 1, path: "below", side: 50, isBase: true)
            let xGap = left.frame(camera: camera, displayScale: scale).maxX - right.frame(camera: camera, displayScale: scale).minX
            let yGap = left.frame(camera: camera, displayScale: scale).maxY - below.frame(camera: camera, displayScale: scale).minY
            // CGRect reconstructs max edges from origin+width; thirds may differ
            // at the last binary digit, far below a display pixel.
            precondition(abs(Double(xGap) * scale) < 1e-8, "Horizontal pixel edge mismatch")
            precondition(abs(Double(yGap) * scale) < 1e-8, "Vertical pixel edge mismatch")
        }
    }
}
plane.update(entries: [], images: [:], camera: camera, displayScale: 2)
precondition(tileLayers().isEmpty, "Departed tile contents must be released")
print("Tiles passed: WebP bitmap ownership/color/orientation/cache; native plane alpha/order, retained contents, clipping and shared edges")
`);
  const sdk = execFileSync('xcrun', ['--sdk', 'macosx', '--show-sdk-path'], { encoding: 'utf8' }).trim();
  execFileSync('xcrun', ['swiftc', '-target', 'arm64-apple-ios17.0-macabi', '-sdk', sdk,
    '-F', path.join(sdk, 'System/iOSSupport/System/Library/Frameworks'),
    '-Xlinker', '-rpath', '-Xlinker', '/System/iOSSupport/System/Library/Frameworks', file, '-o', executable], { stdio: 'inherit' });
  execFileSync(executable, ['clips/Valley_4/2/13_6.webp', 'clips/Valley_4/2/11_12_l2.webp',
    'clips/Valley_4/0/0_3.webp', 'clips/Valley_4/0/2_1_b1.webp', 'satellite/Valley_4/0/-1_-3.webp']
    .map(filename => path.join(root, 'OEMiOS/Resources/Assets', filename)), { stdio: 'inherit' });
} finally {
  await rm(directory, { recursive: true, force: true });
}

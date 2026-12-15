// Compare camera admission with independently cropped native image alpha.
import { mkdir, mkdtemp, readFile, writeFile, rm, symlink } from 'node:fs/promises';
import { execFileSync } from 'node:child_process';
import { createRequire } from 'node:module';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import assert from 'node:assert/strict';
const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const assets = path.join(root, 'OEMiOS/Resources/Assets');
const sharp = createRequire(path.resolve(root, '../Atlos/talos/package.json'))('sharp');
const directory = await mkdtemp(path.join(tmpdir(), 'oem-visibility-'));
try {
  await writeFile(path.join(directory, 'Check.swift'), `import Foundation
@main struct Check {
struct Manifest: Decodable { let regions: [String: MapCoverage.Levels] }
@MainActor static func main() async throws {
let assets = URL(fileURLWithPath: CommandLine.arguments[1])
try checkSharedVisibility(assets)
await checkCoverageSelection()
checkCacheBudget()
checkRuns()
checkSeedTies()
var output: [[String: Any]] = []
for source in ["clips", "satellite"] {
let file = source == "clips" ? "tileCoverage.json" : "satelliteCoverage.json"
let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: assets.appendingPathComponent(file)))
for region in ["Wuling", "Valley_4", "Dijiang"] {
guard let levels = manifest.regions[region] else { continue }
let alpha = MapCoverage.Visibility(data: try Data(contentsOf: assets.appendingPathComponent("visibility/" + source + "/" + region + "/base.bin")))!
let coverage = MapCoverage(coverage: levels, suffixes: [""], maxNativeZoom: 3, zoomAllowance: region == "Dijiang" ? 1 : 1.5, preserveBays: region == "Wuling", alpha: alpha)
let e = coverage.extent
let points = [CGPoint(x:e.minX,y:e.midY), CGPoint(x:e.maxX,y:e.midY), CGPoint(x:e.midX,y:e.minY), CGPoint(x:e.midX,y:e.maxY), e.origin, CGPoint(x:e.maxX,y:e.minY), CGPoint(x:e.minX,y:e.maxY), CGPoint(x:e.maxX,y:e.maxY), CGPoint(x:25,y:537.5)]
for factor: CGFloat in [1,4,coverage.maximumScale*4] {
let domain = coverage.domain(viewport:CGSize(width:402,height:874),factor:factor)
for point in points {
let rest = domain.rest(point), result = domain.resolve(rest)
precondition(result.distance < 1e-5, "Rest must be idempotent")
output.append(["source":source,"region":region,"factor":factor,"x":rest.x,"y":rest.y,"visible":result.visibleFraction,"coverage":result.coverageFraction,"fallback":result.fallback])
}
}
if region == "Dijiang" && source == "clips" {
let bad = CGPoint(x:25,y:537.5)
precondition(alpha.fraction(at:bad,size:CGSize(width:402.0/16,height:874.0/16),filled:false)<0.01,"The transparent-edge regression must be exercised")
precondition(coverage.domain(viewport:CGSize(width:402,height:874),factor:16).rest(bad) != bad,"A transparent native tile cannot admit an empty viewport")
}
}
}
let data = try JSONSerialization.data(withJSONObject:output,options:[.sortedKeys]); FileHandle.standardOutput.write(data)
}

@MainActor static func checkCoverageSelection() async {
    MapCoverage.releaseCache()
    MapCoverage.warm(region: "Valley_4", source: "satellite")
    var obsoleteDelivered = false
    let obsolete = MapCoverage.prepare(region: "Wuling", source: "clips", layer: "") { _ in obsoleteDelivered = true }
    obsolete.cancel()
    var selected: MapCoverage?
    let selection = MapCoverage.prepare(region: "Valley_4", source: "satellite", layer: "") { selected = $0 }
    await selection.value
    await obsolete.value
    precondition(selected != nil && !obsoleteDelivered)
    precondition(MapCoverage.cachedCoverage(for: "Wuling/clips/") == nil)
    MapCoverage.trimCache(keepingRegion: "Valley_4", source: "satellite", layer: "")
    precondition(MapCoverage.cachedCoverage(for: "Valley_4/satellite/")?.rects == selected?.rects)
    let inFlight = MapCoverage.prepare(region: "Wuling", source: "clips", layer: "_b1") { _ in }
    MapCoverage.trimCache(keepingRegion: "Valley_4", source: "satellite", layer: "")
    await inFlight.value
    precondition(MapCoverage.cachedCoverage(for: "Wuling/clips/_b1") == nil, "A late build must not undo memory trimming")
    MapCoverage.releaseCache()
}

@MainActor static func checkCacheBudget() {
    MapCoverage.releaseCache()
    let regions = ["Valley_4", "Dijiang", "Weekraid_1", "Wuling"]
    for region in regions { _ = MapCoverage.load(region: region, source: "clips", layer: "") }
    precondition(MapCoverage.cachedBytes <= MapCoverage.cacheBudget)
    for region in regions { precondition(MapCoverage.cachedCoverage(for: region + "/clips/") != nil) }
    let baseCost = MapCoverage.cachedBytes
    _ = MapCoverage.load(region: "Wuling", source: "clips", layer: "_l6")
    precondition(MapCoverage.cachedBytes == baseCost, "An alias must not increase the strong mask budget")
    for (region, source, layer) in [("Valley_4", "satellite", ""), ("Valley_4", "clips", "_b1"),
                                    ("Wuling", "clips", "_b1"), ("Weekraid_1", "clips", "_b1")] {
        _ = MapCoverage.load(region: region, source: source, layer: layer)
        precondition(MapCoverage.cachedBytes <= MapCoverage.cacheBudget)
    }
    if MapCoverage.cacheBudget >= 64 * 1024 * 1024 {
        for region in regions { precondition(MapCoverage.cachedCoverage(for: region + "/clips/") != nil) }
        precondition(MapCoverage.cachedCoverage(for: "Valley_4/satellite/") == nil, "The unused satellite mask should age out")
    }
    MapCoverage.releaseCache()
    precondition(MapCoverage.cachedBytes == 0)
}

@MainActor static func checkSharedVisibility(_ assets: URL) throws {
    let directory = assets.appendingPathComponent("visibility/clips/Wuling")
    let baseData = try Data(contentsOf: directory.appendingPathComponent("base.bin"))
    weak var shared: MapCoverage.Visibility?
    do {
        let initial = MapCoverage.Visibility.shared(data: baseData)!
        shared = initial
        withExtendedLifetime(initial) {
            _ = MapCoverage.load(region: "Wuling", source: "clips", layer: "")
        }
    }
    precondition(shared != nil, "Coverage must retain the shared instance")
    for layer in ["_b3", "_b4", "_l5", "_l6"] {
        let floorData = try Data(contentsOf: directory.appendingPathComponent(layer + ".bin"))
        precondition(floorData == baseData, "The Wuling alias fixture must contain identical bytes")
        _ = MapCoverage.load(region: "Wuling", source: "clips", layer: layer)
        precondition(shared != nil && MapCoverage.Visibility.shared(data: floorData) === shared,
                     "Identical masks must remain shared when coverage replaces earlier floors")
    }
    let active = shared!
    weak var unused: MapCoverage.Visibility?
    let distinctData = try Data(contentsOf: directory.appendingPathComponent("_l1.bin"))
    _ = MapCoverage.load(region: "Wuling", source: "clips", layer: "_l1")
    unused = MapCoverage.Visibility.shared(data: distinctData)
    precondition(unused != nil && unused !== active, "A distinct mask must have its own tables, retained by its coverage")
    MapCoverage.trimCache(keepingRegion: "Wuling", source: "clips", layer: "_l6")
    precondition(unused == nil, "Trimming must release the inactive mask")
    precondition(MapCoverage.Visibility.shared(data: baseData) === active, "Trimming must keep the active mask reusable")
}

// Four equally distant islands exercise stable row and column ordering when
// an empty viewport projects back toward visible imagery at a fractional zoom.
static func checkSeedTies() {
    var data = Data("VIS1".utf8)
    for word: UInt32 in [0, 0, 24, 24, Float(1).bitPattern] {
        var value = word.littleEndian
        withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
    }
    for _ in 0..<2 {
        for y in 0..<24 {
            let alpha: UInt8 = (8..<16).contains(y) ? 0 : 255
            data.append(contentsOf: [8, 0, alpha, 8, 0, 0, 8, 0, alpha])
        }
    }
    let mask = MapCoverage.Visibility(data: data)!
    let coverage = MapCoverage(coverage: ["3": ["": ["0": [0, 0]]]], suffixes: [""],
                               maxNativeZoom: 3, zoomAllowance: 1, alpha: mask)
    for factor: CGFloat in [1, 1.023, 1.17] {
        let domain = coverage.domain(viewport: CGSize(width: 4, height: 4), factor: factor)
        let middle = CGPoint(x: 12, y: 12)
        let tie = domain.resolve(middle), right = domain.rest(CGPoint(x: 12.001, y: 12))
        precondition(tie.rest.x < middle.x && tie.rest.x == tie.rest.y && !tie.fallback)
        precondition(right.x > middle.x && right.y < middle.y)
        precondition(domain.containsHard(tie.rest) && !domain.containsHard(middle))
    }
}

@MainActor static func checkRuns() {
    var data = Data("VIS1".utf8)
    for word: UInt32 in [UInt32(bitPattern: -2), 7, 3, 2, Float(1).bitPattern] {
        var littleEndian = word.littleEndian
        withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
    }
    // Both planes cross a row boundary, with distinct first cells.
    data.append(contentsOf: [1, 0, 0, 1, 0, 128, 2, 0, 255, 1, 0, 128, 1, 0, 0,
                             1, 0, 255, 1, 0, 128, 2, 0, 255, 1, 0, 128, 1, 0, 0])
    let mask = MapCoverage.Visibility(data: (Data([0]) + data).dropFirst())!
    let first = CGPoint(x: -1.5, y: 7.5), unit = CGSize(width: 1, height: 1)
    precondition(!mask.contains(first) && mask.fraction(at: first, size: unit, filled: false) == 0)
    precondition(mask.fraction(at: first, size: unit, filled: true) == 1)
    let center = CGPoint(x: -0.5, y: 8), extent = CGSize(width: 3, height: 2)
    precondition(abs(mask.fraction(at: center, size: extent, filled: false) - 766.0 / 1530) < 1e-10)
    precondition(abs(mask.fraction(at: center, size: extent, filled: true) - 1021.0 / 1530) < 1e-10)
    precondition(mask.seeds.count == 1 && abs(mask.seeds[0].x - (-2 + 1276.5 / 1021)) < 1e-10)
    var variant = data
    variant[26] = 255
    let original = MapCoverage.Visibility.shared(data: data)!
    let different = MapCoverage.Visibility.shared(data: variant)!
    precondition(different !== original && different.contains(first), "A same-size input with different bytes must decode separately")
    precondition(MapCoverage.Visibility(data: data.dropLast()) == nil, "Reject an incomplete second plane")
    precondition(MapCoverage.Visibility(data: data + Data([0])) == nil, "Reject bytes after the second plane")
}
}`);
  const bundle = path.join(directory, 'Check.app', 'Contents');
  await mkdir(path.join(bundle, 'MacOS'), {recursive: true});
  await mkdir(path.join(bundle, 'Resources'));
  await writeFile(path.join(bundle, 'Info.plist'), '<?xml version="1.0"?><plist version="1.0"><dict><key>CFBundleExecutable</key><string>check</string></dict></plist>');
  await symlink(assets, path.join(bundle, 'Resources', 'Assets'));
  const executable = path.join(bundle, 'MacOS', 'check');
  execFileSync('swiftc', ['-O', path.join(root, 'OEMiOS/Map/MapCoverage.swift'), path.join(directory, 'Check.swift'), '-o', executable], {stdio: 'inherit'});
  const results = JSON.parse(execFileSync(executable, [assets], {maxBuffer: 16 * 1024 * 1024}));
  const manifests = Object.fromEntries(await Promise.all(['clips','satellite'].map(async s => [s, JSON.parse(await readFile(path.join(assets,s==='clips'?'tileCoverage.json':'satelliteCoverage.json')))])));
  let minimum = 1, maximumError = 0;
  for (const camera of results) {
    const {source,region,factor,x,y} = camera;
    const width = 402/factor, height = 874/factor;
    const left = x-width/2, top = y-height/2, right = x+width/2, bottom = y+height/2;
    const rows = manifests[source].regions[region]['3']['']; let area = 0;
    for (let row = Math.floor(top/25); row <= Math.floor(bottom/25); row++) {
      const ranges = rows[String(row)] ?? [];
      for (let i=0;i<ranges.length;i+=2) for(let column=ranges[i];column<=ranges[i+1];column++) {
        const x0=Math.max(left,column*25),x1=Math.min(right,(column+1)*25),y0=Math.max(top,row*25),y1=Math.min(bottom,(row+1)*25);
        if(x1<=x0||y1<=y0)continue;
        const px0=Math.max(0,Math.floor((x0-column*25)*20)),py0=Math.max(0,Math.floor((y0-row*25)*20));
        const px1=Math.min(500,Math.ceil((x1-column*25)*20)),py1=Math.min(500,Math.ceil((y1-row*25)*20));
        const pixels=await sharp(path.join(assets,`${source}/${region}/3/${column}_${row}.webp`)).ensureAlpha().extractChannel('alpha').extract({left:px0,top:py0,width:px1-px0,height:py1-py0}).raw().toBuffer();
        area+=pixels.reduce((sum,value)=>sum+value,0)/pixels.length/255*(x1-x0)*(y1-y0);
      }
    }
    const visible=area/(width*height), error=Math.abs(visible-camera.visible);
    maximumError=Math.max(maximumError,error);minimum=Math.min(minimum,visible);
    assert.ok(error<0.025,`Alpha visibility must match independently cropped pixels: ${JSON.stringify({...camera,pixels:visible})}`);
    assert.ok(visible>0.08,`An outer resting camera must show real imagery: ${JSON.stringify({...camera,pixels:visible})}`);
  }
  console.log(`Passed shared visibility identity, budget, multi-region retention and eviction, two-plane RLE decoding, and ${results.length} image-backed resting cameras; minimum actual alpha ${(minimum*100).toFixed(1)}%, maximum area error ${(maximumError*100).toFixed(2)} percentage points.`);
} finally { await rm(directory,{recursive:true,force:true}); }

// Production camera and viewport input contracts. Map UI tests exercise UIKit delivery.
import { mkdtemp, readFile, writeFile, rm } from 'node:fs/promises';
import { execFileSync } from 'node:child_process';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const directory = await mkdtemp(path.join(tmpdir(), 'oem-motion-'));
try {
  // Compile the platform-independent input types with the camera on macOS.
  const viewport = await readFile(path.join(root, 'OEMiOS/Map/MapViewport.swift'), 'utf8');
  const inputs = viewport.indexOf('fileprivate struct PinchInput');
  const representable = viewport.indexOf('\nstruct MapViewport<');
  if (inputs < 0 || representable <= inputs) throw new Error('Could not find viewport input types');
  const source = `import Foundation
${viewport.slice(inputs, representable)}
func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() { FileHandle.standardError.write(Data((message + "\\n").utf8)); exit(1) }
}
@main struct Check {
struct Manifest: Decodable { let regions: [String: MapCoverage.Levels] }
static func main() throws {
let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
var cases = 0, fallbacks = 0
for region in ["Valley_4", "Wuling", "Dijiang", "Weekraid_1"] {
let coverage = MapCoverage(coverage: manifest.regions[region]!, suffixes: [""], maxNativeZoom: region == "Weekraid_1" ? 2 : 3,
    zoomAllowance: region == "Valley_4" || region == "Wuling" ? 1.5 : 1, preserveBays: region == "Wuling")
for factor: CGFloat in [1, 4, coverage.maximumScale * 4] {
let size = CGSize(width: 402, height: 874)
let domain = coverage.domain(viewport: size, factor: factor)
for rect in coverage.imagery {
    for point in [CGPoint(x: rect.minX + 12.5, y: rect.midY), CGPoint(x: rect.maxX - 12.5, y: rect.midY)] {
        let resting = domain.rest(point)
        check(abs(resting.x - point.x) <= size.width / factor / 2 + 1e-6 && abs(resting.y - point.y) <= size.height / factor / 2 + 1e-6, "Peripheral tiles must remain viewable")
    }
}
for point in [coverage.extent.origin, CGPoint(x: coverage.extent.maxX, y: coverage.extent.minY), CGPoint(x: coverage.extent.maxX, y: coverage.extent.maxY), CGPoint(x: 1387.5, y: 1212.5)] {
var motion = MapMotion()
motion.configure(coverage: coverage, size: size)
motion.set(center: point, factor: factor)
var outside = point
if hypot(outside.x - motion.center.x, outside.y - motion.center.y) < 1e-6 {
    outside = CGPoint(x: coverage.extent.maxX + size.width / factor, y: coverage.extent.minY - size.height / factor)
    motion.set(center: outside, factor: factor)
}
let original = motion.center
let length = hypot(outside.x - original.x, outside.y - original.y)
let direction = CGPoint(x: (outside.x - original.x) / length, y: (outside.y - original.y) / length)
motion.begin(.dragging)
for _ in 0..<100 { motion.drag(CGPoint(x: -20 * direction.x, y: -20 * direction.y)) }
check(motion.boundary.outerDistance * factor <= motion.limit + 1e-5, "Overscroll must be bounded in screen units")
let before = motion.center
motion.drag(CGPoint(x: 12 * direction.x, y: 12 * direction.y))
check(hypot((motion.center.x - before.x) * factor + 12 * direction.x, (motion.center.y - before.y) * factor + 12 * direction.y) < 1e-4, "Reverse input must respond immediately")
motion.end(at: 10)
check(motion.phase == .returning, "An outside release must return in the same input event")
let released = motion.center
motion.advance(at: 10.016)
check(hypot(motion.center.x - released.x, motion.center.y - released.y) > 0, "Return must move on its first frame")
motion.interrupt()
let interrupted = motion.center
motion.advance(at: 11)
check(motion.center == interrupted && !motion.animating, "Touch-down interruption must cancel every animation writer")
motion.end(at: 12)
motion.advance(at: 12.4)
check(!motion.animating && motion.boundary.distance * factor < 0.5, "Return must finish within 400 ms")
if motion.boundary.fallback { fallbacks += 1 }
motion.set(center: original, factor: factor)
motion.begin(.dragging)
motion.end(velocity: CGPoint(x: -2500, y: 2500), inertia: true, at: 20)
for frame in 1...240 { motion.advance(at: 20 + Double(frame)/120) }
check(!motion.animating && motion.boundary.distance * factor < 0.5, "Inertia must transition directly to a legal rest")
cases += 1
}
let bay = CGPoint(x: 1387.5, y: 1212.5)
if region == "Wuling" && factor >= 4 { check(domain.rest(bay) != bay, "The empty eastern inlet cannot be a legal rest") }
}
}
let wl = MapCoverage(coverage:manifest.regions["Wuling"]!,suffixes:[""],maxNativeZoom:3,zoomAllowance:1.5,preserveBays:true)
var crossing=MapMotion();crossing.configure(coverage:wl,size:CGSize(width:402,height:874))
crossing.set(center:CGPoint(x:280,y:1187.5),factor:16)
let destination=CGPoint(x:237.5,y:1187.5)
let step=(crossing.center.x-destination.x)*16/90
crossing.begin(.dragging)
for _ in 0..<90 {crossing.drag(CGPoint(x:step,y:0))}
check(abs(crossing.center.x-destination.x)<1e-5,"Covered outer-envelope gaps must remain traversable while dragging")
check(crossing.boundary.distance*16>80 && crossing.boundary.outerDistance<1e-6,"Visibility must not become a second dragging wall")
crossing.end(at:50);crossing.advance(at:50.4)
check(crossing.boundary.distance<1e-6,"A low-visibility gap must return immediately after release")
var rows: [String: [Int]] = [:]
for row in 0..<50 { rows[String(row)] = [0,49] }
let square = MapCoverage(coverage: ["0":["":rows]], suffixes:[""], maxNativeZoom:0, zoomAllowance:5)
var zoom = MapMotion()
zoom.configure(coverage:square,size:CGSize(width:402,height:874))
zoom.set(center:CGPoint(x:5000,y:5000),factor:4)
zoom.begin(.pinching)
let screen = CGPoint(x:250,y:510)
let anchor = CGPoint(x:5000+(250-201)/4.0,y:5000+(510-437)/4.0)
zoom.zoom(6.4,anchor:anchor,screen:screen,elastic:true)
check(hypot(201+(anchor.x-zoom.center.x)*zoom.factor-screen.x,437+(anchor.y-zoom.center.y)*zoom.factor-screen.y)<1e-6,"Pinch anchor must stay fixed")
let pose=zoom.center
zoom.zoom(6.4,anchor:anchor,screen:screen,elastic:true)
check(zoom.center==pose,"A recognizer handoff must not apply the same zoom twice")
zoom.zoom(1000,anchor:anchor,screen:screen,elastic:true)
zoom.end(at:30);zoom.advance(at:30.4)
check(abs(zoom.factor-32)<1e-6,"Out-of-range pinch must settle to its scale limit")
check(hypot(201+(anchor.x-zoom.center.x)*zoom.factor-screen.x,437+(anchor.y-zoom.center.y)*zoom.factor-screen.y)<1e-6,"Scale-limit correction must retain the pinch anchor")
zoom.set(center:CGPoint(x:5000,y:5000),factor:4)
zoom.begin(.dragging)
zoom.end(velocity:CGPoint(x:0,y:1000),inertia:true,at:40)
check(zoom.phase == .inertia,"An inside fling must retain inertia")
let coastOrigin=zoom.center
zoom.advance(at:40.016)
check(zoom.phase == .inertia && zoom.center != coastOrigin,"Inertia must advance the same camera")
zoom.interrupt();let held=zoom.center;zoom.advance(at:41)
check(zoom.center == held && !zoom.animating,"New input must stop inside inertia immediately")

func checkFactor(_ factor: CGFloat, _ message: String) {
    check(abs(zoom.factor - factor) < 1e-6, message)
}
zoom.set(center: CGPoint(x: 5000, y: 5000), factor: 4)
zoom.begin(.pinching)
let pinch = PinchInput(factor: zoom.factor, span: 120, anchor: anchor, screen: screen)
if let requested = pinch.requestedFactor(contactCount: 2, contactSpan: 240) {
    zoom.zoom(requested, anchor: pinch.anchor, screen: screen, elastic: true)
}
checkFactor(8, "Two-finger stretch must reach the requested factor")
if let requested = pinch.requestedFactor(contactCount: 1, contactSpan: 0, gestureScale: 2) {
    zoom.zoom(requested, anchor: pinch.anchor, screen: screen, elastic: true)
}
checkFactor(8, "Trailing pinch change after the first lift must preserve zoom")
zoom.begin(.dragging) // Pinch ends with one finger still on the canvas.
zoom.end(at: 50)
zoom.advance(at: 50.4)
checkFactor(8, "Staggered pinch release must settle at the zoomed factor")
check(zoom.phase == .idle, "Staggered pinch release must return to idle")
check(pinch.requestedFactor(contactCount: 2, contactSpan: 0, gestureScale: 2) == nil,
      "An invalid tracked span must not apply the gesture scale to a different baseline")

let fallback = PinchInput(factor: 4, span: 3, anchor: anchor, screen: screen)
check(fallback.requestedFactor(contactCount: 2, contactSpan: 5, gestureScale: 1.5) == 6,
      "A pinch without a usable initial span must use the recognizer scale")
for scale: CGFloat in [0, -1, .infinity, .nan] {
    check(fallback.requestedFactor(contactCount: 2, contactSpan: 5, gestureScale: scale) == nil,
          "An invalid recognizer scale must not reach the camera")
}
check(fallback.requestedFactor(contactCount: 1, contactSpan: 0, gestureScale: 1.5) == nil,
      "A fallback pinch must stop applying zoom after the first lift")

var observation = ScaleObservation(1)
func receiveScale(_ scale: CGFloat, at time: Double, acceptsExternal: Bool) {
    if observation.receive(scale, at: time, acceptsExternal: acceptsExternal) {
        zoom.set(center: zoom.center, factor: scale * 4)
    }
}
observation.publish(1.6, at: 60)
observation.publish(2, at: 60.01)
receiveScale(1, at: 60.02, acceptsExternal: true)
checkFactor(8, "An unchanged binding after a newer publication must not roll back zoom")
receiveScale(0.25, at: 60.03, acceptsExternal: false)
checkFactor(8, "A changed binding while input or publication is active must not roll back zoom")
receiveScale(0.25, at: 60.04, acceptsExternal: true)
checkFactor(8, "An update rejected while busy must not be replayed by an unchanged binding")
receiveScale(2, at: 60.05, acceptsExternal: true)
receiveScale(1.60002, at: 60.06, acceptsExternal: true)
checkFactor(8, "An older publication delivered after the latest echo must not roll back zoom")
receiveScale(1, at: 60.07, acceptsExternal: true)
checkFactor(8, "The superseded binding from before the first publication must not roll back zoom")
receiveScale(2.5, at: 60.08, acceptsExternal: true)
checkFactor(10, "A new idle control-rail value must update the camera")
observation.publish(1.6, at: 61)
observation.publish(2.5, at: 61.01)
receiveScale(1.6, at: 62, acceptsExternal: true)
checkFactor(6.4, "Old publications must not suppress later idle control-rail input")
print("Map motion passed: \\(cases) edge/zoom cases, peripheral visibility, bounded overscroll, immediate reverse, next-frame return and interruption; fallbacks \\(fallbacks)")
print("Viewport input passed: staggered pinch release, recognizer fallback, delayed scale echoes and idle control-rail changes")
}
}`;
  const file = path.join(directory, 'Check.swift');
  await writeFile(file, source);
  const executable = path.join(directory, 'check');
  execFileSync('swiftc', ['-O', path.join(root, 'OEMiOS/Map/MapCoverage.swift'), path.join(root, 'OEMiOS/Map/MapMotion.swift'), file, '-o', executable], { stdio: 'inherit' });
  execFileSync(executable, [path.join(root, 'OEMiOS/Resources/Assets/tileCoverage.json')], { stdio: 'inherit' });
} finally { await rm(directory, { recursive: true, force: true }); }

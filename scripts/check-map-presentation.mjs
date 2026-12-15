// Exercise retained camera projection, observation and sink lifetime without a simulator.
import assert from 'node:assert/strict';
import { readFile, mkdtemp, writeFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { execFileSync } from 'node:child_process';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const args = process.argv.slice(2);
function argument(name) { const index = args.indexOf(name); return index >= 0 ? args[index + 1] : undefined; }
if (argument('--report')) {
  async function report(file, baseline = false) {
    const content = await readFile(file, 'utf8');
    const matches = [...content.matchAll(/\[MapPanBenchmark\]\s*(\{[^\n]*\})/g)];
    const result = JSON.parse(matches.at(-1)?.[1] ?? content);
    assert.equal(result.status, 'completed', 'Replay must complete and restore its original camera');
    assert.ok(result.displayCallbacks > 30, 'Replay did not collect enough pacing samples');
    if (result.mode === 'zoom') {
      const [minFactor, maxFactor] = result.zoomFactorRange;
      assert.ok(maxFactor > minFactor && Math.round(Math.log2(maxFactor)) > Math.round(Math.log2(minFactor)),
        'Zoom replay must cross an integer cluster zoom threshold');
    } else {
      assert.ok(result.admittedDistancePoints > Math.max(...result.viewport) * 2,
        'Coverage admission prevented a representative long pan');
    }
    const metrics = ['displayArrivalInterval', 'displayTimestampInterval', 'render', 'replayStep'];
    if (!baseline) metrics.push('markers.cull', 'markers.draw', 'tiles.geometry', 'overlays.geometry');
    for (const name of metrics) {
      assert.ok(result.metrics[name]?.count > 0, `Missing ${name} measurements`);
      assert.ok(Number.isFinite(result.metrics[name].p99Ms), `Invalid ${name} percentile`);
    }
    assert.ok(Number.isFinite(result.mainCPUSeconds), 'Main-thread CPU sample unavailable');
    return result;
  }
  const result = await report(argument('--report'));
  const intervals = result.metrics.displayArrivalInterval;
  if (argument('--max-p99-ms')) assert.ok(intervals.p99Ms <= Number(argument('--max-p99-ms')),
    `Long-pan p99 ${intervals.p99Ms.toFixed(2)}ms exceeds ${argument('--max-p99-ms')}ms`);
  if (argument('--max-stalls-over50')) assert.ok(intervals.over50Ms <= Number(argument('--max-stalls-over50')),
    `Long-pan >50ms stalls ${intervals.over50Ms} exceeds ${argument('--max-stalls-over50')}`);
  console.log(JSON.stringify({ key: result.key, mode: result.mode, mainCPUSeconds: result.mainCPUSeconds,
    p95Ms: intervals.p95Ms, p99Ms: intervals.p99Ms, maximumMs: intervals.maximumMs,
    over50Ms: intervals.over50Ms, over100Ms: intervals.over100Ms,
    rootRefreshes: result.metrics.rootAssignment?.count ?? 0, admittedDistancePoints: result.admittedDistancePoints }));
  if (argument('--baseline')) {
    const baseline = await report(argument('--baseline'), true);
    for (const key of ['key', 'mode', 'viewport', 'factor', 'center', 'selectionCount', 'zoomFactorRange', 'path', 'passSeconds']) {
      assert.deepEqual(result[key], baseline[key], `Baseline input differs: ${key}`);
    }
    console.log(JSON.stringify({ mainCPURatio: result.mainCPUSeconds / baseline.mainCPUSeconds,
      p99Ratio: intervals.p99Ms / baseline.metrics.displayArrivalInterval.p99Ms,
      stallsOver50Delta: intervals.over50Ms - baseline.metrics.displayArrivalInterval.over50Ms }));
  }
  process.exit(0);
}
const directory = await mkdtemp(path.join(tmpdir(), 'oem-map-presentation-'));
try {
  const harness = `
import Foundation
import CoreGraphics
import Observation

// Observation's callback is Sendable; synchronize its test counter explicitly.
private final class Count: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return stored }
    func increment() { lock.lock(); stored += 1; lock.unlock() }
}

@MainActor private final class Sink: MapCameraSink {
    var cameras: [MapCamera] = []
    var regions: [String] = []
    var staged: [MapTileSelection] = []
    var onPresent: (() -> Void)?
    func present(_ camera: MapCamera, region: String) {
        cameras.append(camera)
        regions.append(region)
        onPresent?()
    }
    func prepareTiles(_ selection: MapTileSelection, camera: MapCamera) { staged.append(selection) }
}

@main struct Check {
    @MainActor static func drain() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
    @MainActor static func main() async {
        let size = CGSize(width: 402, height: 874)
        let initial = MapCamera(size: size, origin: CGPoint(x: -1_200.75, y: 900.125), factor: 1)
        let presentation = MapPresentation(camera: initial, region: "Wuling")
        precondition(presentation.size == size, "First observed root must have the real viewport")
        let sink = Sink()
        presentation.add(sink)
        presentation.add(sink)
        presentation.present(initial, region: "Wuling")
        precondition(sink.cameras == [initial], "Registration must present immediately and de-duplicate")

        let buckets = Count(), live = Count()
        withObservationTracking {
            _ = presentation.size; _ = presentation.clusterZoom
            _ = presentation.tileZoom; _ = presentation.siteLabels
        } onChange: { buckets.increment() }
        withObservationTracking {
            _ = presentation.camera; _ = presentation.region
        } onChange: { live.increment() }
        let points = [CGPoint(x: -2_700.25, y: 4_280.5), .zero, CGPoint(x: 10, y: -800)]
        for index in 1...120 {
            let camera = MapCamera(size: size,
                origin: CGPoint(x: -1_200.75 + Double(index) * 8, y: 900.125 - Double(index) * 2.5),
                factor: 1 + Double(index) * 0.0008)
            presentation.present(camera, region: "Wuling")
            presentation.present(camera, region: "Wuling")
            precondition(sink.cameras.last == camera, "Every native camera must reach the retained plane")
            for point in points {
                let screen = camera.project(point)
                let expected = CGPoint(x: camera.origin.x + point.x * camera.factor,
                                       y: camera.origin.y + point.y * camera.factor)
                precondition(hypot(screen.x - expected.x, screen.y - expected.y) < 1e-8)
                let hit = camera.unproject(screen)
                precondition(hypot(hit.x - point.x, hit.y - point.y) < 1e-8,
                             "Native hit coordinates must round-trip with projection")
            }
        }
        await drain()
        precondition(buckets.value == 0 && live.value == 0,
                     "Continuous pan/fractional zoom cannot invalidate SwiftUI's semantic state")
        precondition(sink.cameras.count == 121,
                     "Exact duplicate layout/scroll camera updates must not dispatch viewport callbacks")
        let changedRegion = MapCamera(size: size, origin: .zero, factor: 1.05)
        presentation.present(changedRegion, region: "Valley_4")
        precondition(sink.regions.last == "Valley_4" && live.value == 0)
        let beforeRegionOnly = sink.cameras.count
        presentation.present(changedRegion, region: "Wuling")
        precondition(sink.cameras.count == beforeRegionOnly + 1 && sink.regions.last == "Wuling",
                     "A region-only ownership change must still dispatch the identical camera")
        presentation.present(changedRegion, region: "Valley_4")

        let labels = Count()
        withObservationTracking { _ = presentation.siteLabels } onChange: { labels.increment() }
        presentation.present(MapCamera(size: size, origin: .zero, factor: 1.4), region: "Wuling")
        presentation.present(changedRegion, region: "Valley_4")
        await drain()
        precondition(labels.value == 0 && !presentation.siteLabels,
                     "Queued state must use the latest camera and region, not a stale threshold crossing")
        let siteCamera = MapCamera(size: size, origin: .zero, factor: pow(2, 0.25) + 0.0001)
        presentation.present(siteCamera, region: "Valley_4")
        presentation.present(siteCamera, region: "Valley_4")
        precondition(labels.value == 0, "Semantic publication cannot run inline during view updates")
        await drain()
        precondition(labels.value == 1 && presentation.siteLabels)
        let clusters = Count()
        withObservationTracking { _ = presentation.clusterZoom } onChange: { clusters.increment() }
        presentation.present(MapCamera(size: size, origin: .zero, factor: 1.5), region: "Valley_4")
        await drain()
        precondition(clusters.value == 1 && presentation.clusterZoom == 1 && presentation.tileZoom == 0)
        let tiles = Count()
        withObservationTracking { _ = presentation.tileZoom } onChange: { tiles.increment() }
        presentation.present(MapCamera(size: size, origin: .zero, factor: 2.1), region: "Valley_4")
        await drain()
        precondition(tiles.value == 1 && presentation.tileZoom == 1)
        presentation.present(MapCamera(size: size, origin: .zero, factor: 4), region: "Valley_4")
        await drain()
        let highZoomClusters = Count()
        withObservationTracking { _ = presentation.clusterZoom } onChange: { highZoomClusters.increment() }
        presentation.present(MapCamera(size: size, origin: .zero, factor: 8), region: "Valley_4")
        await drain()
        precondition(highZoomClusters.value == 0 && presentation.clusterZoom == 2 && presentation.tileZoom == 3,
                     "Zoom beyond the unclustered level must only advance the tile level")
        let resized = Count()
        withObservationTracking { _ = presentation.size } onChange: { resized.increment() }
        let resizedCamera = MapCamera(size: CGSize(width: 874, height: 402), origin: .zero, factor: 0.6)
        presentation.present(resizedCamera, region: "Valley_4")
        presentation.present(resizedCamera, region: "Valley_4")
        await drain()
        precondition(resized.value == 1 && presentation.camera.factor == 0.6,
                     "Rotation and native sub-minimum bounce must retain their actual geometry")

        let removed = Sink()
        presentation.add(removed)
        presentation.remove(removed)
        let beforeRemoval = removed.cameras.count
        presentation.present(initial, region: "Wuling")
        precondition(removed.cameras.count == beforeRemoval)
        weak var weakSink: Sink?
        var transient: Sink? = Sink()
        weakSink = transient
        presentation.add(transient!)
        transient = nil
        precondition(weakSink == nil, "Presentation must never retain a registered view")
        presentation.present(initial, region: "Wuling")

        let remover = Sink(), victim = Sink()
        presentation.add(remover)
        presentation.add(victim)
        remover.onPresent = { presentation.remove(victim) }
        let victimCount = victim.cameras.count
        presentation.present(MapCamera(size: size, origin: .zero, factor: 1), region: "Wuling")
        precondition(victim.cameras.count == victimCount,
                     "Removal during dispatch must cancel the pending sink callback")
        let owner = MapPresentation(camera: initial, region: "Wuling")
        let stagedSink = Sink()
        owner.add(stagedSink)
        let old = MapTileSelection(region: "Wuling", source: "clips", layer: "")
        let next = MapTileSelection(region: "Valley_4", source: "satellite", layer: "")
        owner.present(initial, region: "Wuling", tiles: old)
        owner.didDisplayTiles(in: "Wuling")
        owner.stageTiles(next, camera: resizedCamera)
        owner.stageTiles(next, camera: resizedCamera)
        precondition(stagedSink.staged == [next] && owner.tileSelection == old && owner.camera == initial)
        owner.present(siteCamera, region: "Wuling")
        precondition(owner.stagedTiles?.selection == next, "An outgoing camera update cannot admit a pending selection")
        owner.stageTiles(old, camera: initial)
        owner.stageTiles(next, camera: siteCamera)
        owner.present(siteCamera, region: "Valley_4", tiles: next)
        precondition(owner.stagedTiles == nil && owner.tileSelection == next && owner.region == next.region)
        precondition(owner.displayedTileRegion == "Wuling", "Annotation ownership must wait for tile handoff")
        owner.didDisplayTiles(in: "Valley_4")
        precondition(owner.displayedTileRegion == "Valley_4")
        print("Map presentation passed: native projection/hits, 120 live pan/zoom samples without Observation invalidation, exact duplicate suppression, deferred/latest-only semantic thresholds, weak lifetime, removal during dispatch and independent staged/admitted/displayed ownership")
    }
}
`;
  const file = path.join(directory, 'Check.swift');
  const binary = path.join(directory, 'check');
  await writeFile(file, harness);
  execFileSync('swiftc', ['-parse-as-library', path.join(root, 'OEMiOS/Map/MapPresentation.swift'), file, '-o', binary], { stdio: 'inherit' });
  execFileSync(binary, [], { stdio: 'inherit' });
} finally {
  await rm(directory, { recursive: true, force: true });
}

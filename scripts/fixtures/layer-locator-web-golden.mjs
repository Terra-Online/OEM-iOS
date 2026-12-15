import { readFileSync, writeFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import path from 'node:path';
import assert from 'node:assert/strict';
import { Spring } from '../../../Atlos/talos/apps/layers/src/scene/shared/motion.ts';
import { createRequire } from 'node:module';
const webPackage = new URL('../../../Atlos/talos/apps/layers/package.json', import.meta.url);
const { build } = createRequire(webPackage)('esbuild');
const trackerPath = fileURLToPath(new URL('src/scene/tracker/trackerCamera.ts', webPackage));
const source = readFileSync(trackerPath, 'utf8');
// The existing Three.js chain copies depth into lead before evaluating the
// dot product. Apply the specified projection in memory for target goldens.
const original = 'lead.copy(depth).multiplyScalar(lead.dot(depth))';
assert.ok(source.includes(original));
const result = await build({
  stdin: { contents: source.replace(original, 'lead.copy(depth.clone().multiplyScalar(lead.dot(depth)))')
    + "\nexport { Vector3 };", resolveDir: path.dirname(trackerPath), loader: 'ts' },
  bundle: true, write: false, format: 'esm', platform: 'node',
});
const { createTrackerCamera, Vector3 } = await import(
  'data:text/javascript;base64,' + Buffer.from(result.outputFiles[0].text).toString('base64')
);

const stepSizes = [1 / 120, 1 / 60, 0.027, 0.004, 0.08, 1 / 30];
const spring = new Spring(1.5);
spring.velocity = -0.5;
const springValues = stepSizes.map(dt => {
  spring.step(8, dt, 0.55, 12, 0.01, 0.03);
  return [spring.value, spring.velocity];
});
const schedules = [[1000 / 30], [1000 / 60], [1000 / 120], [11, 29, 6, 23, 18]];
const events = [
  [0, [0, 0, 0]], [713, [4, 2, -3]], [1567, [12, 1, 1]],
  [3100, [20, 2, 5]], [7500, [25, 2, 7]], [8000, [140, 180, 8]],
];
const capture = [0, 713, 1039, 1567, 2631, 3555, 7499, 7500, 7750, 8000, 8400];
const cases = schedules.map(schedule => {
  const tracker = createTrackerCamera({ world: p => new Vector3(p[0], 1.6 * p[1], -p[2]),
    span: 200, heightScale: 1.6, defaultHeading: -Math.PI, defaultElevation: 0 });
  const frame = { width: 402, height: 874, left: 0, bottom: 120, frameHeight: 400, minZoom: 0.3,
    maxZoom: 16, reducedMotion: false, minPolarAngle: 0.12, maxPolarAngle: 0.49 * Math.PI };
  const pose = { eye: new Vector3(0, 100, 200), target: new Vector3(), zoom: 1 };
  tracker.setView({ follow: true, centerOnPosition: true, returnId: 0, mode: 'tracking', bindingKey: 'fixture' });
  let time = 0, step = 0, scheduled = 0, event = 0, index = 0;
  const frames = [];
  while (index < capture.length) {
    time = Math.min(scheduled, events[event]?.[0] ?? Infinity, capture[index]);
    if (time === events[event]?.[0]) {
      tracker.setSample({ level: 'fixture', position: events[event][1], sequence: event + 1, receivedAtMs: time });
      event++;
    }
    if (time === scheduled) {
      scheduled += schedule[step++ % schedule.length];
    }
    const result = tracker.update(time, frame, pose);
    if (result.pose) {
      pose.eye.copy(result.pose.eye);
      pose.target.copy(result.pose.target);
      pose.zoom = result.pose.zoom;
    }
    frames.push({ time, event, capture: time === capture[index],
      values: [...result.position.toArray(), result.heading, result.pitch, ...pose.eye.toArray(), ...pose.target.toArray(), pose.zoom] });
    if (time === capture[index]) index++;
  }
  return frames;
});
writeFileSync(process.argv[2], JSON.stringify({ stepSizes, springValues, events: events.map(([time, position]) => ({ time, position })), cases }));

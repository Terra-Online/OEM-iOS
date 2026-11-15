// Compare production Swift against the current Atlos geometry and camera admission,
// using real Leaflet maps in a DOM environment rather than a second JS algorithm.
import assert from 'node:assert/strict';
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { execFileSync } from 'node:child_process';
import { createRequire } from 'node:module';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const atlos = path.resolve(root, '../Atlos/talos');
const require = createRequire(path.join(atlos, 'package.json'));
const { build } = require('esbuild');
const { JSDOM } = require('jsdom');
const dom = new JSDOM('<!doctype html><html><body></body></html>');
globalThis.window = dom.window;
globalThis.document = dom.window.document;
Object.defineProperty(globalThis, 'navigator', { value: dom.window.navigator, configurable: true });

const fixtures = [
  { name: 'hole-and-open-bay', coverage: { 0: { '': { 0: [0, 9], 1: [0, 0, 9, 9], 2: [0, 0, 9, 9], 3: [0, 0, 9, 9] } } }, suffixes: [''], maxNativeZoom: 0, zoomAllowance: 1 },
  { name: 'negative-staircase', coverage: { 1: { '': { '-3': [-4, -2], '-2': [-4, -1], '-1': [-3, 0], 0: [-2, 1], 1: [-1, 2], 2: [0, 2] } } }, suffixes: [''], maxNativeZoom: 1, zoomAllowance: 1.5 },
  { name: 'base-floor-union', coverage: { 2: { '': { 0: [0, 2], 1: [0, 2] }, _l1: { 3: [4, 6], 4: [4, 6] } } }, suffixes: ['', '_l1'], maxNativeZoom: 2, zoomAllowance: 1.5 },
  // The highest displayed native level fixes the envelope. A coarser floor is
  // still rendered, but does not redefine that level's camera boundary.
  { name: 'coarser-floor', coverage: { 1: { _b1: { '-2': [-2, 3] } }, 2: { '': { 0: [0, 7], 1: [1, 6], 2: [2, 5] } } }, suffixes: ['', '_b1'], maxNativeZoom: 2, zoomAllowance: 1 },
  { name: 'empty', coverage: {}, suffixes: [''], maxNativeZoom: 0, zoomAllowance: 1 },
];
for (const source of ['clips', 'satellite']) {
  const filename = source === 'clips' ? 'tileCoverage.json' : 'satelliteCoverage.json';
  const manifest = JSON.parse(await readFile(path.join(root, 'OEMiOS/Resources/Assets', filename), 'utf8'));
  for (const [region, coverage] of Object.entries(manifest.regions)) {
    const suffixes = [...new Set(Object.values(coverage).flatMap(level => Object.keys(level)))];
    for (const suffix of suffixes) {
      const displayed = suffix ? ['', suffix] : [''];
      const maxNativeZoom = Math.max(0, ...Object.entries(coverage).filter(([, level]) =>
        displayed.some(key => Object.values(level[key] ?? {}).some(ranges => ranges.length))).map(([key]) => Number(key)));
      fixtures.push({ name: `${source}/${region}/${suffix || 'M'}`, coverage, suffixes: displayed, maxNativeZoom,
        zoomAllowance: region === 'Valley_4' || region === 'Wuling' ? 1.5 : 1 });
    }
  }
}

const directory = await mkdtemp(path.join(tmpdir(), 'oem-coverage-'));
try {
  const bundle = path.join(directory, 'reference.mjs');
  await build({ stdin: { contents: `export {default as L} from 'leaflet';
    export {CoverageBounds} from './src/services/map/core/coverageBounds';
    export {coverageRows,coverageEnvelope,coverageRects} from './src/services/map/core/coverageGeometry';`,
    resolveDir: atlos, loader: 'ts' }, bundle: true, outfile: bundle, platform: 'node', format: 'esm',
    alias: { '@': path.join(atlos, 'src') } });
  const { L, CoverageBounds, coverageRows, coverageEnvelope, coverageRects } = await import(pathToFileURL(bundle));
  const cases = [];
  const expected = [];
  const viewports = [[402, 874, 1], [874, 402, 4], [120, 900, 2 ** 3.5], [1024, 768, 16]];
  for (const fixture of fixtures) {
    const unit = 200 / 2 ** fixture.maxNativeZoom;
    const rects = coverageRects(coverageEnvelope(coverageRows(fixture.coverage[String(fixture.maxNativeZoom)] ?? {}, fixture.suffixes)));
    const extent = rects.length ? [Math.min(...rects.map(r => r.left)) * unit, Math.min(...rects.map(r => r.top)) * unit,
      Math.max(...rects.map(r => r.right)) * unit, Math.max(...rects.map(r => r.bottom)) * unit] : [0, 0, 0, 0];
    const [left, top, right, bottom] = extent;
    const cx = (left + right) / 2, cy = (top + bottom) / 2;
    const width = Math.max(1, right - left), height = Math.max(1, bottom - top);
    const queries = [
      { from: [cx, cy], requested: [cx, cy] },
      { from: [cx, cy], requested: [left - width * 2, top - height * 2] },
      { from: [cx, cy], requested: [right + width * 2, bottom + height * 2] },
      { from: [left, top], requested: [right, bottom] },
      { from: [right, top], requested: [left, bottom] },
      { from: [cx, cy], requested: [left - width, cy + height / 3] },
      { from: [left - width, cy], requested: [right + width, cy] },
    ];
    for (const [width, height, factor] of viewports) {
      const name = `${fixture.name}/${width}x${height}@${factor}`;
      cases.push({ ...fixture, name, viewport: [width, height], factor, queries });
      const host = document.createElement('div');
      Object.defineProperties(host, { clientWidth: { value: width }, clientHeight: { value: height } });
      document.body.append(host);
      const zoom = Math.log2(factor);
      const map = L.map(host, { crs: L.CRS.Simple, minZoom: -10, maxZoom: 10, zoomSnap: 0,
        zoomAnimation: false, attributionControl: false, zoomControl: false }).setView([0, 0], zoom);
      const bounds = new CoverageBounds(map);
      bounds.setCoverage({ coverage: { zooms: fixture.coverage }, suffixes: fixture.suffixes,
        tileSize: 200, maxNativeZoom: fixture.maxNativeZoom });
      const frame = bounds.active(zoom);
      const rectangle = r => [r.left * unit, r.top * unit, r.right * unit, r.bottom * unit];
      const point = p => [p.lng, -p.lat];
      const hard = (frame?.hard ?? []).map(rectangle), soft = (frame?.soft ?? []).map(rectangle);
      const result = { name, maximumScale: 2 ** (fixture.maxNativeZoom + fixture.zoomAllowance) / 4,
        rects: rects.map(rectangle), extent, hard, soft, restingExtent: soft.length ? [Math.min(...soft.map(r => r[0])),
          Math.min(...soft.map(r => r[1])), Math.max(...soft.map(r => r[2])), Math.max(...soft.map(r => r[3]))] : [0, 0, 0, 0],
        queries: queries.map(query => {
          // Set the source camera without invoking its navigation admission;
          // admission itself is the behavior being compared below.
          L.Map.prototype._move.call(map, L.latLng(-query.from[1], query.from[0]), zoom, {}, true);
          const requested = L.latLng(-query.requested[1], query.requested[0]);
          return { contains: bounds.isVisible(requested, zoom), nearest: point(bounds.limitCenter(requested, zoom, true)),
            rest: point(bounds.limitCenter(requested, zoom)), zoom: point(bounds.zoom(requested, zoom)),
            pan: point(bounds.pan(requested, zoom, true).center), rigidPan: point(bounds.pan(requested, zoom, false).center) };
        }) };
      expected.push(result);
      bounds.dispose(); map.remove(); host.remove();
    }
  }
  const input = path.join(directory, 'fixtures.json');
  const executable = path.join(directory, 'check');
  await writeFile(input, JSON.stringify(cases));
  execFileSync('swiftc', [path.join(root, 'OEMiOS/Views/MapCoverage.swift'),
    path.join(root, 'scripts/fixtures/check-map-coverage.swift'), '-o', executable], { stdio: 'inherit' });
  const actual = JSON.parse(execFileSync(executable, [input], { encoding: 'utf8', maxBuffer: 16 * 1024 * 1024 }));
  function compare(a, b, location) {
    if (typeof a === 'number') assert.ok(Math.abs(a - b) < 1e-6, `${location}: Swift ${a}, Atlos ${b}`);
    else if (Array.isArray(a)) { assert.equal(a.length, b.length, location); a.forEach((v, i) => compare(v, b[i], `${location}[${i}]`)); }
    else if (a && typeof a === 'object') for (const key of Object.keys(a)) compare(a[key], b[key], `${location}.${key}`);
    else assert.equal(a, b, location);
  }
  actual.forEach((item, index) => compare(item, expected[index], item.name));
  console.log(`Passed ${cases.length} viewport cases / ${cases.length * queriesPerCase(cases)} camera queries against current Atlos coverage geometry and admission.`);
} finally {
  dom.window.close();
  await rm(directory, { recursive: true, force: true });
}

function queriesPerCase(cases) { return cases[0]?.queries.length ?? 0; }

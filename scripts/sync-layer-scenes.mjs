// Export only scenes reachable from Atlos's release index and portals.
import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { mkdir, mkdtemp, readFile, rename, rm, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { regionManifests } from '../../Atlos/talos/apps/layers/scripts/release/asset-version.mjs';
import { exportLayerDioramas } from './sync-layer-dioramas.mjs';

const root = fileURLToPath(new URL('../', import.meta.url));
const app = path.resolve(root, '../Atlos/talos/apps/layers');
const regions = path.join(app, 'public/regions');
const assets = path.join(root, 'OEMiOS/Resources/Assets');
const { manifests, world } = regionManifests(regions);
await mkdir(assets, { recursive: true });
// A failed export keeps the previous, self-consistent resource set available.
const temp = await mkdtemp(path.join(path.dirname(assets), '.layers-'));
const output = path.join(assets, 'layers');
const backup = temp + '-previous';
const index = {version: 2, destinations: [], interiors: [], anchorRanges: [], pointLevels: {}};
const digest = data => createHash('sha256').update(data).digest('hex');
const writeJSON = (file, data) => writeFile(path.join(temp, file), JSON.stringify(data));

// All ranges start on a four-byte boundary. Positions and indices keep their original
// vertex order, including repeated vertices used by camera fitting and floor statistics.
class GeometryFile {
  chunks = [];
  offsets = new Map();
  materials = [];
  materialIDs = new Map();
  length = 0;

  append(data) {
    if (!data.length) return 0;
    const hash = digest(data);
    const existing = this.offsets.get(hash);
    if (existing !== undefined) return existing;
    const start = this.length;
    this.offsets.set(hash, start);
    this.chunks.push(data);
    const padding = (4 - data.length % 4) % 4;
    if (padding) this.chunks.push(Buffer.alloc(padding));
    this.length += data.length + padding;
    return start;
  }

  // Keep short lines inline. Long facility polylines, moving bodies and surface
  // triangles share the same immutable binary and range checks as map geometry.
  numbers(values, kind) {
    if (!values || values.length < 12) return values;
    if (kind === 'xyz' && !values.every(row => Array.isArray(row) && row.length === 3)) {
      throw Error('Invalid facility coordinates');
    }
    const list = kind === 'xyz' ? values.flat() : values;
    const indices = kind === 'indices';
    if (indices ? list.some(v => !Number.isInteger(v) || v < 0 || v > 0xffffffff)
      : list.some(v => !Number.isFinite(Math.fround(v)))) throw Error('Invalid facility geometry');
    const width = indices && list.every(v => v <= 65535) ? 2 : 4;
    const data = Buffer.allocUnsafe(list.length * width);
    list.forEach((v, i) => {
      if (indices) data.writeUIntLE(v, i * width, width);
      else data.writeFloatLE(v, i * width);
    });
    return {offset:this.append(data), count:values.length, width};
  }

  material(shader) {
    if (!shader) return undefined;
    const key = JSON.stringify(shader);
    if (!this.materialIDs.has(key)) {
      this.materialIDs.set(key, this.materials.length);
      this.materials.push(shader);
    }
    return this.materialIDs.get(key);
  }

  pack(bytes, batches, terrain = false) {
    let cursor = 0;
    const min = [Infinity, Infinity, Infinity], max = [-Infinity, -Infinity, -Infinity];
    function take(count, width) {
      if (!Number.isSafeInteger(count) || count < 0 || count > (bytes.length - cursor) / width) {
        throw Error('Mesh range outside source buffer');
      }
      const data = bytes.subarray(cursor, cursor + count * width);
      cursor += data.length;
      return data;
    }
    const parts = batches.map(batch => {
      const {positions, indices, uv = 0, normals = 0, indexType = 'u32', shader, fitPoints, ...rest} = batch;
      if (positions % 3 || indices % 3 || !['u16', 'u32'].includes(indexType)
        || (uv && uv !== positions / 3 * 2) || (normals && normals !== positions)) throw Error('Invalid mesh dimensions');
      const coords = take(positions, 4);
      const lo = [Infinity, Infinity, Infinity], hi = [-Infinity, -Infinity, -Infinity];
      const heights = terrain && positions ? new Float32Array(positions / 3) : undefined;
      for (let i = 0; i < positions; ++i) {
        const value = coords.readFloatLE(i * 4), axis = i % 3;
        if (!Number.isFinite(value)) throw Error('Invalid vertex position');
        lo[axis] = Math.min(lo[axis], value);
        hi[axis] = Math.max(hi[axis], value);
        if (heights && axis === 1) heights[(i - 1) / 3] = value;
      }
      for (let axis = 0; axis < 3; axis++) {
        min[axis] = Math.min(min[axis], lo[axis]);
        max[axis] = Math.max(max[axis], hi[axis]);
      }
      const width = indexType === 'u16' ? 2 : 4;
      let elements = take(indices, width);
      let largest = 0;
      for (let i = 0; i < indices; ++i) largest = Math.max(largest, elements.readUIntLE(i * width, width));
      if (indices && largest >= positions / 3) throw Error('Index outside vertex buffer');
      if (width === 2 && indices % 2 && take(1, 2).readUInt16LE() !== 0) throw Error('Invalid index padding');
      if (width === 4 && largest <= 65535) {
        const narrow = Buffer.allocUnsafe(indices * 2);
        for (let i = 0; i < indices; ++i) narrow.writeUInt16LE(elements.readUInt32LE(i * 4), i * 2);
        elements = narrow;
      }
      const texcoords = take(uv, 4), directions = take(normals, 4);
      for (const data of [texcoords, directions]) {
        for (let i = 0; i < data.length; i += 4) if (!Number.isFinite(data.readFloatLE(i))) throw Error('Invalid vertex attribute');
      }
      let terrainStatistics;
      if (heights) {
        heights.sort();
        const last = heights.length - 1, f = Math.fround;
        function quantile(fraction) {
          const i = f(f(last) * f(fraction)), a = heights[Math.floor(i)], b = heights[Math.ceil(i)];
          return f(a + f(f(b - a) * f(i - Math.floor(i))));
        }
        terrainStatistics = {renderPercentiles:[heights[Math.floor(last / 10)], heights[Math.floor(last * 9 / 10)]],
          floorQuantiles:[quantile(0.1), quantile(0.5), quantile(0.9)]};
      }
      return {...rest, positions, indices, indexType: elements.length === indices * 2 ? 'u16' : 'u32',
        bounds:positions ? {min:lo, max:hi} : undefined, uv:uv || undefined, normals:normals || undefined, shaderID:this.material(shader), terrainStatistics,
        offsets:[coords, elements, texcoords, directions].map(data => this.append(data))};
    });
    if (cursor !== bytes.length) throw Error('Mesh size differs from metadata');
    return {binary:'geometry.bin', batches:parts, bounds:{min, max}};
  }
}

const geometry = new GeometryFile();
async function sourcePack(binary, batches, terrain = false) {
  if (!/^[\w-]+-[a-f0-9]{12}\.bin$/.test(binary)) throw Error('Invalid mesh filename: ' + binary);
  const bytes = await readFile(path.join(regions, binary));
  if (!binary.endsWith('-' + digest(bytes).slice(0, 12) + '.bin')) throw Error('Mesh hash mismatch: ' + binary);
  return geometry.pack(bytes, batches, terrain);
}

const anchorChunks = [];
let anchorCount = 0;
function packAnchors(points, level) {
  const extra = {}, rows = [];
  for (const [key, anchor] of Object.entries(points)) {
    if (!/^(?:0|[1-9]\d{0,19})$/.test(key) || BigInt(key) > 0xffffffffffffffffn) {
      extra[key] = anchor;
      index.pointLevels[key] ??= level;
      continue;
    }
    rows.push([BigInt(key), anchor]);
  }
  rows.sort(([a], [b]) => a < b ? -1 : a > b ? 1 : 0);
  const chunk = Buffer.alloc(rows.length * 24);
  rows.forEach(([id, {position, floor}], i) => {
    const off = i * 24;
    chunk.writeBigUInt64LE(id, off);
    if (position.length !== 3 || !position.every(value => Number.isFinite(Math.fround(value))) || !Number.isInteger(floor)) {
      throw Error('Invalid point anchor: ' + id);
    }
    position.forEach((value, axis) => chunk.writeFloatLE(value, off + 8 + axis * 4));
    chunk.writeInt32LE(floor, off + 20);
  });
  index.anchorRanges.push({level, start:anchorCount, count:rows.length});
  anchorChunks.push(chunk);
  anchorCount += rows.length;
  return Object.keys(extra).length ? extra : undefined;
}

try {
  const catalog = new Map(), models = new Map();
  for (const scene of manifests.values()) {
    const {bounds, ...terrain} = await sourcePack(scene.binary, scene.batches, true);
    const packs = [terrain];
    if (scene.landmark) {
      const {binary, rotors = [], ...base} = scene.landmark;
      const batches = [base, ...rotors.map(({pivot, axis, speed, motion, ...batch}) =>
        ({...batch, rotor:{pivot, axis, speed, motion}}))];
      const {bounds: ignored, ...pack} = await sourcePack(binary, batches);
      packs.push(pack);
    }
    const {level, subregion, regionKey, names, floors, points, labels, portals, connections, mechanisms, rockModels, elevation} = scene;
    const entry = {level, subregion, regionKey, names, bounds};
    catalog.set(level, entry);
    const local = level + '-local.json';
    await writeJSON(local, {labels, points:packAnchors(points, level)});
    const rockFiles = {};
    for (const [name, model] of Object.entries(rockModels ?? {})) {
      const json = JSON.stringify({vertices:geometry.numbers(model.vertices, 'float'), normals:geometry.numbers(model.normals, 'float'),
        indices:geometry.numbers(model.indices, 'indices')});
      if (!models.has(json)) {
        const file = 'model-' + digest(json).slice(0, 16) + '.json';
        await writeFile(path.join(temp, file), json);
        models.set(json, file);
      }
      rockFiles[name] = models.get(json);
    }
    await writeJSON(level + '.json', {...entry, floors, portals, elevation, local,
      connections:connections.map(link => ({...link, positions:geometry.numbers(link.positions, 'xyz'),
        surface:link.surface && {...link.surface, indices:geometry.numbers(link.surface.indices, 'indices')}})),
      mechanisms:mechanisms?.map(item => ({...item, path:geometry.numbers(item.path, 'xyz'),
        vertices:geometry.numbers(item.vertices, 'float'), indices:geometry.numbers(item.indices, 'indices')})),
      rockFiles:Object.keys(rockFiles).length ? rockFiles : undefined, landmarkFitPoints:scene.landmark?.fitPoints ?? [], packs});
  }
  index.destinations = world.regions.map(({level}) => catalog.get(level));
  const listed = new Set(world.regions.map(({level}) => level));
  index.interiors = [...catalog.values()].filter(({level}) => !listed.has(level));
  await exportLayerDioramas(app, temp, world);
  index.geometryBytes = geometry.length;
  await writeFile(path.join(temp, 'geometry.bin'), Buffer.concat(geometry.chunks));
  await writeFile(path.join(temp, 'anchors.bin'), Buffer.concat(anchorChunks));
  await writeJSON('index.json', index);
  const baker = path.join(temp, 'bake-layer-ao');
  execFileSync('swiftc', ['-O', '-D', 'LAYER_AO_BAKER', '-o', baker,
    ...['LayerContactAO', 'LayerSceneData', 'LayerLocatorTarget', 'LayerTrackerCamera', 'LayerSurface', 'LayerTrackerTerrain', 'LayerWorldFrame']
      .map(name => `OEMiOS/LayerPreview/${name}.swift`),
    'scripts/bake-layer-ao.swift',
  ], { cwd: root, stdio: 'inherit' });
  execFileSync(baker, [temp, ...catalog.keys()], { cwd: root, stdio: 'inherit' });
  await rm(baker);
  let previous = false;
  try { await rename(output, backup); previous = true; }
  catch (error) { if (error.code !== 'ENOENT') throw error; }
  try { await rename(temp, output); }
  catch (error) { if (previous) await rename(backup, output); throw error; }
  if (previous) await rm(backup, { recursive: true });
} finally {
  await rm(temp, { recursive: true, force: true });
}
console.log('Bundled ' + manifests.size + ' Layers scenes across ' + new Set(index.destinations.map(i => i.regionKey)).size + ' regions.');

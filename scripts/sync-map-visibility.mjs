// Derive screen-coverage measurements from the same bundled pixels as the renderer.
import { readFile, writeFile, mkdir } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { createRequire } from 'node:module';
const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const assets = path.join(root, 'OEMiOS/Resources/Assets');
const sharp = createRequire(path.resolve(root, '../Atlos/talos/package.json'))('sharp');

function encode(mask) {
  const runs = [];
  for (let i = 0; i < mask.length;) {
    const value = mask[i]; let end = i + 1;
    while (end < mask.length && mask[end] === value && end - i < 65535) end++;
    runs.push(end - i & 255, (end - i) >> 8, value); i = end;
  }
  return Buffer.from(runs);
}
function fillHoles(raw, width, height) {
  const outside = new Uint8Array(raw.length), queue = new Int32Array(raw.length);
  let head = 0, tail = 0;
  function visit(i) { if (!outside[i] && raw[i] < 32) { outside[i] = 1; queue[tail++] = i; } }
  for (let x = 0; x < width; x++) { visit(x); visit((height - 1) * width + x); }
  for (let y = 0; y < height; y++) { visit(y * width); visit(y * width + width - 1); }
  while (head < tail) {
    const i = queue[head++], x = i % width, y = Math.floor(i / width);
    if (x) visit(i - 1); if (x + 1 < width) visit(i + 1);
    if (y) visit(i - width); if (y + 1 < height) visit(i + width);
  }
  return raw.map((value, i) => !outside[i] && value < 32 ? 255 : value);
}

for (const source of ['clips', 'satellite']) {
  const manifest = JSON.parse(await readFile(path.join(assets, source === 'clips' ? 'tileCoverage.json' : 'satelliteCoverage.json')));
  for (const [region, levels] of Object.entries(manifest.regions)) {
    const suffixes = [...new Set(Object.values(levels).flatMap(Object.keys))];
    const layers = new Map();
    for (const suffix of suffixes) {
      const level = Math.max(...Object.keys(levels).filter(z => levels[z][suffix]).map(Number));
      const unit = 200 / 2 ** level, tiles = [];
      for (const [y, ranges] of Object.entries(levels[level][suffix])) {
        for (let i = 0; i < ranges.length; i += 2) for (let x = ranges[i]; x <= ranges[i + 1]; x++) tiles.push({x: x * unit, y: Number(y) * unit, file: `${source}/${region}/${level}/${x}_${y}${suffix}.webp`});
      }
      let cursor = 0;
      await Promise.all(Array.from({length: 8}, async () => {
        while (cursor < tiles.length) {
          const tile = tiles[cursor++];
          tile.alpha = await sharp(path.join(assets, tile.file)).ensureAlpha().extractChannel('alpha').resize(unit, unit, {kernel: 'linear'}).raw().toBuffer();
        }
      }));
      layers.set(suffix, {tiles, unit});
    }
    for (const suffix of suffixes) {
      const selected = [...new Set(['', suffix])].map(s => layers.get(s)).filter(Boolean);
      const tiles = selected.flatMap(layer => layer.tiles.map(tile => ({...tile, unit: layer.unit})));
      const left = Math.min(...tiles.map(t => t.x)), top = Math.min(...tiles.map(t => t.y));
      const width = Math.max(...tiles.map(t => t.x + t.unit)) - left, height = Math.max(...tiles.map(t => t.y + t.unit)) - top;
      if (width * height > 16000000) throw new Error('Visibility prefix exceeds UInt32 area capacity');
      const raw = new Uint8Array(width * height);
      for (const tile of tiles) for (let y = 0; y < tile.unit; y++) for (let x = 0; x < tile.unit; x++) {
        const index = (tile.y - top + y) * width + tile.x - left + x;
        raw[index] = Math.max(raw[index], tile.alpha[y * tile.unit + x]);
      }
      const header = Buffer.alloc(24);
      header.write('VIS1'); header.writeInt32LE(left, 4); header.writeInt32LE(top, 8);
      header.writeUInt32LE(width, 12); header.writeUInt32LE(height, 16); header.writeFloatLE(1, 20);
      const directory = path.join(assets, 'visibility', source, region);
      await mkdir(directory, {recursive: true});
      await writeFile(path.join(directory, (suffix || 'base') + '.bin'), Buffer.concat([header, encode(raw), encode(fillHoles(raw, width, height))]));
      console.log(`Visibility ${source}/${region}/${suffix || 'base'}: ${width}×${height}`);
    }
  }
}

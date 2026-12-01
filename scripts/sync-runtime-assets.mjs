import { cp, mkdir, readdir, readFile, stat, unlink } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const source = path.resolve(root, '../Atlos/talos');
const output = path.join(root, 'OEMiOS/Resources/Assets');
async function files(directory) {
  const result = [];
  for (const entry of await readdir(directory, { withFileTypes: true }).catch(error => {
    if (error.code === 'ENOENT') return [];
    throw error;
  })) {
    const file = path.join(directory, entry.name);
    if (entry.isDirectory()) result.push(...await files(file));
    else if (entry.isFile()) result.push(file);
  }
  return result;
}

export async function syncRuntimeAssets({ dryRun = false, copy = true } = {}) {
  const allowed = new Map();
  for (const [tree, manifestName] of [['clips', 'tileCoverage'], ['satellite', 'satelliteCoverage']]) {
    const manifest = JSON.parse(await readFile(path.join(source, `src/data/map/${manifestName}.json`), 'utf8'));
    for (const [region, levels] of Object.entries(manifest.regions)) {
      for (const [level, layers] of Object.entries(levels)) {
        for (const [suffix, rows] of Object.entries(layers)) {
          for (const [y, ranges] of Object.entries(rows)) {
            for (let index = 0; index < ranges.length; index += 2) {
              for (let x = ranges[index]; x <= ranges[index + 1]; x++) {
                const relative = `${tree}/${region}/${level}/${x}_${y}${suffix}.webp`;
                allowed.set(relative, path.join(source, 'public', relative));
              }
            }
          }
        }
      }
    }
  }
  // UIImage reads these raster paths directly. The main generator puts SVG
  // artwork in the asset catalog.
  for (const file of await files(path.join(source, 'src/assets/images'))) {
    const relative = path.relative(path.join(source, 'src/assets/images'), file);
    if (/^(UI|item|marker|emoji|avatar)\/.*\.webp$/.test(relative)) {
      allowed.set(`Source/images/${relative}`, file);
    }
  }
  // Existing runtime artwork can outlive the adjacent Web checkout (for
  // example an account avatar); retain valid raster paths during refresh.
  for (const file of await files(path.join(output, 'Source/images'))) {
    const relative = path.relative(path.join(output, 'Source/images'), file);
    const key = `Source/images/${relative}`;
    if (/^(UI|item|marker|emoji|avatar)\/.*\.webp$/.test(relative) && !allowed.has(key)) allowed.set(key, file);
  }
  for (const file of await files(path.join(source, 'public/files/text'))) {
    const relative = path.relative(path.join(source, 'public/files/text'), file);
    if (/^[a-z]{2}-[A-Z]{2}\/[^/]+\.json$/.test(relative)) allowed.set(`files/text/${relative}`, file);
  }
  // These are the copied trees owned by this generator. Structured root data,
  // search indexes, rendered artwork and font licenses belong to other stages.
  const candidates = (await Promise.all(['clips', 'satellite', 'Source', 'files/text'].map(tree => files(path.join(output, tree))))).flat();
  const readme = path.join(output, 'README.md');
  if (await stat(readme).catch(() => null)) candidates.push(readme);
  for (const file of await files(output)) {
    if (path.basename(file) === '.DS_Store' && !candidates.includes(file)) candidates.push(file);
  }
  const removed = [];
  for (const file of candidates) {
    const relative = path.relative(output, file);
    if (!allowed.has(relative)) removed.push({ path: relative, bytes: (await stat(file)).size });
  }
  // Validate every declared input before changing any generated output.
  for (const file of allowed.values()) await stat(file);
  if (!dryRun) {
    if (copy) for (const [relative, file] of allowed) {
      const target = path.join(output, relative);
      await mkdir(path.dirname(target), { recursive: true });
      if (file !== target) await cp(file, target);
    }
    for (const file of removed) await unlink(path.join(output, file.path));
  }
  return { dryRun, retained: allowed.size, removed, bytesRemoved: removed.reduce((sum, file) => sum + file.bytes, 0) };
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  console.log(JSON.stringify(await syncRuntimeAssets({ dryRun: process.argv.includes('--dry-run'), copy: !process.argv.includes('--clean-only') }), null, 2));
}

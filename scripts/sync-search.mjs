import { cp, mkdir, readdir, readFile, rm } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const source = path.resolve(root, '../Atlos/talos/public/search/docs');
const target = path.join(root, 'OEMiOS/Resources/Assets/search/docs');

function safeRelativeFile(relative) {
  if (
    typeof relative !== 'string' ||
    !relative ||
    path.isAbsolute(relative) ||
    relative.includes('\\') ||
    !relative.endsWith('.json')
  ) {
    throw new Error(`Invalid search index filename: ${relative}`);
  }
  const normalized = path.posix.normalize(relative);
  if (normalized.startsWith('../') || normalized === '..') {
    throw new Error(`Unsafe search index path: ${relative}`);
  }
  const srcPath = path.resolve(source, normalized);
  const dstPath = path.resolve(target, normalized);
  if (!srcPath.startsWith(source + path.sep) || !dstPath.startsWith(target + path.sep)) {
    throw new Error(`Escaping search index path: ${relative}`);
  }
  return { normalized, srcPath, dstPath };
}

await mkdir(target, { recursive: true });
const index = JSON.parse(await readFile(path.join(source, 'index.json'), 'utf8'));
if (!Array.isArray(index.locales) || index.locales.length === 0) {
  throw new Error('Invalid search index manifest');
}

const keepFiles = new Set(['index.json']);
await cp(path.join(source, 'index.json'), path.join(target, 'index.json'));

const shardFiles = [...new Set(index.locales.map(entry => entry.file))];
for (const file of shardFiles) {
  const { normalized, srcPath, dstPath } = safeRelativeFile(file);
  keepFiles.add(normalized);
  await mkdir(path.dirname(dstPath), { recursive: true });
  await cp(srcPath, dstPath);
}

// Remove stale legacy top-level v1 files and any unreferenced shards.
async function pruneStale(directory, prefix = '') {
  for (const entry of await readdir(directory, { withFileTypes: true })) {
    const relative = prefix ? `${prefix}/${entry.name}` : entry.name;
    const fullPath = path.join(directory, entry.name);
    if (entry.isDirectory()) {
      await pruneStale(fullPath, relative);
      const remaining = await readdir(fullPath);
      if (remaining.length === 0) await rm(fullPath, { recursive: true });
    } else if (!keepFiles.has(relative)) {
      await rm(fullPath, { force: true });
    }
  }
}
await pruneStale(target);

await cp(path.resolve(root, '../Atlos/talos/src/data/marker/stats.json'), path.join(target, '../stats.json'));

const zhEntry = index.locales.find(entry => entry.locale === 'zh-CN');
if (!zhEntry) throw new Error('Missing zh-CN entry in search index');
const zhData = JSON.parse(await readFile(path.join(target, zhEntry.file), 'utf8'));
if (zhData.v !== 2 || !Number.isInteger(zhData.n) || zhData.n <= 0 || !Array.isArray(zhData.c) || zhData.c.length < 12) {
  throw new Error('Invalid v2 columnar search documents');
}
console.log(`Copied Web search documents (v2 columnar); zh-CN ${zhData.n} documents`);

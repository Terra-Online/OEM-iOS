// Keep the native bundle bound to the same artwork, tile bytes and catalog as OEM.
import { readFile, writeFile, mkdir, cp, readdir } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { createRequire } from 'node:module';
import { createHash } from 'node:crypto';
import { execFileSync } from 'node:child_process';
import { encodePointIdToken } from '../../Atlos/talos/src/services/routing/pointToken.ts';
import { applyMarkerOverrides } from '../../Atlos/talos/src/data/marker/overrides.js';
const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const source = path.resolve(root, '../Atlos/talos');
const assets = path.join(root, 'OEMiOS/Resources/Assets');
const json = async p => JSON.parse(await readFile(path.join(source, p), 'utf8'));
await mkdir(assets, { recursive: true });
for (const folder of ['images', 'logos']) await cp(path.join(source, 'src/assets', folder), path.join(assets, 'Source', folder), { recursive: true });
await cp(path.join(source, 'public/files/text'), path.join(assets, 'files/text'), { recursive: true });
for (const folder of ['clips', 'satellite']) await cp(path.join(source, 'public', folder), path.join(assets, folder), { recursive: true });
const sharp = createRequire(path.join(source, 'package.json'))('sharp');
await mkdir(path.join(assets, 'Rendered'), { recursive: true });
for (const file of await readdir(path.join(source, 'src/assets/images/category'))) {
  if (!file.endsWith('.svg')) continue;
  // Web category CSS overrides the root fill, including SVGs authored with
  // fill=none. Bake that inherited paint before producing template images.
  const svg = (await readFile(path.join(source, 'src/assets/images/category', file), 'utf8'))
    .replace(/(<svg\b[^>]*?)\sfill="[^"]*"/, '$1').replace('<svg', '<svg fill="#000"');
  await sharp(Buffer.from(svg), { density: 144 }).resize(96, 96, { fit: 'inside' }).png().toFile(path.join(assets, 'Rendered', file.replace('.svg', '.png')));
}
await mkdir(path.join(assets, 'Fonts'), { recursive: true });
for (const file of ['UD_ShinGo/UDShinGo_HK_R.ttf', 'UD_ShinGo/UDShinGo_JP_R.otf', 'UD_ShinGo/UDShinGo_CN_R.otf', 'UD_ShinGo/UDShinGo_CN_M.otf', 'UD_ShinGo/UDShinGo_CN_DB.otf', 'Harmony/HMSans_SC.ttf', 'Harmony/HMSans_TC.ttf']) await cp(path.join(source, 'src/assets/fonts_original', file), path.join(assets, 'Fonts', path.basename(file)));
// Match the browser's first-choice WOFF2, whose Medium face differs from the legacy OTF.
for (const name of ['Novecento-WideMedium', 'Novecento-WideDemiBold', 'Novecento-Medium']) {
  execFileSync('python3', ['-c', 'from fontTools.ttLib import TTFont; import sys; font = TTFont(sys.argv[1]); font.flavor = None; font.save(sys.argv[2])', path.join(source, 'src/assets/fonts/Novecento', name + '.woff2'), path.join(assets, 'Fonts', name + (name === 'Novecento-Medium' ? '.ttf' : '.otf'))]);
}
// The browser's WideBold WOFF2 has obfuscated font names. Preserve its glyphs and
// metrics while giving Core Text a stable family and PostScript name.
execFileSync('python3', ['-c', `from fontTools.ttLib import TTFont
import sys
font=TTFont(sys.argv[1])
font.flavor=None
for record in font['name'].names:
 if record.nameID in (1,3,4,6,16): record.string='OEMSubregionBold'.encode(record.getEncoding())
 elif record.nameID in (2,17): record.string='Bold'.encode(record.getEncoding())
font.save(sys.argv[2])`, path.join(source, 'src/assets/fonts/Novecento/Novecento-WideBold.woff2'), path.join(assets, 'Fonts/OEMSubregionBold.ttf')]);
await cp(path.join(source, 'src/assets/fonts/LICENSE'), path.join(assets, 'Fonts/LICENSE'), { recursive: true });
for (const file of await readdir(path.join(source, 'src/assets/logos'))) {
  if (file.endsWith('.svg')) await sharp(path.join(source, 'src/assets/logos', file), { density: 144 }).resize(96, 96, { fit: 'inside' }).png().toFile(path.join(assets, 'Rendered', file.replace('.svg', '.png')));
}
for (const name of ['locateopen', 'check', 'map-pattern']) await sharp(path.join(source, 'src/assets/images/UI', name + '.svg'), { density: 144 }).resize(name === 'map-pattern' ? 300 : 96, name === 'map-pattern' ? 300 : 96, { fit: 'inside' }).png().toFile(path.join(assets, 'Rendered', name + '.png'));
const coverage = await json('src/data/map/tileCoverage.json');
const satelliteCoverage = await json('src/data/map/satelliteCoverage.json');
const regions = await json('src/data/map/region.json');
const subregionAreas = (await Promise.all(['VL', 'WL'].map(code => json(`src/data/map/subregionData/${code}.json`)))).flat();
for (const [id, region] of Object.entries(regions)) {
  region.areas = subregionAreas.filter(area => region.subregions.includes(area.id) && area.bounds?.length === 2).map(area => ({
    id: area.id, name: area.name,
    x: (area.bounds[0][0] + area.bounds[1][0]) / 2 / 2 ** region.coordZoom,
    y: (area.bounds[0][1] + area.bounds[1][1]) / 2 / 2 ** region.coordZoom,
  }));
  region.maxZoom = Object.fromEntries([['clips', coverage], ['satellite', satelliteCoverage]].map(([source, manifest]) => {
    const maximum = {};
    for (const [level, layers] of Object.entries(manifest.regions[id] ?? {})) {
      for (const [suffix, rows] of Object.entries(layers)) if (Object.values(rows).some(ranges => ranges.length)) maximum[suffix] = Math.max(maximum[suffix] ?? 0, Number(level));
    }
    return [source, maximum];
  }));
  region.layers = Object.fromEntries([['clips', coverage], ['satellite', satelliteCoverage]].map(([source, manifest]) => [source, [...new Set(Object.values(manifest.regions[id] ?? {}).flatMap(zoom => Object.keys(zoom)))].filter(Boolean)]));
}
const types = await json('src/data/marker/type.json');
const overrides = await json('src/data/marker/manual/overrides.json');
const game = await json('src/locale/data/game/zh-CN.json');
const order = ['collection', 'archives', 'exploration', 'natural', 'valuable', 'combat', 'npc', 'facility', 'mob', 'boss'];
const points = {};
for (const [key, region] of Object.entries(regions)) {
  points[key] = [];
  for (const subregion of region.subregions) {
    const raw = await json(`src/data/marker/data/${subregion}.json`);
    const normalized = raw.map(p => Array.isArray(p) ? { id: String(p[0]), z: p[1], x: p[2], y: p[3], tier: p[4], type: p[5], subregId: subregion } : { ...p, id: String(p.id), z: p.z ?? p.pos?.[0] ?? 0, x: p.x ?? p.pos?.[1] ?? 0, subregId: subregion });
    points[key].push(...applyMarkerOverrides(normalized, overrides, { subregionId: subregion }).filter(p => types[p.type]).map(p => ({ id: p.id, x: p.x, y: -p.z, tier: p.tier ?? 0, type: p.type, subregion: subregion, token: encodePointIdToken(String(p.id)) })));
  }
}
const items = Object.values(types).filter(t => Object.values(points).some(ps => ps.some(p => p.type === t.key))).map(t => ({ id: t.key, title: game.markerType.key[t.key] ?? t.name ?? t.key, category: t.category.sub, icon: t.icon ?? t.key, noFrame: t.noFrame ?? false, subIcon: t.subIcon ?? null }));
const categories = order.map(id => ({ id, title: game.markerType.category[id] ?? id }));
const groups = [];
for (const [category, configs] of Object.entries({ mob: [['drop']], archives: [['rsch', 'researchId'], ['ctgr', 'FileCtgr']] })) {
  for (const [field, labels] of configs) {
    const grouped = new Map();
    for (const item of items.filter(i => i.category === category)) {
      const value = types[item.id][field];
      if (!value) continue;
      const key = value.toLowerCase().replace(/[^a-z0-9]+/g, '_').replace(/^_|_$/g, '');
      if (!grouped.has(key)) grouped.set(key, { id: `${category}:${field}:${key}`, category, title: game.markerType[labels ?? 'drop']?.[key] ?? value, icon: field === 'rsch' ? 'investigate' : key, items: [] });
      grouped.get(key).items.push(item.id);
    }
    groups.push(...[...grouped.values()].sort((a, b) => Number(b.items.length > 1) - Number(a.items.length > 1)));
  }
}
const translations = {};
for (const filename of await readdir(path.join(source, 'src/locale/data/game'))) {
  if (!filename.endsWith('.json')) continue;
  const locale = filename.replace('.json', '');
  const localized = await json('src/locale/data/game/' + filename);
  translations[locale] = { items: localized.markerType.key, categories: localized.markerType.category };
}
const lookup = await json('src/data/marker/lookup.json');
const pointIds = Object.keys(lookup.points).sort((a, b) => /^\d+$/.test(a) && /^\d+$/.test(b) ? a.length - b.length || a.localeCompare(b) : a.localeCompare(b));
const markerIndexHash = createHash('sha256').update(JSON.stringify({ schemaVersion: 1, mapId: 'endfield', points: pointIds })).digest('hex');
const versionDiff = await json('src/data/marker/diff.generated.json');
const newlyAdded = Object.fromEntries((versionDiff.types ?? []).filter(row => row.length >= 2).map(([type, ...rest]) => [type, rest.slice(0, -1).map(String)]));
const manifest = { routingTypes: Object.keys(types), regions, categories, items, points, groups, translations, newlyAdded, progress: { markerIndexHash, pointIds } };
await writeFile(path.join(assets, 'catalog.json'), JSON.stringify(manifest));
for (const [src, dest] of [['tileCoverage.json', 'tileCoverage.json'], ['satelliteCoverage.json', 'satelliteCoverage.json']]) await cp(path.join(source, 'src/data/map', src), path.join(assets, dest));
console.log(`Copied original artwork and tiles; ${items.length} types, ${Object.values(points).flat().length} points.`);

await import("./sync-localization.mjs");

// Export the existing calibration tables, avoiding a second numeric source of truth.
const require = createRequire(path.join(source, 'package.json'));
const { build } = require('esbuild');
const transformSource = await readFile(path.join(source, 'src/services/endfield/locatorTransform.ts'), 'utf8');
const result = await build({
  stdin: { contents: transformSource + '\nexport const nativeConfig = { transforms: REGION_TRANSFORMS, mapProfiles: MAP_ID_TO_PROFILE, mapRegions: MAP_ID_TO_REGION_KEY, profileRegions: REGION_KEY_BY_PROFILE };', resolveDir: path.join(source, 'src/services/endfield'), loader: 'ts' },
  bundle: true, write: false, format: 'esm', platform: 'node', alias: { '@': path.join(source, 'src') },
});
const transform = await import('data:text/javascript;base64,' + Buffer.from(result.outputFiles[0].text).toString('base64'));
await writeFile(path.join(assets, 'locator.json'), JSON.stringify(transform.nativeConfig));

for (const file of await readdir(path.join(source, 'src/assets/images/UI/media'))) {
  if (file.endsWith('.svg')) await sharp(path.join(source, 'src/assets/images/UI/media', file), { density: 144 }).resize(96, 96, { fit: 'inside' }).png().toFile(path.join(assets, 'Rendered', file.replace('.svg', '.png')));
}

await import("./sync-map-overlays.mjs");

// Native identity cards use the same six Karma sprites as the Web card.
for (let level = 0; level <= 5; level++) {
  await sharp(path.join(source, 'src/assets/images/UI/avt', 'Karma' + level + '.svg'), { density: 288 }).png().toFile(path.join(assets, 'Rendered', 'Karma' + level + '.png'));
}

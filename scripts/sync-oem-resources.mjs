// Keep the native bundle bound to the same artwork, tile bytes and catalog as OEM.
import { readFile, writeFile, mkdir, cp, readdir, rm } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { createRequire } from 'node:module';
import { createHash } from 'node:crypto';
import { execFileSync } from 'node:child_process';
import { encodePointIdToken } from '../../Atlos/talos/src/services/routing/pointToken.ts';
import { decodeLookup } from '../../Atlos/talos/src/data/marker/lookupCodec.mjs';
import { applyMarkerOverrides } from '../../Atlos/talos/src/data/marker/overrides.js';
const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const source = path.resolve(root, '../Atlos/talos');
const assets = path.join(root, 'OEMiOS/Resources/Assets');
const json = async p => JSON.parse(await readFile(path.join(source, p), 'utf8'));
// FontTools uses this timestamp when saving fonts, including the localization fonts.
process.env.SOURCE_DATE_EPOCH ??= '0';
await mkdir(assets, { recursive: true });
await (await import('./sync-runtime-assets.mjs')).syncRuntimeAssets();
const artwork = path.join(source, 'src/assets');
const categoriesDir = path.join(artwork, 'images/category');
const ui = path.join(artwork, 'images/UI');
const icons = path.join(assets, '../Assets.xcassets/Icons');
const info = { author: 'xcode', version: 1 };
const writeContents = (directory, contents) => writeFile(
  path.join(directory, 'Contents.json'), JSON.stringify({ ...contents, info }, null, 2) + '\n',
);
const iconSources = new Map();
for (const directory of [categoriesDir, path.join(artwork, 'logos'), path.join(ui, 'media')]) {
  for (const file of (await readdir(directory)).sort()) {
    if (file.endsWith('.svg')) iconSources.set(path.basename(file, '.svg'), path.join(directory, file));
  }
}
// The UI checkmark takes precedence over the mark in logos.
for (const name of ['locateopen', 'locateclose', 'locatecurrent', 'config', 'layer', 'prev', 'check', 'map-pattern', 'like', 'flag', 'edit', 'recall']) {
  iconSources.set(name, path.join(ui, name + '.svg'));
}
// Unused duplicate of images/UI/layer.svg; keeping both collides under Xcode's
// default Swift asset symbol generator (`_Layer` and `layer` -> `layer`).
iconSources.delete('_Layer');
for (let level = 0; level <= 5; level++) {
  const name = 'Karma' + level;
  iconSources.set(name, path.join(ui, 'avt', name + '.svg'));
}

await mkdir(icons, { recursive: true });
for (const entry of await readdir(icons)) {
  if (entry.endsWith('.imageset') && !iconSources.has(entry.slice(0, -'.imageset'.length))) {
    await rm(path.join(icons, entry), { recursive: true, force: true });
  }
}
await writeContents(icons, { properties: { 'provides-namespace': true } });
for (const [name, file] of iconSources) {
  const filename = name + '.svg';
  const imageSet = path.join(icons, name + '.imageset');
  let svg = (await readFile(file, 'utf8')).replace(/<svg\b[^>]*>/, tag => {
    // Category icons and the Discord wordmark inherit their fill from Web CSS.
    if (path.dirname(file) === categoriesDir || name === 'discord') {
      tag = tag.replace(/\sfill="[^"]*"/, '').replace('<svg', '<svg fill="#000"');
    }
    // Give CoreSVG an intrinsic size without changing the source coordinate space.
    const hasWidth = /\swidth=/.test(tag);
    const hasHeight = /\sheight=/.test(tag);
    if (!hasWidth || !hasHeight) {
      const [, , width, height] = tag.match(/\sviewBox="([^"]+)"/)?.[1].trim().split(/[\s,]+/) ?? [];
      if (!(Number(width) > 0 && Number(height) > 0)) throw new Error(`Missing SVG dimensions in ${file}`);
      if (!hasWidth) tag = tag.replace('<svg', `<svg width="${width}"`);
      if (!hasHeight) tag = tag.replace('<svg', `<svg height="${height}"`);
    }
    return tag;
  });
  // The wordmark references a clip path absent from its source.
  if (name === 'discord') svg = svg.replace(/\sclip-path="url\(#[^)]+\)"/, '');
  if (name === 'google') {
    // CoreSVG misrenders these opaque luminance masks. Their white paths
    // define hard clips for the original colored shapes.
    for (const [mask, id, outline] of svg.matchAll(/<mask id="([^"]+)"[^>]*>\s*(<path\b[^>]*\sfill="white"\s*\/>)\s*<\/mask>/g)) {
      svg = svg.replace(mask, `<clipPath id="${id}">${outline}</clipPath>`)
        .replaceAll(`mask="url(#${id})"`, `clip-path="url(#${id})"`);
    }
  }
  await mkdir(imageSet, { recursive: true });
  await writeFile(path.join(imageSet, filename), svg);
  await writeContents(imageSet, {
    images: [{ filename, idiom: 'universal' }],
    properties: { 'preserves-vector-representation': true, 'template-rendering-intent': 'original' },
  });
}
for (const name of [...iconSources.keys(), '_Layer']) {
  await rm(path.join(assets, 'Rendered', name + '.png'), { force: true });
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
await cp(path.join(source, 'src/assets/fonts/LICENSE'), path.join(assets, 'Fonts/LICENSE'), { recursive: true, filter: file => !path.basename(file).startsWith('.') });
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
const stats = await json('src/data/marker/stats.json');
// Web filter links index only the types with a positive world count.
const routingTypes = Object.keys(types).filter(key => stats.world[key] > 0);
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
const lookup = decodeLookup(await json('src/data/marker/lookup.json'));
const pointIds = Object.keys(lookup.points).sort((a, b) => /^\d+$/.test(a) && /^\d+$/.test(b) ? a.length - b.length || a.localeCompare(b) : a.localeCompare(b));
const markerIndexHash = createHash('sha256').update(JSON.stringify({ schemaVersion: 1, mapId: 'endfield', points: pointIds })).digest('hex');
const versionDiff = await json('src/data/marker/diff.generated.json');
const newlyAdded = Object.fromEntries((versionDiff.types ?? []).filter(row => row.length >= 2).map(([type, ...rest]) => [type, rest.slice(0, -1).map(String)]));
const manifest = { routingTypes, regions, categories, items, points, groups, translations, newlyAdded, progress: { markerIndexHash, pointIds } };
await writeFile(path.join(assets, 'catalog.json'), JSON.stringify(manifest));
for (const [src, dest] of [['tileCoverage.json', 'tileCoverage.json'], ['satelliteCoverage.json', 'satelliteCoverage.json']]) await cp(path.join(source, 'src/data/map', src), path.join(assets, dest));
console.log(`Copied original artwork and tiles; ${items.length} types, ${Object.values(points).flat().length} points.`);

await import("./sync-localization.mjs");

// Export the existing calibration tables, avoiding a second numeric source of truth.
const require = createRequire(path.join(source, 'package.json'));
const { build } = require('esbuild');
const transformSource = await readFile(path.join(source, 'src/services/endfield/locatorTransform.ts'), 'utf8');
const result = await build({
  stdin: { contents: transformSource + '\nexport const locatorConfig = { transforms: REGION_TRANSFORMS, mapProfiles: MAP_ID_TO_PROFILE, mapRegions: MAP_ID_TO_REGION_KEY, profileRegions: REGION_KEY_BY_PROFILE };', resolveDir: path.join(source, 'src/services/endfield'), loader: 'ts' },
  bundle: true, write: false, format: 'esm', platform: 'node', alias: { '@': path.join(source, 'src') },
});
const { locatorConfig } = await import('data:text/javascript;base64,' + Buffer.from(result.outputFiles[0].text).toString('base64'));
await writeFile(path.join(assets, 'locator.json'), JSON.stringify(locatorConfig));

await import("./sync-map-overlays.mjs");
await import("./sync-map-visibility.mjs");
await import("./sync-layer-scenes.mjs");

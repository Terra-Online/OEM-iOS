// Export the web's actual rule sets and game-space heights; no alternate tier rules.
import { readFile, writeFile } from 'node:fs/promises';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';
import path from 'node:path';
import assert from 'node:assert/strict';
import { applyMarkerOverrides } from '../../Atlos/talos/src/data/marker/overrides.js';
const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const source = path.resolve(root, '../Atlos/talos');
const ts = createRequire(path.join(source, 'package.json'))('typescript');
const read = async file => JSON.parse(await readFile(path.join(source, file), 'utf8'));
const types = await read('src/data/marker/type.json');
const config = await readFile(path.join(source, 'src/pages/locator/proximityConfig.ts'), 'utf8');
const compiled = ts.transpileModule(config.replace(/^import .*;\n/gm, ''), { compilerOptions: { target: ts.ScriptTarget.ES2022, module: ts.ModuleKind.CommonJS } }).outputText;
const exports = {};
new Function('MARKER_TYPE_DICT', 'exports', compiled)(types, exports);
const normalize = value => value.trim().toLowerCase().replace(/\s+/g, '_');
const paths = item => {
  const key = normalize(item.key), name = normalize(item.name || item.key), main = normalize(item.category.main), sub = normalize(item.category.sub);
  return [[key], [name], [sub,key], [sub,name], [main,sub,key], [main,sub,name]];
};
const matches = (rule, item) => paths(item).some(values => {
  const parts = rule.split('.').map(normalize).filter(Boolean);
  return parts.length === values.length && parts.every((p,i) => p === '*' || p === values[i]);
});
const scopes = Object.fromEntries(Object.entries(exports.LOCATOR_REMINDER_STRATEGIES).map(([key,rule]) => [key, {
  include: Object.values(types).filter(item => rule.include.some(rule => matches(rule,item))).map(item=>item.key),
  exclude: Object.values(types).filter(item => rule.exclude.some(rule => matches(rule,item))).map(item=>item.key),
}]));
const heights = {};
const regions = await read('src/data/map/region.json');
const overrides = await read('src/data/marker/manual/overrides.json');
for (const subregion of Object.values(regions).flatMap(region=>region.subregions)) {
  const raw = await read(`src/data/marker/data/${subregion}.json`);
  const normalized = raw.map(p => Array.isArray(p) ? {id:String(p[0]),z:p[1],x:p[2],y:p[3],tier:p[4],type:p[5],subregId:subregion} : {...p,id:String(p.id),subregId:subregion});
  for (const p of applyMarkerOverrides(normalized,overrides,{subregionId:subregion})) if(Number.isFinite(p.y)) heights[p.id]=p.y;
}
const fixture = await readFile(path.join(source,'src/pages/locator/proximityReminder.ts'),'utf8');
const body = ts.transpileModule(fixture.replace(/^import .*;\n/gm,''),{compilerOptions:{target:ts.ScriptTarget.ES2022,module:ts.ModuleKind.CommonJS}}).outputText;
const reference = {};
new Function('MARKER_TYPE_DICT','LOCATOR_REMINDER_STRATEGIES','exports',body)(types,exports.LOCATOR_REMINDER_STRATEGIES,reference);
const keys=Object.keys(scopes);
for(let mask=0;mask<16;mask++) {
 const chosen=keys.filter((_,i)=>mask & (1<<i));
 const actual=Object.keys(types).filter(key=>chosen.some(s=>scopes[s].include.includes(key))&&!chosen.every(s=>scopes[s].exclude.includes(key)));
 assert.deepEqual(actual.sort(),reference.getLocatorReminderTypeKeys(chosen).sort());
}
const transformSource = await readFile(path.join(source, 'src/services/endfield/locatorTransform.ts'), 'utf8');
const transformCode = ts.transpileModule(transformSource.replace(/^import .*;\n/gm,''),{compilerOptions:{target:ts.ScriptTarget.ES2022,module:ts.ModuleKind.CommonJS}}).outputText;
const outdoorSource = await readFile(path.join(source, 'src/services/endfield/outdoorMapTransforms.ts'), 'utf8');
const outdoorModule = {};
new Function('exports', ts.transpileModule(outdoorSource, {
  compilerOptions: {target: ts.ScriptTarget.ES2022, module: ts.ModuleKind.CommonJS},
}).outputText)(outdoorModule);
const sceneSubregions = new Function('SUBREGION_DICT', 'outdoorMapTransforms', 'exports',
  transformCode + ';return SCENE_ID_TO_SUBREGION_KEY;',
)(Object.fromEntries(Object.values(regions).flatMap(r => r.subregions).map(id => [id, {}])),
  outdoorModule.outdoorMapTransforms, {});
const areas = new Map((await Promise.all(['VL', 'WL'].map(
  key => read(`src/data/map/subregionData/${key}.json`),
))).flat().map(area => [area.id, area]));
const geometry = Object.fromEntries(Object.entries(regions).map(([id, region]) => [id, {
  coordZoom: region.coordZoom,
  subregions: region.subregions,
  areas: region.subregions.map(id => areas.get(id)).filter(Boolean),
}]));
await writeFile(path.join(root,'OEMiOS/Resources/Assets/locator-rules.json'), JSON.stringify({scopes,heights,sceneSubregions,geometry}));
console.log(`Locator rules: 16 scope combinations match Web; ${Object.keys(heights).length} game heights exported.`);

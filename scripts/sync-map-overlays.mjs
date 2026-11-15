import { readFile, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const source = path.resolve(root, '../Atlos/talos/src/data/map');
const read = async name => JSON.parse(await readFile(path.join(source, name), 'utf8'));
const regions = await read('region.json');
const labels = await read('label/labels.json');
const output = {};
for (const [key, code] of Object.entries({ Valley_4: 'VL', Wuling: 'WL', Dijiang: 'DJ', Weekraid_1: 'ES' })) {
  const region = regions[key];
  const divisor = 2 ** region.coordZoom;
  const areas = ['VL', 'WL'].includes(code) ? await read(`subregionData/${code}.json`) : [];
  output[key] = {
    labels: Object.values(labels.regions[code]?.labels ?? {}).map(label => ({ ...label, point: label.point.map(n => n / divisor) })),
    boundaries: areas.filter(area => region.subregions.includes(area.id)).map(area => ({
      id: area.id,
      rings: (area.polygon ?? [[area.bounds[0], [area.bounds[1][0], area.bounds[0][1]], area.bounds[1], [area.bounds[0][0], area.bounds[1][1]]]]).map(ring => ring.map(point => point.map(n => n / divisor)))
    }))
  };
}
await writeFile(path.join(root, 'OEMiOS/Resources/Assets/map-overlays.json'), JSON.stringify(output));

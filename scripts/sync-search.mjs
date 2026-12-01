import {cp,mkdir,readFile} from 'node:fs/promises';
import path from 'node:path';
import {fileURLToPath} from 'node:url';
const root=path.resolve(path.dirname(fileURLToPath(import.meta.url)),'..');
const source=path.resolve(root,'../Atlos/talos/public/search/docs');
const target=path.join(root,'OEMiOS/Resources/Assets/search/docs');
await mkdir(target,{recursive:true});
const index = JSON.parse(await readFile(path.join(source, 'index.json'), 'utf8'));
for (const file of ['index.json', ...index.locales.map(entry => entry.file)]) {
  if (path.basename(file) !== file || !file.endsWith('.json')) throw Error('Invalid search index filename');
  await cp(path.join(source, file), path.join(target, file));
}
await cp(path.resolve(root,"../Atlos/talos/src/data/marker/stats.json"),path.join(target,"../stats.json"));
const docs=JSON.parse(await readFile(path.join(target,'zh-CN.json'),'utf8'));
if(!docs.length || docs.some(row=>!Array.isArray(row)||row.length<12))throw Error('Invalid prebuilt search documents');
console.log(`Copied Web search documents; zh-CN ${docs.length} documents`);

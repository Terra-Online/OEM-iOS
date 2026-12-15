import {mkdtemp,readFile,writeFile,rm,mkdir,copyFile} from 'node:fs/promises';
import path from 'node:path';
import {tmpdir} from 'node:os';
import {fileURLToPath} from 'node:url';
import {execFileSync} from 'node:child_process';
const root=path.resolve(path.dirname(fileURLToPath(import.meta.url)),'..');
const dir=await mkdtemp(path.join(tmpdir(),'oem-progress-contract-'));
try {
 const binary=path.join(dir,'check'),manifest=path.join(dir,'archive.json');
 await writeFile(manifest,JSON.stringify({archiveIndexHash:'ah',archiveIds:['doc']}));
 const source=await readFile(path.join(root,'OEMiOS/Progress/ProgressSync.swift'),'utf8');
 const progress=path.join(dir,'ProgressSync.swift');
 // Swap Network for a controllable monitor so tests can deliver reachability
 // callbacks that were already queued when the preference changed.
 await writeFile(progress,source.replace('import Network\n',''));
 await mkdir(path.join(dir,'Assets'));
 for(const file of ['locator.json','locator-rules.json']){
  await copyFile(path.join(root,'OEMiOS/Resources/Assets',file),path.join(dir,'Assets',file));
 }
 const api=await readFile(path.join(root,'OEMiOS/Shared/OEMAPI.swift'),'utf8');
 const failure=path.join(dir,'Failure.swift');
 await writeFile(failure,'import Foundation\nextension OEMAPI {\n'+api.slice(api.indexOf('    struct Failure:'),api.indexOf('    struct Empty:'))+'}\n');
 const layerFiles=['LayerSceneData','LayerFraming','LayerLocatorTarget','LayerWorldFrame','LayerTrackerCamera','LayerTrackerTerrain'];
 execFileSync('swiftc',['-parse-as-library',progress,failure,'OEMiOS/Locator/LocatorState.swift',
  ...layerFiles.map(name=>'OEMiOS/LayerPreview/'+name+'.swift'),
  'scripts/fixtures/progress-stubs.swift','scripts/fixtures/progress-check.swift','scripts/fixtures/check-binding.swift',
  '-o',binary],{cwd:root,stdio:'inherit'});
 execFileSync(binary,[manifest],{stdio:'inherit'});
} finally {await rm(dir,{recursive:true,force:true});}

import {mkdtemp,writeFile,rm} from 'node:fs/promises';
import path from 'node:path';
import {tmpdir} from 'node:os';
import {fileURLToPath} from 'node:url';
import {execFileSync} from 'node:child_process';
const root=path.resolve(path.dirname(fileURLToPath(import.meta.url)),'..');
const dir=await mkdtemp(path.join(tmpdir(),'oem-progress-contract-'));
try {
 const binary=path.join(dir,'check'),manifest=path.join(dir,'archive.json');
 await writeFile(manifest,JSON.stringify({archiveIndexHash:'ah',archiveIds:['doc']}));
 execFileSync('swiftc',['-parse-as-library',path.join(root,'OEMiOS/Progress/ProgressSync.swift'),path.join(root,'scripts/fixtures/progress-stubs.swift'),path.join(root,'scripts/fixtures/progress-check.swift'),'-o',binary],{stdio:'inherit'});
 execFileSync(binary,[manifest],{stdio:'inherit'});
} finally {await rm(dir,{recursive:true,force:true});}

import {mkdtemp,writeFile,rm,readFile} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import path from 'node:path';
import {fileURLToPath} from 'node:url';
import {execFileSync} from 'node:child_process';
import {createRequire} from 'node:module';
import assert from 'node:assert/strict';
const root=path.resolve(path.dirname(fileURLToPath(import.meta.url)),'..');
const dir=await mkdtemp(path.join(tmpdir(),'oem-search-'));
const queries=['储藏箱','寻觅者','棋手','首墩是一步死棋','坚硬异香石'];
try {
 const keys=['docId','pointId','typeKey','typeMain','title','aliases','binderTokens','binderDisplay','regionKey','subregionId','body','cjk'];
 const rows=JSON.parse(await readFile(path.resolve(root,'../Atlos/talos/public/search/docs/zh-CN.json'),'utf8'));
 const docs=rows.map(row=>Object.fromEntries(keys.map((key,i)=>[key,row[i]])));
 const region = 'Valley_4';
 const subregion = 'VL_1';
 const crates = docs.filter(doc => doc.typeKey === 'crate_i');
 const regionalCrates = crates.filter(doc => doc.regionKey === region);
 const subregionalCrates = regionalCrates.filter(doc => doc.subregionId === subregion);
 await writeFile(path.join(dir,'Check.swift'),`import Foundation
 @main struct Check {static func main() async throws {
 let index=SearchIndex(directory:URL(fileURLWithPath:CommandLine.arguments[1]))
 var output:[String:[String]]=[:]
 for query in ["储藏箱","寻觅者","棋手","首墩是一步死棋","坚硬异香石"] {
 let rows=try await index.search(query,locale:"zh-CN",region:"${region}",subregion:"${subregion}")
 output[query]=rows.map(\\.id)
 if query=="储藏箱" {
     precondition(rows.contains { $0.id == "crate_i" && $0.world == ${crates.length}
         && $0.main == ${regionalCrates.length} && $0.sub == ${subregionalCrates.length} },
         "Search scope counts must match the Web documents")
 }
 }
 let id=try await index.search("23400250001",locale:"zh-CN",region:"Valley_4",subregion:nil)
 precondition(id.count==1 && id[0].pointID=="23400250001")
 let empty=try await index.search("zzzzzznoresult",locale:"zh-CN",region:"Valley_4",subregion:nil);precondition(empty.isEmpty)
 precondition(SearchIndex.normalize("ＣＲＡＴＥ—Ｉ")=="crate i")
 let task=Task{try await index.search("储藏箱",locale:"zh-CN",region:"Wuling",subregion:nil)};task.cancel()
 do{_=try await task.value;preconditionFailure("Cancellation ignored")}catch is CancellationError{}
 print(String(data:try JSONEncoder().encode(output),encoding:.utf8)!)
 }}
 `);
 execFileSync('swiftc',['-parse-as-library',path.join(root,'OEMiOS/Map/SearchIndex.swift'),path.join(dir,'Check.swift'),'-o',path.join(dir,'check')],{stdio:'inherit'});
 const appResults=JSON.parse(execFileSync(path.join(dir,'check'),[path.join(root,'OEMiOS/Resources/Assets/search/docs')],{encoding:'utf8'}));
 const {create,insertMultiple,search}=createRequire(path.resolve(root,'../Atlos/talos/package.json'))('@orama/orama');
 const db=await create({schema:Object.fromEntries(keys.map(k=>[k,'string']))});await insertMultiple(db,docs,600);
 for(const q of queries){
  const found=await search(db,{term:q,properties:['typeKey','title','aliases','binderTokens','body'],limit:2400,tolerance:0});
  const primary=found.hits.map(x=>x.document).filter(d=>[d.title,d.aliases,d.binderTokens,d.body].join('\n').includes(q));
  const supplement=docs.filter(d=>[d.typeKey,d.title,d.aliases,d.binderTokens,d.body].join('\n').includes(q));
  const expected=[...new Set([...primary,...supplement].map(x=>x.typeKey))].sort();
  assert.deepEqual([...appResults[q]].sort(),expected,`Web Orama+CJK supplement group set: ${q}`);
 }
 console.log('Search passed: Web Orama/CJK group sets, scope counts, exact ID, normalization, empty and cancellation');
}finally{await rm(dir,{recursive:true,force:true});}

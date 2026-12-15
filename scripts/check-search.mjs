import {mkdir,mkdtemp,writeFile,rm,readFile} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import path from 'node:path';
import {fileURLToPath} from 'node:url';
import {execFileSync} from 'node:child_process';
import {createRequire} from 'node:module';
import assert from 'node:assert/strict';
const root=path.resolve(path.dirname(fileURLToPath(import.meta.url)),'..');
const dir=await mkdtemp(path.join(tmpdir(),'oem-search-'));
const queries=['储藏箱','寻觅者','棋手','首墩是一步死棋','坚硬异香石','什么声音'];
try {
 const keys=['docId','pointId','typeKey','typeMain','title','aliases','binderTokens','binderDisplay','regionKey','subregionId','body','cjk'];
 const webDocs = path.resolve(root, '../Atlos/talos/public/search/docs');
 const manifest = JSON.parse(await readFile(path.join(webDocs, 'index.json'), 'utf8'));
 const localized = manifest.locales.find(entry => entry.locale === 'zh-CN');
 assert.deepEqual(localized.fields, keys);
 const columnar = JSON.parse(await readFile(path.join(webDocs, localized.file), 'utf8'));
 assert.equal(columnar.v, 2);
 const rows = Array.from({ length: columnar.n }, (_, index) =>
   columnar.c.map(column => Array.isArray(column) ? column[index] : column.d[column.i[index]]));
 const docs=rows.map(row=>Object.fromEntries(keys.map((key,i)=>[key,row[i]])));
 const region = 'Valley_4';
 const subregion = 'VL_1';
 const crates = docs.filter(doc => doc.typeKey === 'crate_i');
 const regionalCrates = crates.filter(doc => doc.regionKey === region);
 const subregionalCrates = regionalCrates.filter(doc => doc.subregionId === subregion);
 // Repeated text need not be contiguous, and a single type can have different bodies.
 const fixture = path.join(dir, 'docs');
 await mkdir(fixture);
 await writeFile(path.join(dir, 'stats.json'), JSON.stringify({world:{}, region:{}, subregion:{}}));
 const row = (id, type, title, region, subregion, body = '', binder = '', alias = '') =>
   [id, id, type, 'collection', title, alias, '', binder, region, subregion, body, ''];
 const samples = [
   row('01', 'first', 'Crystal', 'Valley_4', 'VL_1'),
   row('02', 'second', 'Crystal', 'Wuling', 'WL_2'),
   row('03', 'first', 'Crystal', 'Wuling', 'WL_1'),
   row('04', 'second', 'Crystal', 'Valley_4', 'VL_2'),
   row('05', 'first', 'Crystal', 'Dijiang', 'DJ_1', 'Crystal\nHidden passage', 'Passage'),
   row('06', 'archive', 'Log', 'Weekraid_1', 'ES_1',
       'Log\n<@nar.enter><img src="files/images/map" /><i><span class="keyword">Signal</span></i><del>!</del> <무공전>'),
   row('07', 'plain', 'Note', 'Valley_4', 'VL_1', 'A keyword'),
   ...Array.from({length:1200}, (_, i) => row(String(i + 100), 'common', 'Ocean', 'Valley_4', 'VL_1')),
   row('9998', 'past-limit', 'Ocean', 'Valley_4', 'VL_1'),
   row('9999', 'priority', 'Water', 'Valley_4', 'VL_1', '', '', 'ocean'),
 ];
 await writeFile(path.join(fixture, 'legacy.json'), JSON.stringify(samples));
 await writeFile(path.join(fixture, 'columnar.json'), JSON.stringify({
   v: 2, n: samples.length, c: keys.map((_, column) => samples.map(row => row[column])),
 }));
 await writeFile(path.join(dir,'Check.swift'),`import Foundation
 @main struct Check {static func main() async throws {
 let index=SearchIndex(directory:URL(fileURLWithPath:CommandLine.arguments[1]))
 var output:[String:[String]]=[:]
 for query in ${JSON.stringify(queries)} {
 let rows=try await index.search(query,locale:"zh-CN",region:"${region}",subregion:"${subregion}")
 output[query]=rows.map(\\.id)
 if query=="储藏箱" {
     precondition(rows.contains { $0.id == "crate_i" && $0.world == ${crates.length}
         && $0.main == ${regionalCrates.length} && $0.sub == ${subregionalCrates.length} },
         "Search scope counts must match the Web documents")
 }
 if query=="什么声音" {
     precondition(rows.first { $0.id == "nar_media_map01_117_1" }?.snippet == "...不幸的干员 什么声音？ 警惕的干...")
 }
 }
 let raid=try await index.search("26800020291",locale:"zh-CN",region:"Valley_4",subregion:nil)
 precondition(raid.count == 1 && raid[0].pointRegion == "Weekraid_1" && raid[0].regions.isEmpty && raid[0].subregions == ["ES_1"])
 let gameTitle = "储藏箱\u{b7}低级"
 let named=try await index.search(gameTitle, locale:"zh-CN",region:"Valley_4",subregion:nil)
 precondition(named.contains { $0.id == "crate_i" && $0.title == gameTitle })
 let rams=try await index.search("大角天使",locale:"zh-CN",region:"Valley_4",subregion:nil)
 precondition(rams.contains { $0.id == "ram" && $0.pointRegion == nil && $0.regions == ["Valley_4"] })
 let id=try await index.search("23400250001",locale:"zh-CN",region:"Valley_4",subregion:nil)
 precondition(id.count==1 && id[0].pointID=="23400250001")
 let empty=try await index.search("zzzzzznoresult",locale:"zh-CN",region:"Valley_4",subregion:nil);precondition(empty.isEmpty)
 precondition(SearchIndex.normalize("ＣＲＡＴＥ—Ｉ")=="crate i")
 let task=Task{try await index.search("储藏箱",locale:"zh-CN",region:"Wuling",subregion:nil)};task.cancel()
 do{_=try await task.value;preconditionFailure("Cancellation ignored")}catch is CancellationError{}
 let synthetic = SearchIndex(directory: URL(fileURLWithPath: CommandLine.arguments[2]))
 for locale in ["legacy", "columnar"] {
   func find(_ text: String) async throws -> [SearchIndex.Result] {
     try await synthetic.search(text, locale: locale, region: "Valley_4", subregion: "VL_1")
   }
   for query in ["Ｃｒｙｓｔａｌ", "cristal", "cryystal", "crytal"] {
     let rows = try await find(query)
     precondition(rows.map(\\.id) == ["first", "second"] && rows[0].pointID == nil)
     precondition(rows[0].regions == ["Valley_4", "Wuling", "Dijiang"] && rows[0].subregions == ["VL_1", "WL_1", "DJ_1"])
   }
   let unique = try await find("passage")
   precondition(unique.count == 1 && unique[0].pointID == "05" && unique[0].binderMatched && unique[0].snippet == "Hidden passage")
   let archive = try await find("signal")
   precondition(archive.first?.snippet == "Signal! <무공전>")
   let metadata = try await find("keyword")
   precondition(metadata.map(\\.id) == ["archive", "plain"] && metadata.map(\\.snippet) == ["", "A keyword"])
   let capped = try await find("ocean")
   precondition(capped.map(\\.id) == ["priority", "common"] && capped[1].pointID == nil)
   let exact = try await find("9998")
   precondition(exact.count == 1 && exact[0].pointID == "9998")
 }
 print(String(data:try JSONEncoder().encode(output),encoding:.utf8)!)
 }}
 `);
 execFileSync('swiftc',['-parse-as-library',path.join(root,'OEMiOS/Map/SearchIndex.swift'),path.join(dir,'Check.swift'),'-o',path.join(dir,'check')],{stdio:'inherit'});
 const appResults=JSON.parse(execFileSync(path.join(dir,'check'),[path.join(root,'OEMiOS/Resources/Assets/search/docs'), fixture],{encoding:'utf8'}));
 const {create,insertMultiple,search}=createRequire(path.resolve(root,'../Atlos/talos/package.json'))('@orama/orama');
 const db=await create({schema:Object.fromEntries(keys.map(k=>[k,'string']))});await insertMultiple(db,docs,600);
 for(const q of queries){
  const found=await search(db,{term:q,properties:['typeKey','title','aliases','binderTokens','body'],limit:2400,tolerance:0});
  const primary=found.hits.map(x=>x.document).filter(d=>[d.title,d.aliases,d.binderTokens,d.body].join('\n').includes(q));
  const supplement=docs.filter(d=>[d.typeKey,d.title,d.aliases,d.binderTokens,d.body].join('\n').includes(q));
  const expected=[...new Set([...primary,...supplement].map(x=>x.typeKey))].sort();
  assert.deepEqual([...appResults[q]].sort(),expected,`Web Orama+CJK supplement group set: ${q}`);
 }
 console.log('Search passed: Web Orama/CJK group sets, scope counts, exact ID, point regions, archive snippets, normalization, empty, cancellation, legacy and columnar ranking and limit');
}finally{await rm(dir,{recursive:true,force:true});}

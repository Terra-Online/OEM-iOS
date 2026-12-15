// Reference encodings/decodings come from the real Atlos filterCodec.ts.
// This harness never reimplements its key indexing or hash algorithm.
import { readFile, writeFile, mkdtemp, rm } from 'node:fs/promises';
import { execFileSync } from 'node:child_process';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import assert from 'node:assert/strict';
import { associations } from './prepare-app-links.mjs';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const web = path.resolve(root, '../Atlos/talos');
const directory = await mkdtemp(path.join(tmpdir(), 'oem-app-links-'));
try {
  const typeCatalog = JSON.parse(await readFile(path.join(web, 'src/data/marker/type.json'), 'utf8'));
  const stats = JSON.parse(await readFile(path.join(web, 'src/data/marker/stats.json'), 'utf8'));
  const typeDictionary = Object.fromEntries(Object.entries(typeCatalog).filter(([key]) => stats.world[key] > 0));
  const types = Object.keys(typeDictionary);
  const catalog = JSON.parse(await readFile(path.join(root, 'OEMiOS/Resources/Assets/catalog.json'), 'utf8'));
  const appID = 'TESTID1234.com.terraonline.oemios';
  const entitlements = JSON.parse(execFileSync('plutil', ['-convert', 'json', '-o', '-',
    path.join(root, 'OEMiOS/OEMiOS.entitlements')]));
  assert.throws(() => associations(entitlements, catalog), /identifier/);
  assert.throws(() => associations({ 'application-identifier': appID }, catalog), /Missing signed/);
  const files = associations({ ...entitlements, 'application-identifier': appID }, catalog);
  assert.deepEqual(Object.keys(files).sort(), ['oem.re', 'opendfieldmap.cn', 'opendfieldmap.org']);
  const initials = new Set(Object.values(catalog.points).flat().map(p => p.token?.[0]).filter(Boolean));
  for (const [host, file] of Object.entries(files)) {
    const [{ appIDs, components }] = file.applinks.details;
    assert.deepEqual(appIDs, [appID]);
    for (const initial of initials) {
      assert(components.some(rule => rule['/'] === '/' + initial + '??????'));
    }
    assert(components.some(rule => rule['/'] === '/' && rule['?']?.p === '?*'));
    assert(!components.some(rule => rule['/'] === '/*' || (rule['/'] === '/' && !rule['?'])));
    assert.equal(components.some(rule => rule['?']?.token), host !== 'oem.re');
  }
  if (JSON.stringify(catalog.routingTypes) !== JSON.stringify(types)) throw new Error('routingTypes must match the active Web dictionary and its insertion order');
  const referenceSource = (await readFile(path.join(web, 'src/services/routing/filterCodec.ts'), 'utf8'))
    .replace("import { MARKER_TYPE_DICT } from '@/data/marker';", `const MARKER_TYPE_DICT = ${JSON.stringify(typeDictionary)};`);
  const referencePath = path.join(directory, 'filterCodec.ts');
  await writeFile(referencePath, referenceSource);
  const { getFilterParamValue, decompressFilter } = await import(pathToFileURL(referencePath));
  const { encodePointIdToken } = await import(pathToFileURL(path.join(web, 'src/services/routing/pointToken.ts')));
  const filters = types.map(key => ({ value: getFilterParamValue([key]), expected: [key] }));
  for (let index = 0; index < types.length; index += 19) {
    const keys = types.slice(index, index + 19).reverse();
    const value = getFilterParamValue([...keys, ...keys]);
    filters.push({ value, expected: decompressFilter(value) });
  }
  filters.push({ value: getFilterParamValue(types), expected: decompressFilter(getFilterParamValue(types)) });
  filters.push({ value: 'crate_i, crate_ii,crate_i,unknown_type', expected: ['crate_i', 'crate_ii'] });
  filters.push({ value: '', expected: [] });
  // Legacy packets with a single 11-bit position; the source decoder decides
  // which positions correspond to actual keys (including hash collisions).
  const legacyPositions = [];
  for (let value = 0; value < 2048; value++) {
    const encoded = Buffer.from([value & 255, value >> 8]).toString('base64url');
    const expected = decompressFilter(encoded);
    if (expected.length) { legacyPositions.push(value); filters.push({ value: encoded, expected }); }
  }
  // A wire-level multi-position packet; expected keys still come only from Atlos.
  if (legacyPositions.length >= 3) {
    const positions = legacyPositions.slice(0, 3);
    const bits = [];
    const pushBits = (value, count) => { for (let bit = 0; bit < count; bit++) bits.push((value >> bit) & 1); };
    pushBits(positions[0], 11);
    for (let index = 1; index < positions.length; index++) {
      const delta = positions[index] - positions[index - 1];
      const length = Math.ceil(Math.log2(delta + 1));
      pushBits(length, 4); pushBits(delta, length);
    }
    const bytes = Buffer.alloc(Math.ceil(bits.length / 8));
    bits.forEach((bit, index) => { bytes[index >> 3] |= bit << (index & 7); });
    const encoded = bytes.toString('base64url');
    filters.push({ value: encoded, expected: decompressFilter(encoded) });
  }
  const points = Object.entries(catalog.points).flatMap(([region, values]) => values.map(point => ({ ...point, region })));
  for (const point of points) if (point.token !== encodePointIdToken(point.id)) throw new Error(`Stale bundled token: ${point.id}`);
  const mapSource = await readFile(path.join(root, 'OEMiOS/Map/MapState.swift'), 'utf8');
  const model = mapSource.slice(mapSource.indexOf('struct Catalog:'), mapSource.indexOf('\nenum AppPanel:'));
  const routeSource = await readFile(path.join(root, 'OEMiOS/App/Routing.swift'), 'utf8');
  const routing = routeSource.slice(0, routeSource.indexOf('extension MapState')) + routeSource.slice(routeSource.indexOf('enum AppLink {'));
  const fixture = path.join(directory, 'filters.json');
  await writeFile(fixture, JSON.stringify(filters));
  const source = path.join(directory, 'check.swift');
  const binary = path.join(directory, 'check');
  await writeFile(source, 'import Foundation\n' + model + routing + String.raw`
struct FilterCase: Decodable { let value: String; let expected: [String] }
let decoder = JSONDecoder()
let catalogURL = URL(fileURLWithPath: CommandLine.arguments[1])
let catalogData = try Data(contentsOf: catalogURL)
let catalog = try decoder.decode(Catalog.self, from: catalogData)
let cases = try decoder.decode([FilterCase].self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2])))
func resolve(_ raw: String, catalog: Catalog = catalog) -> AppLink.Destination? { AppLink.resolve(URL(string: raw)!, catalog: catalog, defaultRegion: "Valley_4") }
for test in cases {
    var url = URLComponents(string: "https://oem.re/?r=VL")!
    url.queryItems?.append(URLQueryItem(name: "f", value: test.value))
    let result = AppLink.resolve(url.url!, catalog: catalog, defaultRegion: "Valley_4")
    precondition(result?.filters == test.expected, "Filter mismatch: \(test.value.prefix(70)), expected \(test.expected)")
}
var count = 0
for (region, points) in catalog.points {
    for point in points {
        guard let token = point.token, let result = resolve("https://oem.re/" + token), case .point(let id, let resolvedRegion, _, _) = result.target else { preconditionFailure("Token failed") }
        precondition(id == point.id && resolvedRegion == region)
        count += 1
    }
}
let sample = catalog.points["Valley_4"]!.first!
let token = sample.token!
for raw in ["https://opendfieldmap.org/map?x=\(token)", "http://opendfieldmap.cn/?p=\(sample.id)", "com.terraonline.oemios://map?x=\(token)"] {
    guard let result = resolve(raw), case .point(let id, _, _, _) = result.target else { preconditionFailure("Official point link failed") }
    precondition(id == sample.id)
}
guard let image = resolve("https://oem.re/\(token)?imageId=image_1&l=hk"), case .point(_, _, _, let imageTarget) = image.target else { preconditionFailure("Image link failed") }
precondition(imageTarget == ContentTarget(kind:.image, id:"image_1") && image.language == "zh-HK")
guard let comment = resolve("https://oem.re/?p=\(sample.id)&commentId=comment-1"), case .point(_, _, _, let commentTarget) = comment.target else { preconditionFailure("Comment link failed") }
precondition(commentTarget?.kind == .comment && commentTarget?.id == "comment-1")
guard let location = resolve("https://oem.re/?r=WL&c=-123.45679,456.12346&z=2.67"), case .location(let region, let lat, let lng, let zoom) = location.target else { preconditionFailure("Location failed") }
precondition(region == "Wuling" && lat == -123.45679 && lng == 456.12346 && zoom == 2.67)
guard let subregion = sample.subregion, let result = resolve("https://opendfieldmap.org/?s=\(subregion)"), case .region(let owner, let sub) = result.target else { preconditionFailure("Subregion failed") }
precondition(owner == "Valley_4" && sub == subregion)

let invalid = [
 "https://evil.example/\(token)", "https://opendfieldmap.org.evil.example/\(token)",
 "https://attacker@opendfieldmap.org/\(token)", "https://oem.re:8080/\(token)",
 "file:///\(token)", "ftp://oem.re/\(token)", "com.terraonline.oemios://evil/\(token)",
 "https://oem.re/?x=\(token)&x=\(token)", "https://oem.re/?r=VL&r=WL",
 "https://oem.re/?p=\(sample.id)&commentId=a&commentId=b", "https://oem.re/\(token)?imageId=a&commentId=b",
 "https://oem.re/\(token)?commentId=../other", "https://oem.re/?commentId=orphan",
 "https://oem.re/?x=unknown", "https://oem.re/?p=missing", "https://oem.re/?r=unknown",
 "https://oem.re/?r=WL&c=1", "https://oem.re/?r=WL&c=NaN,2", "https://oem.re/?r=WL&c=1,Infinity",
 "https://oem.re/?r=WL&c=1,", "https://oem.re/?r=WL&c=1,2&z=Infinity", "https://oem.re/?c=1,2",
 "https://oem.re/?r=WL&c=1,2&c=3,4", "https://oem.re/?r=VL&f=~~not-valid-base64",
 "https://oem.re/?r=VL&f=~99999999999999999999999999999",
]
for raw in invalid { precondition(resolve(raw) == nil, "Unsafe/malformed link accepted: \(raw)") }
for raw in ["https://opendfieldmap.org/?token=reset", "https://opendfieldmap.cn/reset-password?token=reset", "com.terraonline.oemios://auth/reset?token=reset"] { precondition(AppLink.passwordResetToken(raw) == "reset") }
for raw in ["https://evil.example/?token=reset", "https://oem.re/?token=reset", "https://opendfieldmap.org/docs?token=reset", "https://opendfieldmap.org/?token=a&token=b", "com.terraonline.oemios://auth/callback?token=reset", "https://opendfieldmap.org/?token=%0A", "https://opendfieldmap.org/#token=reset"] { precondition(AppLink.passwordResetToken(raw) == nil) }

var oldData = try JSONSerialization.jsonObject(with: catalogData) as! [String: Any]
oldData.removeValue(forKey: "routingTypes")
let oldCatalog = try decoder.decode(Catalog.self, from: JSONSerialization.data(withJSONObject: oldData))
precondition(resolve("https://oem.re/?f=crate_i", catalog:oldCatalog)?.filters == ["crate_i"])
precondition(resolve("https://oem.re/?f=~0", catalog:oldCatalog) == nil, "Old bundles guessed an incompatible filter index")
print("Passed \(count) bundled/source tokens, \(cases.count) real Web codec fixtures, official/app routes, reset trust, malformed/duplicate params and old-bundle fallback")
`);
  execFileSync('swiftc', ['-O', source, '-o', binary], { stdio: 'inherit' });
  execFileSync(binary, [path.join(root, 'OEMiOS/Resources/Assets/catalog.json'), fixture], { stdio: 'inherit', timeout: 120000 });
} finally { await rm(directory, { recursive: true, force: true }); }

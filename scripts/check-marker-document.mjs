// Compile the production FileDocument with a standalone contract harness.
// Keeping the private declaration in the same translation unit avoids exporting
// implementation details just for tests; all temporary files stay outside the repo.
import { readFile, mkdtemp, writeFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { execFileSync } from 'node:child_process';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const source = await readFile(path.join(root, 'OEMiOS/Views/AppPanels.swift'), 'utf8');
const begin = source.indexOf('private struct MarkerDocument:');
const end = source.indexOf('private struct SupportPanel:', begin);
if (begin < 0 || end < 0) throw new Error('MarkerDocument source boundary changed');
const directory = await mkdtemp(path.join(tmpdir(), 'oem-document-contract-'));
try {
  const harness = `
import SwiftUI
import UniformTypeIdentifiers
import CoreFoundation
${source.slice(begin, end)}
@main struct Check {
    static func main() throws {
        let document = MarkerDocument(collected: ["collected", "unknown-cloud-id"], filters: ["crate_i"], highlighted: ["highlighted"])
        let data = try document.encodedData()
        let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        precondition(json["version"] as? Int == 3)
        precondition(Set(json["activePoints"] as! [String]) == ["collected", "unknown-cloud-id"])
        precondition(json["selectedPoints"] as! [String] == ["highlighted"], "Highlighted and collected must not share the export field")
        let roundTrip = try MarkerDocument(data: data)
        precondition(roundTrip.collected == document.collected && roundTrip.highlighted == document.highlighted)
        precondition(roundTrip.filters == document.filters)
        let legacy = try MarkerDocument(data: Data(#"{"version":2,"activePoints":[],"selectedPoints":[123,"456"],"filter":["crate_i"]}"#.utf8))
        precondition(legacy.collected == ["123", "456"], "Web legacy recovery must be retained")
        precondition(legacy.highlighted == ["123", "456"])
        for invalid in [#"{"version":3,"activePoints":[true],"selectedPoints":[],"filter":[]}"#, #"{"version":3,"activePoints":[],"filter":[]}"#] {
            do { _ = try MarkerDocument(data: Data(invalid.utf8)); preconditionFailure("Invalid import accepted") }
            catch {}
        }
        print("MarkerDocument export/import contracts passed")
    }
}
`;
  const file = path.join(directory, 'Check.swift');
  const binary = path.join(directory, 'check');
  await writeFile(file, harness);
  execFileSync('swiftc', ['-parse-as-library', file, '-o', binary], { stdio: 'inherit' });
  execFileSync(binary, [], { stdio: 'inherit' });
} finally {
  await rm(directory, { recursive: true, force: true });
}

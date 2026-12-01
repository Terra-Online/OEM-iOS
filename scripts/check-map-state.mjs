import { readFile, writeFile, mkdtemp, rm } from 'node:fs/promises';
import { execFileSync } from 'node:child_process';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const dir = await mkdtemp(path.join(tmpdir(), 'oem-map-state-'));
try {
  // The state and catalog are production code; only unrelated UI dependencies
  // are substituted so persistence checks run without launching the app.
  const source = (await readFile(path.join(root, 'OEMiOS/Map/MapState.swift'), 'utf8')).split('\nstruct Localization:')[0];
  await writeFile(path.join(dir, 'State.swift'), source + `
struct MarkerTarget {}
struct MapCoverage { var maximumScale: CGFloat = 1; static func load(region: String, source: String, layer: String) -> Self { Self() } }
extension MapState { struct Messages { let game: [String:String] = [:] }; var messages: Messages { Messages() } }
`);
  const binary = path.join(dir, 'check');
  execFileSync('swiftc', ['-O', '-parse-as-library', path.join(dir, 'State.swift'), path.join(root, 'scripts/check-marker-state.swift'), '-o', binary], { stdio: 'inherit' });
  execFileSync(binary, [path.join(root, 'OEMiOS/Resources/Assets/catalog.json')], { stdio: 'inherit' });
} finally { await rm(dir, { recursive: true, force: true }); }

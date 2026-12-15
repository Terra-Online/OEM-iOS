import { execFileSync } from 'node:child_process';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = fileURLToPath(new URL('../', import.meta.url));
const temporary = mkdtempSync(path.join(tmpdir(), 'oem-layer-locator-'));
try {
  const golden = path.join(temporary, 'web-golden.json');
  execFileSync(process.execPath, ['scripts/fixtures/layer-locator-web-golden.mjs', golden], { cwd: root, stdio: 'inherit' });
  const binary = path.join(temporary, 'verify');
  execFileSync('swiftc', ['-o', binary,
    'OEMiOS/LayerPreview/LayerSceneData.swift',
    'OEMiOS/LayerPreview/LayerFraming.swift',
    'OEMiOS/LayerPreview/LayerLocatorTarget.swift',
    'OEMiOS/LayerPreview/LayerWorldFrame.swift',
    'OEMiOS/LayerPreview/LayerTrackerCamera.swift',
    'OEMiOS/LayerPreview/LayerTrackerTerrain.swift',
    'scripts/fixtures/check-layer-locator.swift',
  ], { cwd: root, stdio: 'inherit' });
  execFileSync(binary, [golden], { cwd: root, stdio: 'inherit' });
} finally {
  rmSync(temporary, { recursive: true, force: true });
}

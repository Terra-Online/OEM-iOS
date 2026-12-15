import { execFileSync } from 'node:child_process';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = fileURLToPath(new URL('../', import.meta.url));
const temporary = mkdtempSync(path.join(tmpdir(), 'oem-layer-surfaces-'));
try {
  const binary = path.join(temporary, 'verify');
  execFileSync('swiftc', ['-O', '-o', binary,
    'OEMiOS/LayerPreview/LayerContactAO.swift',
    'OEMiOS/LayerPreview/LayerLocatorTarget.swift',
    'OEMiOS/LayerPreview/LayerSceneData.swift',
    'OEMiOS/LayerPreview/LayerTrackerCamera.swift',
    'OEMiOS/LayerPreview/LayerTrackerTerrain.swift',
    'OEMiOS/LayerPreview/LayerWorldFrame.swift',
    'OEMiOS/LayerPreview/LayerSurface.swift',
    'scripts/fixtures/check-layer-surfaces.swift',
  ], { cwd: root, stdio: 'inherit' });
  execFileSync(binary, ['OEMiOS/LayerPreview/LayerGraphics.metal', 'OEMiOS/Resources/Assets/layers', temporary], { cwd: root, stdio: 'inherit' });
} finally {
  rmSync(temporary, { recursive: true, force: true });
}

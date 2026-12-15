import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdir, mkdtemp, readFile, readdir, rm, writeFile } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { withDialWeb } from './dial-web-mount.mjs';
import { dialRegions, exportLayerDioramas, sha256 } from './sync-layer-dioramas.mjs';

const root = fileURLToPath(new URL('../', import.meta.url));
const app = path.resolve(root, '../Atlos/talos/apps/layers');
const assets = path.join(root, 'OEMiOS/Resources/Assets/layers');
const world = JSON.parse(await readFile(path.join(app, 'public/regions/world.json')));
const suites = (await readdir(path.join(app, 'test'))).filter(name => /^dial.*[.]test[.]ts$/.test(name));
function run(command, args, cwd = root) {
  const result = spawnSync(command, args, { cwd, stdio: 'inherit' });
  assert.ifError(result.error);
  assert.equal(result.status, 0, `${command} exited with ${result.status ?? result.signal}`);
}
run(process.execPath, ['--import', './test/styleTokens.ts', '--test', ...suites.map(name => 'test/' + name)], app);

const cameraFixtures = {};
const temp = await mkdtemp(path.join(os.tmpdir(), 'oem-dial-check-'));
const json = async (directory, name) => JSON.parse(await readFile(path.join(directory, name)));
async function digests(directory, prefix = '') {
  const values = {};
  for (const entry of await readdir(directory, { withFileTypes: true })) {
    if (!entry.name.startsWith('dial-') && !prefix) continue;
    const file = path.join(directory, entry.name);
    if (entry.isDirectory()) Object.assign(values, await digests(file, prefix + entry.name + '/'));
    else values[prefix + entry.name] = sha256(await readFile(file));
  }
  return values;
}

async function compareMount(directory, region, THREE, mount) {
  const pack = await json(directory, 'dial-' + region + '.json');
  const mounted = await mount(world, region);
  try {
    const nodes = [];
    const objects = new Map();
    mounted.scene.updateMatrixWorld(true);
    function visit(object, parent, visible, order) {
      if (object.isGroup) order = object.renderOrder;
      const [actual] = pack.nodes.slice(nodes.length, nodes.length + 1);
      visible &&= object.visible;
      assert.deepEqual([actual.name, actual.parent, actual.enabled, actual.visible, actual.renderOrder, actual.groupOrder],
        [object.name, parent, object.visible, visible, object.renderOrder, order], region + '/' + object.name);
      const id = nodes.push(object) - 1;
      objects.set(object.id, actual.order);
      assert.deepEqual(actual.matrix, object.matrixWorld.toArray().map(value => value || 0));
      if (object.isMesh) {
        const { geometry, material } = object;
        const mesh = pack.meshes[actual.mesh];
        assert.equal(mesh.vertexCount, geometry.attributes.position.count);
        assert.equal(mesh.indexCount, geometry.index.count);
        assert.deepEqual(actual.normalMatrix, new THREE.Matrix3().getNormalMatrix(object.matrixWorld).toArray().map(value => value || 0));
        assert.equal(actual.negativeDeterminant, object.matrixWorld.determinant() < 0);
        const expected = Array.isArray(material) ? geometry.groups :
          [{ start: 0, count: geometry.index.count, materialIndex: 0 }];
        assert.equal(actual.slots.length, expected.length);
        for (const [i, { start, count, materialIndex }] of expected.entries()) {
          const slot = actual.slots[i], mat = Array.isArray(material) ? material[materialIndex] : material;
          const saved = pack.materials[slot.material];
          assert.deepEqual([slot.start, slot.count], [start, count]);
          for (const key of ['name', 'visible', 'side', 'blending', 'transparent', 'depthWrite', 'depthTest', 'depthFunc']) {
            assert.equal(saved[key], mat[key], object.name + '/' + key);
          }
          assert.equal(saved.itemOrder, mat.userData.itemOrder);
          assert.deepEqual(saved.defines, Object.keys(mat.defines ?? {}));
        }
      }
      for (const child of object.children) visit(child, id, visible, order);
    }
    visit(mounted.picking.panel, -1, true, 0);
    assert.equal(pack.nodes.length, nodes.length);
    assert.deepEqual([...objects].sort(([a], [b]) => a - b).map(([, order]) => order), nodes.map((_, i) => i));
    assert.deepEqual(pack.areas.filter(area => area.native).map(area => area.subregion), [...mounted.native]);
    assert.equal(pack.areas.length, mounted.labels.length);
    cameraFixtures[region] = [];
    for (const [width, height] of [[874, 402], [402, 874]]) {
      const { labels, camera, view } = mounted.resize(width, height);
      cameraFixtures[region].push({ width, height, center: view.center, size: view.size, labels });
      for (const area of pack.areas) {
        const label = labels.find(label => label.subregion === area.subregion);
        const projected = new THREE.Vector3(...area.anchor).project(camera);
        assert.ok(Math.abs((1 + projected.x) * width / 2 - label.x) < 1e-6 &&
          Math.abs((1 - projected.y) * height / 2 - label.y) < 1e-6, region + '/' + area.subregion);
        assert.equal(Math.abs(projected.z) < 1, label.inDepthRange);
      }
    }
    assert.equal(pack.metrics.meshes, { Valley_4: 46, Wuling: 84, Weekraid_1: 15, Dijiang: 9 }[region]);
    if (region === 'Wuling') {
      assert.equal(pack.authored.initialMaterials.length, 59);
      assert.equal(Object.keys(pack.authored.neutralTracks).length, 12);
      assert.equal(pack.authored.hoverTracks.length, 6);
      assert.equal(pack.nodes.filter(node => /^fog\d+$/.test(node.name) && !node.visible).length, 5);
      assert.ok(pack.materials.some(material => material.shader === 'vfx' && material.visible));
    }
    if (region === 'Dijiang') {
      const hull = pack.meshes[pack.nodes.find(node => node.name === 'DijiangHull').mesh];
      assert.deepEqual([hull.vertexCount, hull.indexCount], [14361, 88131]);
    }
    console.log(region, JSON.stringify(pack.metrics), pack.bytes + ' geometry bytes');
  } finally {
    mounted.dispose();
  }
}

try {
  const first = path.join(temp, 'first'), second = path.join(temp, 'second');
  await exportLayerDioramas(app, first, world);
  await exportLayerDioramas(app, second, world);
  const hashes = await digests(first);
  assert.deepEqual(hashes, await digests(second), 'dial export determinism');
  assert.deepEqual(hashes, await digests(assets), 'bundled dial assets match the current exporter');
  console.log('Deterministic export and bundle match for ' + Object.keys(hashes).length + ' files.');
  await withDialWeb(app, async ({ THREE, mount }) => {
    for (const region of dialRegions) await compareMount(first, region, THREE, mount);
  });

  const valley = await json(path.join(app, 'public/dial/assets'), 'atlos-valley.json');
  const missing = 'map01_lv007';
  valley.scene.bundles = valley.scene.bundles.filter(bundle => !bundle.rootName.startsWith(missing + '_'));
  const fallback = path.join(temp, 'fallback');
  await exportLayerDioramas(app, fallback, world, { overrides: { 'atlos-valley.json': valley } });
  const supplemental = await json(fallback, 'dial-Valley_4.json');
  const area = supplemental.areas.find(area => area.level === missing);
  assert.equal(area.native, false);
  assert.ok(supplemental.nodes.some(node => node.pick === area.subregion));
  await withDialWeb(app, async ({ mount }) => {
    const legacy = await mount(world, 'Wuling');
    try {
      assert.equal(legacy.target.texture.type, 1009); // UnsignedByteType in the null VFS fallback.
      assert.ok(legacy.native.size > 0);
      assert.ok(legacy.picking.panel.getObjectByName('Region02(Clone)').visible);
    } finally {
      legacy.dispose();
    }
    const relief = await mount(world, 'Valley_4');
    try {
      assert.equal(relief.native.size, 0);
      assert.equal(relief.labels.length, 6);
    } finally {
      relief.dispose();
    }
  }, { overrides: { 'atlos-wuling.json': null, 'atlos-valley.json': null } });
  console.log('Missing native area exports relief. Null VFS catalogs mount the Web legacy or relief path.');

  const index = await json(assets, 'index.json');
  const geometry = await readFile(path.join(assets, 'geometry.bin'));
  assert.equal(index.version, 2);
  assert.equal(index.geometryBytes, geometry.length);
  for (const entry of [...index.destinations, ...index.interiors]) {
    const scene = await json(assets, entry.level + '.json');
    assert.equal(scene.level, entry.level);
    for (const part of scene.packs.flatMap(pack => pack.batches)) {
      assert.ok(part.offsets.every(offset => offset >= 0 && offset % 4 === 0 && offset <= geometry.length));
    }
  }
  console.log('Validated 22 non-dial scene manifests and shared geometry ranges.');

  const validate = path.join(temp, 'validate');
  const poses = path.join(temp, 'camera-fixtures.json');
  await writeFile(poses, JSON.stringify(cameraFixtures));
  await writeFile(path.join(temp, 'main.swift'), `
import Foundation
import simd
struct Frame: Decodable {
    struct Label: Decodable {
        let subregion: String
        let x, y: Double
        let inDepthRange: Bool
    }
    let width, height, size: Double
    let center: [Double]
    let labels: [Label]
}
let path = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let region = CommandLine.arguments[2]
let fixture = URL(fileURLWithPath: CommandLine.arguments[3])
let expected = CommandLine.arguments.count > 4 ? CommandLine.arguments[4] : nil
do {
    let pack = try DialScenePack(directory: path, region: region)
    for texture in pack.manifest.textures { _ = try pack.mapTexture(texture) }
    precondition(expected == nil, "corruption was accepted")
    let frames = try JSONDecoder().decode([String: [Frame]].self, from: Data(contentsOf: fixture))
    var camera = DialCamera(pack.manifest, saved: nil, horizontalWidthScale: 1)
    for frame in frames[region] ?? [] {
        camera.resize(CGSize(width: frame.width, height: frame.height))
        precondition(abs(Double(camera.snapshot.size) - frame.size) < 0.001,
                     "Web reset size mismatch: " + region)
        for (axis, center) in frame.center.enumerated() {
            precondition(abs(Double(camera.snapshot.center[axis]) - center) < 0.001, "Web reset center mismatch")
        }
        for area in pack.manifest.areas {
            let label = frame.labels.first { $0.subregion == area.subregion }!
            let actual = camera.frame.project(area.anchor)
            precondition((actual != nil) == label.inDepthRange, "Web label depth mismatch")
            if let actual {
                precondition(abs(Double(actual.point.x) - label.x) < 0.001 &&
                             abs(Double(actual.point.y) - label.y) < 0.001, "Web label projection mismatch")
            }
        }
        for (z, expected): (Float, Float) in [(-DialCamera.near, 0), (-DialCamera.far, 1)] {
            let world = camera.cameraWorld * SIMD4<Float>(0, 0, z, 1)
            let clip = camera.frame.matrix * world
            precondition(abs(clip.z / clip.w - expected) < 0.000001, "Metal depth projection mismatch")
        }
    }
    var production = DialCamera(pack.manifest, saved: nil)
    let portrait = CGSize(width: 402, height: 874)
    production.resize(portrait)
    camera.resize(portrait)
    precondition(production.resetSize <= camera.resetSize && production.resetSize * 1.5 + 0.001 >= camera.resetSize,
                 "Production width fit")
    let origin = production.snapshot.center
    let minimumTravel = production.resetSize * Float(portrait.width / portrait.height) * 0.5
    for direction in [-1.0, 1.0] {
        production.reset()
        production.advance(dt: 1 / 120, reducedMotion: true)
        production.pan(by: CGPoint(x: direction * 10_000, y: 0))
        production.advance(dt: 1 / 120, reducedMotion: true)
        precondition(abs(production.snapshot.center.x - origin.x) >= minimumTravel)
        precondition(production.snapshot.center.y == origin.y)
    }

    production.reset()
    production.advance(dt: 1 / 120, reducedMotion: true)
    var contacts = DialContacts()
    contacts.begin(1, at: CGPoint(x: 100, y: 300), gesture: .orbit, camera: &production)
    contacts.move(1, to: CGPoint(x: 110, y: 300), camera: &production)
    precondition(abs(production.requestedSnapshot.yaw - 3.5) < 0.001)
    contacts.begin(2, at: CGPoint(x: 180, y: 300), gesture: .orbit, camera: &production)
    contacts.move(2, to: CGPoint(x: 230, y: 300), camera: &production)
    precondition(production.requestedSnapshot.size < production.resetSize)
    precondition(abs(production.requestedSnapshot.yaw - 3.5) < 0.001)
    precondition(!contacts.end(2, at: CGPoint(x: 230, y: 300)))
    contacts.move(1, to: CGPoint(x: 120, y: 300), camera: &production)
    precondition(abs(production.requestedSnapshot.yaw - 7) < 0.001)
    precondition(!contacts.end(1, at: CGPoint(x: 120, y: 300)))
    contacts.begin(1, at: .zero, gesture: .orbit, camera: &production)
    contacts.move(1, to: CGPoint(x: 7, y: 0), camera: &production)
    contacts.move(1, to: .zero, camera: &production)
    precondition(!contacts.end(1, at: .zero), "A canceled press cannot become a tap")
    contacts.begin(1, at: .zero, gesture: .orbit, camera: &production)
    precondition(contacts.end(1, at: CGPoint(x: 6, y: 0)), "Six points is an inclusive tap")
    production.pinch(before: 1, after: 10_000, at: .zero, by: .zero)
    precondition(production.requestedSnapshot.size == 200)

    production.reset()
    production.advance(dt: 1 / 120, reducedMotion: true)
    let view = production.frame
    let picking = DialPicking(pack)
    var hit: (Int, CGPoint)?
    for y in stride(from: 40, to: Int(portrait.height) - 40, by: 12) {
        for x in stride(from: 20, to: Int(portrait.width) - 20, by: 12) {
            let point = CGPoint(x: x, y: y)
            if let area = picking.pick(at: point, frame: view) { hit = (area, point); break }
        }
        if hit != nil { break }
    }
    guard let (area, _) = hit else { preconditionFailure("No baked triangle hit for " + region) }
    var highlights = DialHighlights(pack.manifest)
    highlights.select(area, at: 1, immediate: false)
    precondition(highlights.attributes.contains { $0.area == area }, "Missing hover tracks")
    highlights.advance(at: 1.08)
    let attribute = highlights.attributes.first { $0.area == area }!
    let live = highlights.values[attribute.material][attribute.component]
    precondition(live != attribute.base && live != attribute.active, "No live hover interpolation")
    highlights.select(nil, at: 1.08, immediate: false)
    precondition(highlights.values[attribute.material][attribute.component] == live, "Hover interrupted with a jump")
    highlights.advance(at: 2)
    precondition(!highlights.isMoving && highlights.values[attribute.material][attribute.component] == attribute.base)
    production.focus(on: pack.manifest.areas[area].anchor, frame: view)
    precondition(abs(production.requestedSnapshot.size - max(200, production.snapshot.size * 0.66)) < 0.001)
} catch {
    precondition(expected.map { error.localizedDescription.contains($0) } == true,
                 "unexpected Swift reader failure: " + error.localizedDescription)
    print("Rejected " + error.localizedDescription)
}
`);
  run('swiftc', ['-O', path.join(temp, 'main.swift'), 'OEMiOS/LayerPreview/DialScenePack.swift',
    'OEMiOS/LayerPreview/LayerFraming.swift',
    'OEMiOS/LayerPreview/DialCamera.swift', 'OEMiOS/LayerPreview/DialInteraction.swift', '-o', validate]);
  for (const region of dialRegions) run(validate, [assets, region, poses]);
  console.log('Swift exact fit matches all eight Web poses. Production framing, contacts, BVH picking, hover interruption and entry focus passed.');
  const corrupt = path.join(temp, 'corrupt'), region = 'Dijiang';
  await mkdir(corrupt);
  const entry = (await json(first, 'dial-index.json')).regions[region];
  const manifest = await json(first, entry.manifest);
  const binary = await readFile(path.join(first, entry.binary));
  const changed = Buffer.from(binary);
  changed[changed.length - 1] ^= 1;
  async function writeCorrupt(pack, bytes, { rehash = true } = {}) {
    const digest = rehash ? sha256(bytes) : entry.digest;
    const manifestData = JSON.stringify({ ...pack, digest });
    await writeFile(path.join(corrupt, entry.manifest), manifestData);
    await writeFile(path.join(corrupt, entry.binary), bytes);
    await writeFile(path.join(corrupt, 'dial-index.json'), JSON.stringify({
      version: 1, regions: { [region]: { ...entry, digest, manifestDigest: sha256(manifestData) } },
    }));
  }
  await writeCorrupt(manifest, changed, { rehash: false });
  run(validate, [corrupt, region, poses, 'SHA-256 mismatch']);
  const mesh = manifest.meshes[manifest.nodes.find(node => node.name === 'DijiangHull').mesh];
  const restart = Buffer.from(binary);
  restart.fill(0xff, mesh.indexOffset, mesh.indexOffset + mesh.indexWidth);
  await writeCorrupt(manifest, restart);
  run(validate, [corrupt, region, poses, 'primitive restart']);
  const invalidGroup = structuredClone(manifest);
  invalidGroup.nodes.find(node => node.name === 'DijiangHull').slots[0].count -= 3;
  await writeCorrupt(invalidGroup, binary);
  run(validate, [corrupt, region, poses, 'incomplete material slots']);
  console.log('Swift reader validated all bundled packs and texture digests.');
} finally {
  await rm(temp, { recursive: true, force: true });
}

// The pack is a little-endian, page-mappable payload. JSON describes ranges
// into it; each geometry is indexed in the Web scene's right-handed space.
import { createHash } from 'node:crypto';
import { mkdir, readFile, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import { withDialWeb } from './dial-web-mount.mjs';

export const dialRegions = ['Valley_4', 'Wuling', 'Weekraid_1', 'Dijiang'];
export const sha256 = bytes => createHash('sha256').update(bytes).digest('hex');
const vertexStride = 40;
const header = Buffer.from('DIAL\x01\0\0\0LE\0\0\0\0\0\0', 'ascii');
const srgb = x => x < .04045 ? x / 12.92 : ((x + .055) / 1.055) ** 2.4;
const encodeSRGB = x => x < .0031308 ? x * 12.92 : 1.055 * x ** (1 / 2.4) - .055;
const bytesFor = { rgba: 4, srgb: 4, red: 1, redAlpha: 2 };

function mipmaps(pixels, { width, height, format, mipmapped }) {
  const levels = [];
  const channels = bytesFor[format];
  while (true) {
    levels.push(pixels);
    if (!mipmapped || width === 1 && height === 1) return levels;
    const w = Math.max(1, width >> 1), h = Math.max(1, height >> 1);
    const next = Buffer.allocUnsafe(w * h * channels);
    for (let y = 0; y < h; y++) for (let x = 0; x < w; x++) {
      for (let c = 0; c < channels; c++) {
        let sum = 0;
        let weight = 0;
        const x0 = x * width / w, x1 = (x + 1) * width / w;
        const y0 = y * height / h, y1 = (y + 1) * height / h;
        const linearize = format === 'srgb' && c < 3;
        for (let sy = Math.floor(y0); sy < Math.ceil(y1); sy++) {
          const dy = Math.min(y1, sy + 1) - Math.max(y0, sy);
          for (let sx = Math.floor(x0); sx < Math.ceil(x1); sx++) {
            const coverage = dy * (Math.min(x1, sx + 1) - Math.max(x0, sx));
            const p = pixels[(sy * width + sx) * channels + c] / 255;
            sum += (linearize ? srgb(p) : p) * coverage;
            weight += coverage;
          }
        }
        const value = sum / weight;
        next[(y * w + x) * channels + c] = Math.round(255 * (linearize ? encodeSRGB(value) : value));
      }
    }
    width = w;
    height = h;
    pixels = next;
  }
}

function textureWriter(app, target, THREE, sharp) {
  const images = new Map();
  const written = new Set();
  return async texture => {
    const { image, flipY, generateMipmaps: mipmapped, minFilter, magFilter, wrapS, wrapT } = texture;
    const sRGB = texture.colorSpace === THREE.SRGBColorSpace;
    const key = image.file && JSON.stringify([image.file, flipY, mipmapped, sRGB]);
    let physical = images.get(key);
    if (!physical) {
      const data = image.file ? await sharp(path.join(app, 'public/dial/assets/textures', image.file))
        .toColourspace('srgb').ensureAlpha().raw().toBuffer({ resolveWithObject: true }) :
        { data: Buffer.from(image.data), info: image };
      const { width, height } = data.info;
      const rowBytes = width * 4;
      const rgba = flipY ? Buffer.allocUnsafe(data.data.length) : data.data;
      if (flipY) for (let y = 0; y < height; y++) {
        data.data.copy(rgba, y * rowBytes, (height - 1 - y) * rowBytes, (height - y) * rowBytes);
      }
      let gray = true, opaque = true;
      for (let i = 0; i < rgba.length; i += 4) {
        gray &&= rgba[i] === rgba[i + 1] && rgba[i] === rgba[i + 2];
        opaque &&= rgba[i + 3] === 255;
      }
      const format = sRGB ? 'srgb' : !gray ? 'rgba' : opaque ? 'red' : 'redAlpha';
      const channels = bytesFor[format];
      const pixels = channels === 4 ? rgba : Buffer.allocUnsafe(width * height * channels);
      if (channels < 4) for (let i = 0; i < width * height; i++) {
        pixels[i * channels] = rgba[i * 4];
        if (channels === 2) pixels[i * 2 + 1] = rgba[i * 4 + 3];
      }
      const levels = mipmaps(pixels, { width, height, format, mipmapped });
      const bytes = Buffer.concat(levels);
      const digest = sha256(bytes);
      if (!written.has(digest)) {
        await writeFile(path.join(target, 'dial-textures', digest + '.tex'), bytes);
        written.add(digest);
      }
      physical = { digest, width, height, format, levels: levels.length, bytes: bytes.length };
      if (key) images.set(key, physical);
    }
    return { ...physical, source: image.file ?? (image.width === 512 ? 'WeekraidFootprint' : 'white'),
      flipY, minFilter, magFilter, wrapS, wrapT };
  };
}

const scratch = new DataView(new ArrayBuffer(4));
function decodedNormal(x, y, z) {
  scratch.setFloat32(0, x, true);
  const bits = scratch.getUint32(0, true);
  if (!(bits & 0x40000000)) return [x, y, z];
  const f = Math.fround;
  x = f((bits << 22 >> 22) / 511);
  y = f(((bits >>> 10) << 22 >> 22) / 511);
  z = f(f(1 - Math.abs(x)) - Math.abs(y));
  if (z < 0) [x, y] = [f((1 - Math.abs(y)) * (x >= 0 ? 1 : -1)), f((1 - Math.abs(x)) * (y >= 0 ? 1 : -1))];
  const length = f(Math.sqrt(f(f(f(x * x) + f(y * y)) + f(z * z))));
  return [f(x / length), f(y / length), f(z / length)];
}

function spatialIndex(position, index) {
  // Consecutive leaves retain source triangle offsets, including group/material
  // identity. Union bounds form a binary tree over those leaf ranges.
  const nodes = [];
  function visit(first, end) {
    const id = nodes.length;
    nodes.push(null);
    const min = [Infinity, Infinity, Infinity], max = [-Infinity, -Infinity, -Infinity];
    if (end - first <= 32) {
      for (let i = first * 3; i < end * 3; i++) {
        const v = index.getX(i);
        for (let axis = 0; axis < 3; axis++) {
          const value = position.getComponent(v, axis);
          min[axis] = Math.min(min[axis], value);
          max[axis] = Math.max(max[axis], value);
        }
      }
      nodes[id] = { min, max, first, count: end - first, left: -1, right: -1 };
    } else {
      const middle = (first + end) >>> 1;
      const left = visit(first, middle), right = visit(middle, end);
      for (let axis = 0; axis < 3; axis++) {
        min[axis] = Math.min(nodes[left].min[axis], nodes[right].min[axis]);
        max[axis] = Math.max(nodes[left].max[axis], nodes[right].max[axis]);
      }
      nodes[id] = { min, max, first, count: end - first, left, right };
    }
    return id;
  }
  visit(0, index.count / 3);
  const bytes = Buffer.allocUnsafe(nodes.length * 40);
  nodes.forEach(({ min, max, first, count, left, right }, i) => {
    [...min, ...max].forEach((n, j) => bytes.writeFloatLE(n, i * 40 + j * 4));
    [first, count, left, right].forEach((n, j) => bytes.writeInt32LE(n, i * 40 + 24 + j * 4));
  });
  return bytes;
}

function meshBytes(geometry, oct) {
  const { position, normal, uv, uv1 } = geometry.attributes;
  const vertices = Buffer.allocUnsafe(position.count * vertexStride);
  const read = (attribute, index, length) => Array.from({ length }, (_, i) =>
    i < (attribute?.itemSize ?? 0) ? attribute.getComponent(index, i) : 0);
  for (let i = 0; i < position.count; i++) {
    const n = read(normal, i, 3);
    const attributes = [...read(position, i, 3), ...(oct ? decodedNormal(...n) : n),
      ...read(uv, i, 2), ...read(uv1, i, 2)];
    attributes.forEach((value, j) => {
      if (!Number.isFinite(value)) throw new Error('Non-finite dial vertex');
      vertices.writeFloatLE(value, i * vertexStride + j * 4);
    });
  }
  const { index } = geometry;
  // Metal requires four-byte index-buffer offsets, even for UInt16 draws.
  const unalignedGroup = geometry.groups.some(group => group.start % 2 !== 0);
  const width = !unalignedGroup && (index.array.BYTES_PER_ELEMENT === 2 || position.count < 65536) ? 2 : 4;
  const indices = Buffer.allocUnsafe(index.count * width);
  for (let i = 0; i < index.count; i++) {
    const value = index.getX(i);
    if (value >= position.count || value === (width === 2 ? 0xffff : 0xffffffff)) throw Error('Invalid dial index');
    indices.writeUIntLE(value, i * width, width);
  }
  return { vertices, indices, width };
}

const worldBounds = box => ({ min: box.min.toArray(), max: box.max.toArray() });
const findLevel = name => /^(map0[12]_(?:lv\d+|indie_dg\d+))_building\(Clone\)$/.exec(name)?.[1]?.replace(/^map02_(?=indie_)/, '');

export function describeDialMount(THREE, mounted, entries, region) {
  const { scene, picking, native, camera, view, labels } = mounted;
  scene.updateMatrixWorld(true);
  const panel = picking.panel;
  const bounds = new THREE.Box3();
  const pick = new Map();
  const areas = entries.map(entry => {
    const { subregion, level, names } = entry;
    const name = level.startsWith('indie_') ? 'map02_' + level : level;
    const building = panel.getObjectByName(name + '_building(Clone)');
    const isNative = native.has(subregion);
    const area = { subregion, level, names, native: isNative };
    const model = new THREE.Box3();
    if (isNative && building && findLevel(building.name) === level) {
      const levelKey = level.replace(/^map0[12]_/, '');
      for (const [mesh, owner] of picking.levelByMesh) {
        if (owner !== levelKey) continue;
        model.union(mesh.geometry.boundingBox.clone().applyMatrix4(mesh.matrixWorld));
        pick.set(mesh, subregion);
      }
      const ground = panel.getObjectByName(name + '_ground(Clone)');
      const groundBounds = ground && new THREE.Box3().setFromObject(ground, true);
      area.anchor = (groundBounds?.isEmpty() === false ? groundBounds : model).getCenter(new THREE.Vector3()).toArray();
      if (groundBounds) model.union(groundBounds);
      bounds.union(model);
    } else if (region === 'Dijiang') {
      const hull = panel.getObjectByName('DijiangHull');
      const root = hull.parent;
      const label = root.getObjectByName('SpaceshipInfo').getWorldPosition(new THREE.Vector3());
      area.anchor = label.toArray();
      model.setFromObject(hull, true).expandByPoint(label);
      root.traverseVisible(object => {
        if (object !== hull && object.isMesh && object.name.startsWith('DecoCross')) model.expandByObject(object);
      });
      bounds.union(model);
      pick.set(hull, subregion);
    } else if (region === 'Weekraid_1') {
      const root = panel.getObjectByName('WeekraidDiorama');
      area.anchor = root.localToWorld(new THREE.Vector3(0, 7, -32)).toArray();
      model.setFromObject(root, true);
      bounds.union(model);
      for (const name of ['WeekraidPlatform', 'WeekraidLandmark']) {
        const mesh = root.getObjectByName(name);
        if (mesh) pick.set(mesh, subregion);
      }
    } else {
      // The supplemental projection is planar. Recover the anchor's X and Y
      // from the production bridge and evaluate its Z in the same model frame.
      const label = labels.find(label => label.subregion === subregion);
      const point = new THREE.Vector3(label.x / 874 * 2 - 1, 1 - label.y / 402 * 2, 0).unproject(camera);
      const relief = [];
      panel.traverseVisible(mesh => {
        if (mesh.isMesh && mesh.userData.subregion === subregion) relief.push(mesh);
      });
      for (const mesh of relief) {
        if (mesh.renderOrder >= 19) pick.set(mesh, subregion);
        model.expandByObject(mesh, true);
      }
      const frame = relief[0].parent.matrixWorld;
      const depths = entries.flatMap(({ bounds }) => [bounds.min[2], bounds.max[2]]);
      const z = (entry.bounds.min[2] + entry.bounds.max[2]) / 2;
      const samples = entries.filter(entry => native.has(entry.subregion)).map(entry => {
        const key = entry.level.startsWith('indie_') ? 'map02_' + entry.level : entry.level;
        const ground = panel.getObjectByName(key + '_ground(Clone)');
        const p = new THREE.Box3().setFromObject(ground, true).getCenter(new THREE.Vector3())
          .applyMatrix4(frame.clone().invert());
        return [(entry.bounds.min[2] + entry.bounds.max[2]) / 2, p.z];
      });
      let localZ = -(z - (Math.min(...depths) + Math.max(...depths)) / 2) * .026;
      if (region === 'Wuling' && samples.length >= 3) {
        const mean = axis => samples.reduce((sum, p) => sum + p[axis], 0) / samples.length;
        const x = mean(0), y = mean(1);
        localZ = y + (z - x) * samples.reduce((sum, [u, v]) => sum + (u - x) * (v - y), 0) /
          samples.reduce((sum, [u]) => sum + (u - x) ** 2, 0);
      }
      const inverse = frame.clone().invert();
      const a = point.clone().applyMatrix4(inverse), b = point.clone().add(new THREE.Vector3(0, 0, 1)).applyMatrix4(inverse);
      point.z += (localZ - a.z) / (b.z - a.z);
      area.anchor = point.toArray();
    }
    return { ...area, bounds: worldBounds(model) };
  });
  return { areas, pick, bounds: worldBounds(bounds), center: view.center };
}

async function exportRegion({ app, target, THREE, writeTexture, mounted, world, region }) {
  const entries = world.regions.filter(entry => entry.regionKey === region);
  const { areas, pick, bounds, center } = describeDialMount(THREE, mounted, entries, region);
  const { scene, picking } = mounted;
  const shaders = await import(pathToFileURL(path.join(app, '.dial-runtime/shaders.js')).href);
  const families = new Map(Object.entries({
    terrain: shaders.TERRAIN_FRAG, vfx: shaders.UIVFX_FRAG, glitch: shaders.GLITCH_FRAG,
    cross: shaders.DECOCROSS_FRAG, dot: shaders.MAPBGDOT_FRAG, watch: shaders.WATCHBLACK_FRAG,
  }).map(([key, value]) => [value, key]));
  const catalog = { version: 1, region, center, bounds, areas, nodes: [], meshes: [], materials: [], textures: [], tracks: [] };
  if (region === 'Dijiang') {
    // The Web fit includes the decoration bounds seen during reparenting.
    // Sample the two axis-dominant reset poses to retain those fit extents.
    const wide = mounted.resize(1600, 400).view.size;
    const narrow = mounted.resize(200, 1000).view.size;
    catalog.dijiangFit = [narrow * .2 / 1.18, wide * .85];
    mounted.resize(874, 402);
  }
  const chunks = [header];
  let length = header.length;
  const append = bytes => {
    const offset = length;
    chunks.push(bytes);
    const padding = (4 - bytes.length % 4) % 4;
    if (padding) chunks.push(Buffer.alloc(padding));
    length += bytes.length + padding;
    return offset;
  };
  const geometryIDs = new Map(), materialIDs = new Map(), textureIDs = new Map(), objectIDs = new Map();
  const pendingTextures = [];
  const panel = picking.panel;
  const objectOrder = [];
  panel.traverse(object => objectOrder.push(object.id));
  objectOrder.sort((a, b) => a - b);
  const order = new Map(objectOrder.map((id, index) => [id, index]));
  function packMaterial(material, object) {
    if (materialIDs.has(material)) return materialIDs.get(material);
    const id = catalog.materials.length;
    materialIDs.set(material, id);
    const shader = families.get(material.fragmentShader) ?? (
      material.name === 'DijiangHullWhiteModel' ? 'hull' :
      object.name === 'WeekraidErosion' ? 'erosion' :
      material.uniforms?.mask ? 'glow' : 'basic');
    const uniforms = {}, textures = {};
    for (const [key, { value }] of Object.entries(material.uniforms ?? {})) {
      if (value?.isTexture) {
        if (!textureIDs.has(value)) {
          textureIDs.set(value, pendingTextures.length);
          pendingTextures.push(value);
        }
        textures[key] = textureIDs.get(value);
      } else if (!['uTime', 'uResolution', 'uViewProj', 'uViewDir', 'uWorldNormalMat'].includes(key)) {
        uniforms[key] = value.toArray ? value.toArray() : [value];
      }
    }
    if (material.isMeshBasicMaterial) uniforms.basicColor = [...material.color.toArray(), material.opacity];
    const { name, visible, side, transparent, forceSinglePass, depthTest, depthWrite, depthFunc, blending,
      blendSrc, blendDst, blendSrcAlpha, blendDstAlpha, blendEquation, blendEquationAlpha } = material;
    catalog.materials.push({ name, shader, uniforms, textures, defines: Object.keys(material.defines ?? {}),
      itemOrder: material.userData.itemOrder, visible, side, transparent, forceSinglePass, depthTest, depthWrite,
      depthFunc, blending, blendSrc, blendDst, blendSrcAlpha, blendDstAlpha, blendEquation, blendEquationAlpha });
    return id;
  }
  function visit(object, parent, enabled, groupOrder) {
    const visible = object.visible && enabled;
    if (object.isGroup) groupOrder = object.renderOrder;
    const id = catalog.nodes.length;
    objectIDs.set(object, id);
    const node = { parent, name: object.name, enabled: object.visible, visible, order: order.get(object.id),
      matrix: object.matrixWorld.toArray(), renderOrder: object.renderOrder, groupOrder };
    catalog.nodes.push(node);
    if (object.isMesh) {
      const { geometry } = object;
      const isPickable = pick.has(object);
      const materials = Array.isArray(object.material) ? object.material : [object.material];
      const slots = materials.map(material => packMaterial(material, object));
      const oct = slots.some(slot => catalog.materials[slot].shader === 'terrain');
      const variants = geometryIDs.get(geometry) ?? new Map();
      geometryIDs.set(geometry, variants);
      if (!variants.has(oct)) {
        const { vertices, indices, width } = meshBytes(geometry, oct);
        const mesh = { vertexOffset: append(vertices), vertexCount: vertices.length / vertexStride,
          indexOffset: append(indices), indexCount: indices.length / width, indexWidth: width };
        variants.set(oct, catalog.meshes.length);
        catalog.meshes.push(mesh);
      }
      node.mesh = variants.get(oct);
      const mesh = catalog.meshes[node.mesh];
      if (isPickable && mesh.bvhOffset === undefined) {
        const bvh = spatialIndex(geometry.attributes.position, geometry.index);
        mesh.bvhOffset = append(bvh);
        mesh.bvhCount = bvh.length / 40;
      }
      if (!geometry.boundingSphere) geometry.computeBoundingSphere();
      node.sortCenter = geometry.boundingSphere.center.clone().applyMatrix4(object.matrixWorld).toArray();
      node.normalMatrix = new THREE.Matrix3().getNormalMatrix(object.matrixWorld).toArray();
      node.negativeDeterminant = object.matrixWorld.determinant() < 0;
      node.pick = pick.get(object);
      node.slots = (Array.isArray(object.material) ? geometry.groups :
        [{ start: 0, count: mesh.indexCount, materialIndex: 0 }]).map(({ start, count, materialIndex }) =>
        ({ start, count, material: slots[materialIndex] }));
    }
    for (const child of object.children) visit(child, id, visible, groupOrder);
  }
  visit(panel, -1, true, 0);
  for (const [level, records] of picking.nativeTracks) {
    for (const [uniform, { base, active, duration = 1 / 6 }] of records) {
      for (const [material, id] of materialIDs) {
        for (const [property, value] of Object.entries(material.uniforms ?? {})) {
          if (value === uniform) catalog.tracks.push({ level, material: id, property, base, active, duration });
        }
      }
    }
  }
  if (region === 'Weekraid_1' || region === 'Dijiang') {
    const names = region === 'Dijiang' ? [['DijiangHull', 'uHover', 1]] :
      [['WeekraidPlatform', '_Lightness', 1.4], ['WeekraidLandmark', '_Lightness', 1.18 * 1.4],
        ['WeekraidHoverGlow', '_Alpha', .85]];
    for (const [name, property, active] of names) {
      const object = panel.getObjectByName(name);
      if (!object) continue;
      catalog.tracks.push({ level: entries[0].level, material: materialIDs.get(object.material),
        property, base: object.material.uniforms[property].value, active, duration: .167 });
    }
  }
  if (region === 'Wuling') {
    const { scene } = JSON.parse(await readFile(path.join(app, 'public/dial/assets/atlos-wuling.json')));
    catalog.authored = { initialMaterials: scene.initialMaterials, neutralTracks: scene.neutralTracks, hoverTracks: scene.hoverTracks };
  }
  for (const texture of pendingTextures) catalog.textures.push(await writeTexture(texture));
  catalog.digest = sha256(Buffer.concat(chunks));
  catalog.bytes = length;
  catalog.metrics = {
    vertices: catalog.meshes.reduce((n, mesh) => n + mesh.vertexCount, 0),
    indices: catalog.meshes.reduce((n, mesh) => n + mesh.indexCount, 0),
    textureBytes: [...new Map(catalog.textures.map(texture => [JSON.stringify(
      [texture.digest, texture.format, texture.width, texture.height, texture.levels]), texture])).values()]
      .reduce((n, texture) => n + texture.bytes, 0),
    meshes: catalog.nodes.filter(node => node.visible && node.mesh !== undefined).length,
    draws: catalog.nodes.reduce((n, node) => n + (node.visible ? (node.slots ?? []).reduce((n, slot) => {
      const material = catalog.materials[slot.material];
      return n + (material.visible && slot.count ? material.transparent && material.side === THREE.DoubleSide &&
        !material.forceSinglePass ? 2 : 1 : 0);
    }, 0) : 0), 0),
  };
  await writeFile(path.join(target, 'dial-' + region + '.pack'), Buffer.concat(chunks));
  const manifest = Buffer.from(JSON.stringify(catalog));
  await writeFile(path.join(target, 'dial-' + region + '.json'), manifest);
  return { catalog, manifestDigest: sha256(manifest) };
}

export async function exportLayerDioramas(app, target, world, options) {
  await mkdir(path.join(target, 'dial-textures'), { recursive: true });
  return withDialWeb(app, async ({ THREE, mount, require }) => {
    const writeTexture = textureWriter(app, target, THREE, require('sharp'));
    const index = { version: 1, regions: {} };
    for (const region of dialRegions) {
      const mounted = await mount(world, region);
      try {
        const { catalog, manifestDigest } = await exportRegion({ app, target, THREE, writeTexture, mounted, world, region });
        index.regions[region] = { manifest: 'dial-' + region + '.json', binary: 'dial-' + region + '.pack',
          digest: catalog.digest, manifestDigest, bytes: catalog.bytes, ...catalog.metrics };
      } finally {
        mounted.dispose();
      }
    }
    await writeFile(path.join(target, 'dial-index.json'), JSON.stringify(index));
    return index;
  }, options);
}

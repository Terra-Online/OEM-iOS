// Bake the deployed diorama mesh instances, including the authored node transforms,
// into indexed batches readable by Metal. Three is used only by the asset exporter.
import { readFileSync } from 'node:fs';
import { access, cp, mkdir, readFile, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import { createRequire } from 'node:module';

function meshOwner(object) {
  for (let node = object; node; node = node.parent) {
    const match = /^(map0[12]_(?:lv\d+|indie_dg\d+))_(?:building|ground)\(Clone\)$/.exec(node.name);
    if (match) return match[1].replace(/^map02_(?=indie_)/, '');
  }
}

function appendVertex(batch, oldIndex, vertex, normal, uv) {
  const existing = batch.remap.get(oldIndex);
  if (existing !== undefined) { batch.indices.push(existing); return; }
  const index = batch.positions.length / 3;
  batch.remap.set(oldIndex, index);
  batch.indices.push(index);
  // The common native renderer consumes Y-up Unity coordinates and reflects Z.
  batch.positions.push(vertex.x * 100, vertex.y * 100 / 1.6, -vertex.z * 100);
  if (normal) batch.normals.push(normal.x, normal.y * 1.6, -normal.z);
  if (uv) batch.uv.push(uv.getX(oldIndex), uv.getY(oldIndex));
}

function bytes(array, type) {
  return Buffer.from(type.from(array).buffer);
}

export async function exportLayerDioramas(app, target, world, geometry) {
  const authored = path.join(app, 'public/dial/assets');
  const three = await import(pathToFileURL(path.join(app, 'node_modules/three/build/three.module.js')));
  const loader = path.join(app, '.dial-runtime/loader.js');
  try { await access(loader); }
  catch { throw Error('Prepare the Atlos diorama assets and decoder with pnpm --filter @atlos/layers dial:prepare in talos.'); }
  const { loadAssets, buildScene, buildGeometry } = await import(pathToFileURL(loader));
  // Use the Web decoder for its packed float16 attributes, index strides and submeshes.
  // Only already-published files in the local asset pack are resolved.
  const assetUrl = name => {
    if (path.basename(name) !== name) throw Error('Unexpected diorama resource: ' + name);
    return 'data:application/octet-stream;base64,' + readFileSync(path.join(authored, name)).toString('base64');
  };
  const textureSource = new Map();
  const result = {};
  for (const regionKey of new Set(world.regions.map(entry => entry.regionKey))) {
    const entries = world.regions.filter(entry => entry.regionKey === regionKey);
    if (regionKey === 'Weekraid_1') {
      // Weekraid's authored dial builds the tower from its actual landmark and low-relief skin.
      const entry = entries[0];
      const terrain = await readFile(path.join(app, 'public/regions', world.binary));
      let start = 0;
      for (const other of world.regions) {
        const part = other.relief;
        const narrow = part.indexType === 'u16';
        const length = part.positions * 4 + part.indices * (narrow ? 2 : 4) + (narrow && part.indices % 2 ? 2 : 0);
        if (other === entry) {
          const data = terrain.subarray(start, start + length);
          const pack = geometry.pack(data, [{...part, id: 0, material:'M_countor_map02'}]);
          const manifest = JSON.parse(await readFile(path.join(target, entry.level + '.json')));
          manifest.packs[0] = pack;
          delete manifest.local;
          for (const pack of manifest.packs.slice(1)) for (const batch of pack.batches) batch.material = 'M_building';
          const key = 'dial-' + entry.level;
          await writeFile(path.join(target, key + '.json'), JSON.stringify(manifest));
          result[regionKey] = {[entry.level]: key};
          break;
        }
        start += length;
      }
      continue;
    }

    const assets = await loadAssets(assetUrl, new AbortController().signal, regionKey);
    const scene = new three.Scene();
    const built = buildScene(assets, scene, () => new three.MeshBasicMaterial());
    let root = built.buildings?.parent;
    if (built.hull) {
      root = new three.Group();
      const mat = new three.MeshBasicMaterial();
      mat.name = 'DijiangHullWhiteModel';
      const hull = new three.Mesh(buildGeometry(built.hull), mat);
      hull.rotation.y = 14 * Math.PI / 180;
      root.add(hull);
    }
    if (!root) throw Error('Missing diorama model root for ' + regionKey);
    root.updateWorldMatrix(true, true);
    const inverseRoot = root.matrixWorld.clone().invert();
    const anchors = new Map();
    for (const node of built.buildings?.children ?? []) {
      const level = meshOwner(node);
      const groundName = node.name.replace('_building(', '_ground(');
      const ground = built.grounds.getObjectByName(groundName) ?? node;
      const anchor = new three.Box3().setFromObject(ground, true).getCenter(new three.Vector3());
      anchors.set(level, anchor.applyMatrix4(inverseRoot));
    }
    const batches = new Map(entries.map(entry => [entry.level, []]));
    function nearest(x, z) {
      let best, distance = Infinity;
      for (const [level, point] of anchors) {
        const squared = (point.x - x) ** 2 + (point.z - z) ** 2;
        if (squared < distance) { best = level; distance = squared; }
      }
      return best ?? entries[0].level;
    }
    root.traverseVisible(object => {
      if (!object.isMesh) return;
      const geometry = object.geometry;
      const positions = geometry.getAttribute('position');
      const uv = geometry.getAttribute('uv');
      const transform = inverseRoot.clone().multiply(object.matrixWorld);
      const vertices = Array.from({length: positions.count}, (_, i) =>
        new three.Vector3().fromBufferAttribute(positions, i).applyMatrix4(transform));
      const sourceNormals = geometry.getAttribute('normal');
      const normalMatrix = new three.Matrix3().getNormalMatrix(transform);
      const normals = sourceNormals && Array.from({length: sourceNormals.count}, (_, i) =>
        new three.Vector3().fromBufferAttribute(sourceNormals, i).applyNormalMatrix(normalMatrix));
      const materialSlots = Array.isArray(object.material) ? object.material : [object.material];
      const groups = geometry.groups.length ? geometry.groups : [{start:0,count:geometry.index.count,materialIndex:0}];
      const level = meshOwner(object);
      for (const group of groups) {
        const material = materialSlots[group.materialIndex ?? 0].name;
        // Screen effects and hover decals are not solid pickable meshes. The
        // authored base outlines are retained with their original alpha mask.
        if (/Glow|_fog|DecoCross|_terrain_backGround|_Erosion|_vfx/.test(material)) continue;
        const definition = assets.materials[material === 'DijiangHullWhiteModel' ? 'M_building' : material] ?? {};
        const textures = {};
        for (const [name, sampler] of Object.entries(definition.textures ?? {})) {
          const file = assets.textures[sampler.tex]?.file;
          if (!file) continue;
          textureSource.set(file, path.join(authored, 'textures', file));
          textures[name] = {file: 'textures/' + file, scale: sampler.scale ?? [1, 1], offset: sampler.offset ?? [0, 0]};
        }
        const shader = {keywords:definition.keywords ?? [], colors:definition.colors ?? {},
                        floats:definition.floats ?? {}, textures};
        const mask = definition.textures?._BuildingTex;
        const file = mask && assets.textures[mask.tex]?.file;
        if (file) textureSource.set(file, path.join(authored, 'textures', file));
        const outline = Boolean(mask);
        const color = (outline ? definition.colors?._OutlineColor : definition.colors?._InnerColor)?.slice(0, 3) ?? [1,1,1];
        const tint = [...color, definition.floats?._Alpha ?? 1];
        const terrain = /^M_countor|^M_river/.test(material);
        const perArea = new Map();
        for (let i = group.start; i < group.start + group.count; i += 3) {
          const a = geometry.index.getX(i), b = geometry.index.getX(i + 1), c = geometry.index.getX(i + 2);
          const owner = level ?? nearest((vertices[a].x + vertices[b].x + vertices[c].x) / 3,
                                         (vertices[a].z + vertices[b].z + vertices[c].z) / 3);
          let batch = perArea.get(owner);
          if (!batch) {
            batch = {positions:[], indices:[], uv:[], normals:[], remap:new Map(), material, tint, shader,
                     texture:file && 'textures/' + file, id:terrain ? 0 : undefined};
            if (!batches.has(owner)) throw Error('Diorama owner absent from index: ' + owner);
            batches.get(owner).push(batch);
            perArea.set(owner, batch);
          }
          // Reflect the packed right-handed geometry back into the shared raw coordinate convention.
          for (const idx of [a,c,b]) appendVertex(batch, idx, vertices[idx], normals?.[idx], file && uv);
        }
      }
    });
    result[regionKey] = {};
    for (const entry of entries) {
      const chunks = [], parts = [], bounds = new three.Box3();
      for (const part of batches.get(entry.level)) {
        for (let i = 0; i < part.positions.length; i += 3) {
          bounds.expandByPoint(new three.Vector3().fromArray(part.positions, i));
        }
        chunks.push(bytes(part.positions, Float32Array), bytes(part.indices, Uint32Array), bytes(part.uv, Float32Array), bytes(part.normals, Float32Array));
        parts.push({positions:part.positions.length, indices:part.indices.length, uv:part.uv.length,
                    id:part.id, material:part.material, tint:part.tint, texture:part.texture, normals:part.normals.length, shader:part.shader});
      }
      if (!parts.length) throw Error('Empty authored diorama: ' + entry.level);
      const buffer = Buffer.concat(chunks);
      const name = 'dial-' + entry.level;
      const pack = geometry.pack(buffer, parts);
      await writeFile(path.join(target, name + '.json'), JSON.stringify({
        level:entry.level, regionKey, subregion:entry.subregion, names:entry.names,
        bounds:{min:bounds.min.toArray(), max:bounds.max.toArray()}, elevation:entry.elevation,
        floors:[], portals:[], connections:[], landmarkFitPoints:[], packs:[pack],
      }));
      result[regionKey][entry.level] = name;
    }
  }
  await mkdir(path.join(target, 'textures'));
  const sharp = createRequire(path.join(app, 'package.json'))('sharp');
  const textureChannels = {};
  for (const [name, file] of textureSource) {
    if (path.basename(name) !== name) throw Error('Invalid dial texture: ' + name);
    await cp(file, path.join(target, 'textures', name));
    const pixels = await sharp(file).toColourspace('srgb').ensureAlpha().raw().toBuffer();
    let gray = true, opaque = true;
    for (let i = 0; i < pixels.length; i += 4) {
      if (pixels[i] !== pixels[i + 1] || pixels[i] !== pixels[i + 2]) { gray = false; break; }
      opaque &&= pixels[i + 3] === 255;
    }
    if (gray) textureChannels['textures/' + name] = opaque ? 1 : 2;
  }
  return {dioramas: result, textureChannels};
}

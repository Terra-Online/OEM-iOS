// Mount the production Web dial in Node. The adapter replaces browser I/O and
// the GPU only; dial/bridge.js and dial/engine.js still assemble the scene.
import { readFileSync } from 'node:fs';
import { readFile } from 'node:fs/promises';
import { createRequire, registerHooks } from 'node:module';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const moduleURL = file => pathToFileURL(file).href;

let cachedTokensSource;
function compileTokensModule(app) {
  if (cachedTokensSource !== undefined) return cachedTokensSource;
  const talosRequire = createRequire(path.resolve(app, '../../package.json'));
  const { compile } = talosRequire('sass');
  const postcss = talosRequire('postcss');
  const talosSrc = pathToFileURL(path.resolve(app, '../../src')).href + '/';
  const { css } = compile(path.join(app, 'src/styles/tokens.module.scss'), {
    importers: [{
      findFileUrl: specifier => (specifier.startsWith('@/') ? new URL(specifier.slice(2), talosSrc) : null),
    }],
  });
  const tokens = {};
  postcss.parse(css).walkRules(':export', rule => {
    rule.walkDecls(({ prop, value }) => { tokens[prop] = value; });
  });
  cachedTokensSource = `export default ${JSON.stringify(tokens)};`;
  return cachedTokensSource;
}

export class OfflineRenderer {
  capabilities = { isWebGL2: true };
  #dpr = 1;

  constructor({ canvas }) {
    this.domElement = canvas;
    canvas.renderer = this;
  }

  getContext() {
    return { getExtension: () => true, getInternalformatParameter: () => [4] };
  }

  setClearColor() {}
  setTransparentSort(fn) { this.transparentSort = fn; }
  setPixelRatio(dpr) { this.#dpr = dpr; }
  setSize(width, height) {
    this.domElement.width = Math.floor(width * this.#dpr);
    this.domElement.height = Math.floor(height * this.#dpr);
  }
  compileAsync() { return Promise.resolve(); }
  initTexture() {}
  setRenderTarget(target) { this.target = target; }
  clear() {}
  render(scene, camera) {
    if (this.target) this.frame = { scene, camera, target: this.target };
  }
  dispose() {}
  forceContextLoss() {}
}

export async function withDialWeb(app, operation, { overrides = {} } = {}) {
  const require = createRequire(path.join(app, 'package.json'));
  const packageURL = moduleURL(path.join(app, 'package.json'));
  const engineURL = moduleURL(path.join(app, 'src/dial/engine.ts'));
  const tokensURL = moduleURL(path.join(app, 'src/styles/tokens.module.scss'));
  // Load and compile Sass before stubbing global `window`/`document`, otherwise
  // dart-sass detects the mock DOM globals and crashes probing <script> tags.
  const tokensSource = compileTokensModule(app);
  // Resolve the ESM public export with Node's normal package conditions.
  let resolvedThree;
  const hooks = registerHooks({
    resolve(specifier, context, next) {
      if (specifier === '#dial-three') return next('three', { ...context, parentURL: packageURL });
      const resolution = next(specifier, context);
      if (specifier !== 'three' || context.parentURL !== engineURL) return resolution;
      resolvedThree = resolution.url;
      return { url: engineURL + '?offline-renderer', shortCircuit: true };
    },
    load(url, context, next) {
      if (url === tokensURL) {
        return { format: 'module', shortCircuit: true, source: tokensSource };
      }
      if (url !== engineURL + '?offline-renderer') return next(url, context);
      return { format: 'module', shortCircuit: true, source:
        `export * from ${JSON.stringify(resolvedThree)};
         export { OfflineRenderer as WebGLRenderer } from ${JSON.stringify(import.meta.url)};` };
    },
  });
  const THREE = await import('#dial-three');
  const TextureLoader = THREE.TextureLoader.prototype;
  const loadTexture = TextureLoader.load;
  const previous = new Map();
  const setGlobal = (key, value) => {
    previous.set(key, Object.getOwnPropertyDescriptor(globalThis, key));
    Object.defineProperty(globalThis, key, { value, configurable: true, writable: true });
  };
  const window = Object.assign(new EventTarget(), {
    location: { origin: 'https://dial.local' },
    matchMedia: () => Object.assign(new EventTarget(), { matches: true }),
  });
  const document = Object.assign(new EventTarget(), { defaultView: window, hidden: false });
  const callbacks = new Map();
  let nextFrame = 0;
  setGlobal('window', window);
  setGlobal('document', document);
  setGlobal('devicePixelRatio', 2);
  setGlobal('ResizeObserver', class { observe() {} disconnect() {} });
  setGlobal('requestAnimationFrame', callback => { callbacks.set(++nextFrame, callback); return nextFrame; });
  setGlobal('cancelAnimationFrame', id => callbacks.delete(id));
  setGlobal('fetch', async (input, { signal } = {}) => {
    signal?.throwIfAborted();
    const url = new URL(input);
    const match = /^[/]dial[/]([a-zA-Z0-9_.-]+)$/.exec(url.pathname);
    if (url.origin !== window.location.origin || !match || ['.', '..'].includes(match[1])) {
      throw new Error('Unrecognized offline dial request: ' + input);
    }
    const name = match[1];
    const body = Object.hasOwn(overrides, name) ? JSON.stringify(overrides[name])
      : await readFile(path.join(app, 'public/dial/assets', name), { signal });
    return new Response(body);
  });
  TextureLoader.load = (input, onLoad) => {
    const url = new URL(input);
    const file = decodeURIComponent(url.pathname).slice('/dial/textures/'.length);
    if (url.origin !== window.location.origin || !url.pathname.startsWith('/dial/textures/') ||
        !file.split('/').every(part => /^[a-zA-Z0-9_. -]+$/.test(part) && !['.', '..'].includes(part))) {
      throw new Error('Unrecognized offline dial texture: ' + input);
    }
    const texture = new THREE.Texture({ file });
    queueMicrotask(() => onLoad?.(texture));
    return texture;
  };

  try {
    const { createDialRuntime } = await import(moduleURL(path.join(app, 'src/dial/bridge.ts')));
    const { decodeGeometry } = await import(moduleURL(path.join(app, 'src/model/region.ts')));
    const { MapPicking } = await import(moduleURL(path.join(app, '.dial-runtime/interact.js')));
    const regionsDir = path.join(app, 'public/regions');
    const decode = async (file, parts) => {
      if (file !== path.basename(file)) throw new Error('Invalid relief resource ' + file);
      const bytes = await readFile(path.join(regionsDir, file));
      return decodeGeometry(bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.length), parts, file);
    };
    const mount = async (world, region, entries = world.regions.filter(entry => entry.regionKey === region)) => {
      const canvas = Object.assign(new EventTarget(), { ownerDocument: document, clientWidth: 874, clientHeight: 402 });
      let picking;
      const original = MapPicking.prototype.buildGroups;
      MapPicking.prototype.buildGroups = function () {
        picking = this;
        return original.call(this);
      };
      const handle = createDialRuntime(canvas, '/dial/', region);
      try {
        const runtime = await handle.ready;
        let labels;
        const native = new Set(await runtime.configure(entries, { onFrame: value => { labels = value; } }));
        const pending = entries.filter(entry => !native.has(entry.subregion));
        if (pending.length) {
          const relief = await decode(world.binary, world.regions.map(entry => entry.relief));
          for (const entry of pending) {
            const ground = relief[world.regions.findIndex(item => item.subregion === entry.subregion)];
            const source = entry.landmark;
            const model = source && await decode(source.binary, [source, ...(source.rotors ?? [])]);
            await runtime.addArea(entry.subregion, ground,
              model && { base: model[0], rotors: model.slice(1), styles: source.styles });
          }
        }
        await runtime.complete();
        runtime.setPaused(false);
        const frame = () => {
          const pending = [...callbacks.values()];
          callbacks.clear();
          pending.forEach(callback => callback(1000));
          return { ...canvas.renderer.frame, labels: labels?.map(label => ({ ...label })), view: runtime.snapshotView() };
        };
        const resize = (width, height) => {
          Object.assign(canvas, { clientWidth: width, clientHeight: height });
          window.dispatchEvent(new Event('resize'));
          return frame();
        };
        runtime.reset();
        return { ...frame(), native, picking, frame, resize, runtime, dispose: handle.dispose };
      } catch (error) {
        handle.dispose();
        throw error;
      } finally {
        MapPicking.prototype.buildGroups = original;
      }
    };
    return await operation({ THREE, mount, require });
  } finally {
    hooks.deregister();
    TextureLoader.load = loadTexture;
    for (const [key, descriptor] of previous) {
      if (descriptor) Object.defineProperty(globalThis, key, descriptor);
      else delete globalThis[key];
    }
  }
}

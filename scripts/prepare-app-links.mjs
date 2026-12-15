import { execFileSync } from 'node:child_process';
import { mkdir, readFile, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

const hosts = ['oem.re', 'opendfieldmap.org', 'opendfieldmap.cn'];

export function associations(entitlements, catalog) {
  const appID = entitlements['application-identifier'];
  if (!/^[A-Z0-9]{10}\.com\.terraonline\.oemios$/.test(appID)) {
    throw new Error('Expected the signed OEM iOS application identifier');
  }
  const domains = entitlements['com.apple.developer.associated-domains'] ?? [];
  for (const host of hosts) {
    if (!domains.includes('applinks:' + host)) throw new Error('Missing signed applinks:' + host);
  }

  // Restrict seven-character paths to point prefixes shipped by this build.
  const tokens = Object.values(catalog.points).flat().map(p => p.token).filter(Boolean);
  if (!tokens.length || tokens.some(t => !/^[A-Za-z0-9]{7}$/.test(t))) {
    throw new Error('Missing or invalid point tokens');
  }
  const prefixes = [...new Set(tokens.map(t => t[0]))].sort();
  return Object.fromEntries(hosts.map(host => {
    const components = [{ '#': 'no_universal_links', exclude: true }];
    for (const prefix of prefixes) {
      for (const suffix of ['', '/']) components.push({ '/': '/' + prefix + '??????' + suffix });
    }
    for (const route of ['/', '/map', '/map/']) {
      for (const key of ['p', 'x', 'r', 's', 'type', 'f']) {
        components.push({ '/': route, '?': { [key]: key === 'x' ? '???????' : '?*' } });
      }
    }
    if (host !== 'oem.re') {
      for (const route of ['/', '/map', '/map/', '/reset-password', '/reset-password/']) {
        components.push({ '/': route, '?': { token: '?*' } });
      }
    }
    return [host, { applinks: { details: [{ appIDs: [appID], components }] } }];
  }));
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [, , app, output] = process.argv;
  if (!app || !output) throw new Error('Usage: node scripts/prepare-app-links.mjs <signed OEMiOS.app> <new directory>');
  execFileSync('codesign', ['--verify', '--strict', app]);
  const signed = execFileSync('codesign', ['-d', '--entitlements', '-', '--xml', app]);
  const entitlements = JSON.parse(execFileSync('plutil', ['-convert', 'json', '-o', '-', '-'], { input: signed }));
  const catalog = JSON.parse(await readFile(path.join(app, 'Assets/catalog.json'), 'utf8'));
  const files = associations(entitlements, catalog);
  await mkdir(output);
  for (const [host, body] of Object.entries(files)) {
    const directory = path.join(output, host, '.well-known');
    await mkdir(directory, { recursive: true });
    await writeFile(path.join(directory, 'apple-app-site-association'), JSON.stringify(body) + '\n', { flag: 'wx' });
  }
}

// Compile AccountState on macOS with the real session jar and identity scope.
// Replace UIKit sign-in providers and remove the URLSession transport entirely.
import { execFileSync } from 'node:child_process';
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = fileURLToPath(new URL('../', import.meta.url));
const read = file => readFile(path.join(root, file), 'utf8');
const api = await read('OEMiOS/Shared/OEMAPI.swift');
const fixtureAPI = api.slice(0, api.indexOf('    static let base:')) + `
    static let base = URL(string: "https://fixture.invalid")!
    @MainActor static func request<T: Decodable>(_ path: String, method: String = "GET",
        body: [String: String]? = nil, query: [URLQueryItem] = [], encodedBody: Data? = nil) async throws -> T {
        try await Lifecycle.reply(path)
    }
    @MainActor
` + api.slice(api.indexOf('    static func post')).replace('    static func patch', '    @MainActor static func patch');
const temporary = await mkdtemp(path.join(tmpdir(), 'oem-auth-lifecycle-'));
try {
  const sources = [];
  for (const name of ['AccountState', 'AuthFlowCoordinator']) {
    const file = path.join(temporary, name + '.swift');
    const source = await read('OEMiOS/Account/' + name + '.swift');
    await writeFile(file, source.replace('import UIKit', 'import Foundation'));
    sources.push(file);
  }
  const transport = path.join(temporary, 'OEMAPI.swift');
  await writeFile(transport, fixtureAPI);
  const binary = path.join(temporary, 'check');
  execFileSync('swiftc', ['-swift-version', '6', '-strict-concurrency=complete', '-warnings-as-errors',
    '-parse-as-library', '-D', 'DEBUG', ...sources, transport, 'OEMiOS/Account/SessionStore.swift',
    'OEMiOS/Account/LastAuthMethod.swift', 'scripts/fixtures/check-auth-lifecycle.swift', '-o', binary],
    { cwd: root, stdio: 'inherit' });
  execFileSync(binary, [], { stdio: 'inherit', timeout: 10000 });
} finally {
  await rm(temporary, { recursive: true, force: true });
}

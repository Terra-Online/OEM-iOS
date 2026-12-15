// Exercise the device-only transport on macOS, without connecting to a development server.
import assert from 'node:assert/strict';
import { execFile, execFileSync } from 'node:child_process';
import { once } from 'node:events';
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { createServer } from 'node:net';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';

const root = fileURLToPath(new URL('../', import.meta.url));
const dir = await mkdtemp(path.join(tmpdir(), 'oem-backend-'));
const binary = path.join(dir, 'check');
const source = path.join(dir, 'Check.swift');
const upstream = 'OEM_LOCAL_BACKEND_UPSTREAM_URL';
const fingerprint = 'OEM_LOCAL_BACKEND_CERTIFICATE_SHA256';
const clean = { ...process.env, OEM_API_BASE_URL: '', [upstream]: '', [fingerprint]: '' };

// The two accepted sockets are the test's client and backend. Only the relay connects to them.
async function duplex(silent) {
  const server = createServer({ allowHalfOpen: true });
  const sockets = [];
  const request = Buffer.alloc(260_123, 0x75);
  const response = Buffer.alloc(173_209, 0x38);
  const received = [[], []];
  const closed = [];
  server.on('connection', socket => {
    const index = sockets.push(socket) - 1;
    closed.push(once(socket, 'end'));
    socket.on('data', data => received[index].push(data));
    socket.on('end', () => {
      if (index === 1 && !silent) socket.end(response);
    });
    if (index === 0) socket.end(request);
  });
  try {
    server.listen(0, '127.0.0.1');
    await once(server, 'listening');
    const start = Date.now();
    await promisify(execFile)(binary, ['relay', String(server.address().port)], { env: clean, timeout: 40_000 });
    assert.equal(sockets.length, 2);
    await Promise.all(closed);
    assert.deepEqual(Buffer.concat(received[1]), request);
    assert.deepEqual(Buffer.concat(received[0]), silent ? Buffer.alloc(0) : response);
    if (silent) assert(Date.now() - start >= 29_000, 'The return path was not given time to drain');
  } finally {
    for (const socket of sockets) socket.destroy();
    server.close();
  }
}

try {
  const production = await readFile(path.join(root, 'OEMiOS/Debug/LocalBackendForwarder.swift'), 'utf8');
  await writeFile(source, production + String.raw`
@main struct Check {
    static func main() async throws {
        switch CommandLine.arguments[1] {
        case "relay":
            let port = NWEndpoint.Port(rawValue: UInt16(CommandLine.arguments[2])!)!
            let queue = DispatchQueue(label: "relay-test")
            let (done, signal) = AsyncStream<Void>.makeStream()
            let relay = Relay(client: NWConnection(host: "127.0.0.1", port: port, using: .tcp),
                              upstream: NWConnection(host: "127.0.0.1", port: port, using: .tcp),
                              queue: queue) { signal.finish() }
            queue.async { relay.start() }
            for await _ in done {}
            withExtendedLifetime(relay) {}
        case "listen":
            let bridge = try LocalBackendForwarder.configured()!
            try await withThrowingTaskGroup(of: Void.self) { group in
                for _ in 0..<12 { group.addTask { try await bridge.prepare() } }
                try await group.waitForAll()
            }
            try await bridge.prepare()
            let cancelled = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                try await bridge.prepare()
            }
            do { try await cancelled.value; preconditionFailure("Cancellation ignored") }
            catch is CancellationError {}
        default:
            do { print(try LocalBackendForwarder.configured() == nil ? "off" : "ready") }
            catch let error as URLError { print(error.code.rawValue) }
        }
    }
}
`);
  execFileSync('swiftc', ['-D', 'DEBUG', '-swift-version', '6', '-parse-as-library', '-warnings-as-errors',
    'OEMiOS/Shared/OEMAPI.swift', 'OEMiOS/Account/SessionStore.swift', source, '-o', binary],
    { cwd: root, stdio: 'inherit' });
  const check = (url, pin = '') => execFileSync(binary, ['config'],
    { encoding: 'utf8', env: { ...clean, [upstream]: url, [fingerprint]: pin } }).trim();
  assert.equal(check('  '), 'off');
  assert.equal(check('http://dev.local:8787'), 'ready');
  for (const invalid of ['http://localhost:8787', 'http://127.0.0.1', 'http://[::1]', 'http://dev.local:0', 'http://dev.local/path', 'http://dev.local?q=1']) {
    assert.equal(check(invalid), '-1000', invalid);
  }
  assert.equal(check('https://dev.local'), '-1202');
  assert.equal(check('https://dev.local', 'x'.repeat(64)), '-1202');
  assert.equal(check('https://dev.local', 'AB'.repeat(32)), 'ready');
  console.log('PASS: disabled by default, direct HTTP, pinned HTTPS and invalid upstream settings');
  if (process.argv.includes('--listeners')) {
    execFileSync(binary, ['listen'], { env: { ...clean, [upstream]: 'http://dev.invalid:8787' }, timeout: 8000 });
    console.log('PASS: simultaneous startup, both loopback address families and cancellation');
  }
  await duplex(false);
  console.log('PASS: bidirectional transfer and response after client EOF');
  if (process.argv.includes('--drain')) {
    await duplex(true);
    console.log('PASS: silent half-closed connection released after drain timeout');
  }
} finally {
  await rm(dir, { recursive: true, force: true });
}

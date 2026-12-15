import { execFile, execFileSync } from 'node:child_process';
import { mkdtempSync, rmSync } from 'node:fs';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';

const root = fileURLToPath(new URL('../', import.meta.url));
const device = process.env.OEM_SIMULATOR_ID;
if (!device) throw new Error('Set OEM_SIMULATOR_ID to the ID of your booted iOS simulator');
const temporary = mkdtempSync(path.join(tmpdir(), 'oem-auth-contracts-'));
const account = name => ({ uid: name, nickname: name, email: name + '@example.test' });
let holding = false;
let unexpected = 0;
const server = createServer(async (request, response) => {
  const route = new URL(request.url, 'http://localhost').pathname;
  const cookie = request.headers.cookie?.match(/(?:^|; )fixture=([a-z]+)/)?.[1];
  const reply = (body, status = 200) => {
    response.writeHead(status, { 'content-type': 'application/json' });
    response.end(JSON.stringify(body));
  };
  if (route === '/auth/v1/sign-in/email') {
    const chunks = [];
    for await (const chunk of request) chunks.push(chunk);
    const { email } = JSON.parse(Buffer.concat(chunks));
    response.setHeader('Set-Cookie', 'fixture=' + email.split('@')[0] + '; Path=/; HttpOnly');
    reply({});
  } else if (route === '/auth/v1/session' && cookie) {
    reply({ user: account(cookie) });
  } else if (route === '/auth/v1/profile' && cookie) {
    reply({ code: 'NICKNAME_TAKEN' }, 409);
  } else if (route === '/auth/v1/sign-out' && cookie) {
    reply({});
  } else if (route === '/auth/v1/reset-password-preview') {
    reply({ tokenValid: !cookie, email: 'a@example.test' });
  } else if (route === '/auth/v1/reset-password') {
    request.resume();
    reply({ status: !cookie });
  } else if (route === '/fixture/hold') {
    holding = cookie === 'a';
    const timer = setTimeout(() => reply({}), 15000);
    response.on('close', () => clearTimeout(timer));
  } else if (route === '/fixture/status') {
    reply({ holding, unexpected });
  } else if (route === '/fixture/position') {
    if (request.headers['x-oem-expected-uid'] !== 'test-owner' || cookie) {
      reply({ code: 'ENDFIELD_BINDING_ACCOUNT_MISMATCH' }, 409);
    } else {
      reply({ code: 'ENDFIELD_POSITION_UNAVAILABLE', message: 'Temporarily unavailable', details: { upstreamCode: '1006' } }, 401);
    }
  } else if (route === '/fixture/unexpected') {
    unexpected++;
    reply({});
  } else {
    reply({}, 401);
  }
});

try {
  const sdk = execFileSync('xcrun', ['--sdk', 'iphonesimulator', '--show-sdk-path'], { encoding: 'utf8' }).trim();
  const arch = process.arch === 'arm64' ? 'arm64' : 'x86_64';
  const binary = path.join(temporary, 'verify');
  execFileSync('xcrun', ['--sdk', 'iphonesimulator', 'swiftc', '-parse-as-library', '-D', 'DEBUG',
    '-swift-version', '6', '-strict-concurrency=complete', '-warnings-as-errors',
    '-sdk', sdk, '-target', arch + '-apple-ios17.0-simulator',
    ...['AccountState', 'SessionStore', 'LastAuthMethod', 'AuthFlowCoordinator', 'AppleAuthentication', 'WebAuthentication']
      .map(file => 'OEMiOS/Account/' + file + '.swift'),
    'OEMiOS/Shared/OEMAPI.swift', 'scripts/fixtures/check-auth-contracts.swift', '-o', binary,
  ], { cwd: root, stdio: 'inherit' });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const { stdout, stderr } = await promisify(execFile)('xcrun', ['simctl', 'spawn', device, binary], {
    env: { ...process.env, SIMCTL_CHILD_OEM_API_BASE_URL: 'http://127.0.0.1:' + server.address().port },
    timeout: 60000,
  }).catch(error => {
    process.stderr.write(error.stdout ?? '');
    process.stderr.write(error.stderr ?? '');
    throw error;
  });
  process.stdout.write(stdout);
  process.stderr.write(stderr);
} finally {
  server.close();
  server.closeAllConnections();
  rmSync(temporary, { recursive: true, force: true });
}

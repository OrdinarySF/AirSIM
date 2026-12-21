import { randomBytes, createHash } from 'node:crypto';
import { mkdirSync, writeFileSync, existsSync, rmSync } from 'node:fs';
import { execFileSync } from 'node:child_process';
import { join } from 'node:path';
const link = join(import.meta.dirname, 'link.sh');

const dir = process.env.AIRSIM_LOCAL_DIR;
const port = Number(process.env.AIRSIM_LOCAL_PORT);
if (!Number.isInteger(port) || port < 1024 || port > 65535) throw new Error('Invalid local port');
process.umask(0o077);
mkdirSync(dir, { recursive: true, mode: 0o700 });
process.chdir(dir);
if (!existsSync('fixture.json')) {
  const device_secret = randomBytes(32).toString('base64');
  const bytes = createHash('sha256').update(device_secret).digest().subarray(0, 16);
  bytes[6] = (bytes[6] & 15) | 64;
  bytes[8] = (bytes[8] & 63) | 128;
  const device_id = bytes.toString('hex').replace(/^(.{8})(.{4})(.{4})(.{4})(.+)$/, '$1-$2-$3-$4-$5');
  const bundle_id = 'test.local.airsim';
  const relay_url = 'https://127.0.0.1:' + port;
  const fixture = { device_id, device_secret, bundle_id, relay_url, environment: 'sandbox',
    voip_token: randomBytes(32).toString('hex'), alert_token: randomBytes(32).toString('hex') };
  const config = { PRIVATE_ORIGIN: relay_url, PRIVATE_ORIGIN_ALIASES: 'https://localhost:' + port,
    PRIVATE_DEVICE_ID: device_id, PRIVATE_DEVICE_VERIFIER: createHash('sha256').update(device_secret).digest('hex'),
    APNS_ENVIRONMENT: 'mock',
    APNS_TEAM_ID: 'LOCALTEST1', APNS_KEY_ID: 'LOCALTEST2', ALLOWED_BUNDLE_ID: bundle_id };
  mkdirSync('settings', { recursive: true });
  writeFileSync('settings/config.json', JSON.stringify(config));
  writeFileSync('fixture.json', JSON.stringify(fixture));
  execFileSync('sh', [link, join(dir, 'link')], { stdio: 'ignore' });
  for (const name of ['store', 'receipt']) writeFileSync('link/relay/' + name + '.key', randomBytes(32), { flag: 'wx' });
}
if (process.argv.includes('--renew')) {
  const temp = join(dir, 'link-new');
  execFileSync('sh', [link, temp], { stdio: 'ignore' });
  const { cpSync } = await import('node:fs');
  cpSync(temp, 'link', { recursive: true });
  rmSync(temp, { recursive: true });
}
if (!existsSync('ca.cer') || process.argv.includes('--renew')) {
  mkdirSync('tls', { recursive: true });
  const ssl = (...args) => execFileSync('openssl', args, { stdio: 'ignore' });
  const key = ['-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256', '-nodes', '-sha256'];
  const ext = 'subjectAltName=IP:127.0.0.1,DNS:localhost\nbasicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth\n';
  writeFileSync('tls.ext', ext);
  try {
    ssl('req', '-x509', ...key, '-days', '30', '-subj', '/CN=AirSIM temporary loopback CA',
      '-addext', 'basicConstraints=critical,CA:TRUE,pathlen:0', '-addext', 'keyUsage=critical,keyCertSign',
      '-keyout', 'ca.key', '-out', 'ca.pem');
    ssl('req', '-new', ...key, '-subj', '/CN=localhost', '-keyout', join('tls','server.key'), '-out', 'server.csr');
    ssl('x509', '-req', '-days', '30', '-sha256', '-in', 'server.csr', '-CA', 'ca.pem',
      '-CAkey', 'ca.key', '-set_serial', '0x' + randomBytes(16).toString('hex'),
      '-extfile', 'tls.ext', '-out', 'tls/server.pem');
    ssl('x509', '-in', 'ca.pem', '-outform', 'der', '-out', 'ca.cer');
  } finally {
    for (const file of ['ca.key', 'server.csr', 'tls.ext']) rmSync(file, { force: true });
  }
}

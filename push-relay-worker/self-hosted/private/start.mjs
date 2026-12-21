import { createPrivateKey, randomBytes } from 'node:crypto';
import { unlock } from './vault.mjs';
import { once } from 'node:events';
import { lstatSync, readFileSync, unlinkSync, writeFileSync } from 'node:fs';
import { spawn } from 'node:child_process';
import { pathToFileURL } from 'node:url';
import { createAPNsBridge } from '../apns-bridge.mjs';
import { generateConfig } from '../configure.mjs';

import { checkSettings } from './settings.mjs';
export { checkSettings };

function secret(path) {
  const stat = lstatSync(path);
  if (!stat.isFile() || (stat.mode & 0o077)) throw new Error('Unsafe secret permissions');
  return readFileSync(path, 'utf8');
}

export async function start(config, connect) {
  process.umask(0o077);
  // The upstream offline-device sweep uses an HMAC even with no dashboard routes.
  config.DASHBOARD_TOKEN = randomBytes(32).toString('hex');
  const tls = { key: secret('/run/airsim/server.key'),
    cert: readFileSync('/run/airsim/server.pem', 'utf8'), clientCA: readFileSync('/run/airsim/client-ca.pem', 'utf8') };
  const generated = generateConfig({ config: { ...config, ...await unlock(config) },
    dataDir: '/data/sealed-v1', privateRelay: true, tls });
  const file = '/tmp/relay.capnp';
  writeFileSync(file, generated, { mode: 0o600 });
  const bridge = createAPNsBridge({ connect });
  bridge.server.listen('/tmp/apns.sock');
  await once(bridge.server, 'listening');
  // workerd traces and errors may contain caller-supplied IDs, headers or a request URL.
  const child = spawn('node_modules/.bin/workerd', ['serve', file], { stdio: 'ignore' });
  // Delete the temporary capnp (including APNs material and runtime keys)
  // as soon as workerd has loaded its configuration.
  const loaded = setInterval(async () => {
    try {
      const response = await fetch('http://127.0.0.1:8789/healthz', { signal: AbortSignal.timeout(500) });
      await response.body?.cancel();
      if (!response.ok) return;
      unlinkSync(file);
      clearInterval(loaded);
    } catch {}
  }, 750);
  loaded.unref();
  let stopping = false;
  const stop = () => {
    if (stopping) return;
    stopping = true;
    child.kill('SIGTERM');
    setTimeout(() => child.kill('SIGKILL'), 5000).unref();
  };
  for (const signal of ['SIGTERM', 'SIGINT']) process.on(signal, stop);
  async function prune(path = 'scheduled') {
    try {
      const response = await fetch('http://127.0.0.1:8789/' + path, { method: 'POST', signal: AbortSignal.timeout(30000) });
      if (!response.ok) throw new Error();
      await response.text();
      if (path === 'scheduled') console.log('Retention completed');
    } catch { console.error('Retention unavailable'); }
  }
  setTimeout(prune, 15000).unref();
  setInterval(prune, 86400000).unref();
  setInterval(() => prune('sweep'), 300000).unref();
  await once(child, 'exit');
  await bridge.close();
  if (!stopping) console.error('Worker exited unexpectedly');
  process.exit(stopping ? 0 : 1);
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  try {
    const config = checkSettings(JSON.parse(secret('/settings/config.json')));
    const pem = secret('/settings/AuthKey.p8');
    const key = createPrivateKey(pem);
    if (!pem.startsWith('-----BEGIN PRIVATE KEY-----') || key.asymmetricKeyDetails?.namedCurve !== 'prime256v1') {
      throw new Error();
    }
    await start({ ...config, APNS_P8: pem });
  } catch {
    console.error('Private Relay startup failed. Check mounted settings, APNs signing key, volume scope and runtime.');
    process.exit(1);
  }
}

import { existsSync, lstatSync, readFileSync } from 'node:fs';
import { X509Certificate } from 'node:crypto';
import { connect } from 'node:tls';

// No gateway credential in this container. Check the real TLS listener and
// its leaf pin, plus the worker over its container-only maintenance socket.
try {
  const ipc = lstatSync('/tmp/apns.sock');
  if (existsSync('/tmp/relay.capnp') || !ipc.isSocket() || (ipc.mode & 0o077)) throw new Error();
  const leaf = new X509Certificate(readFileSync('/run/airsim/server.pem'));
  if (Date.parse(leaf.validTo) <= Date.now() || Date.parse(leaf.validFrom) > Date.now() ||
      !leaf.checkHost('airsim-private-relay')) throw new Error();
  const ready = await fetch('http://127.0.0.1:8789/healthz', { signal: AbortSignal.timeout(2000) });
  if (!ready.ok || (await ready.json()).service !== 'airsim-push-relay') throw new Error();
  const socket = connect({ host: '127.0.0.1', port: 8787, servername: 'airsim-private-relay',
    ca: readFileSync('/run/airsim/server-ca.pem'), minVersion: 'TLSv1.3', rejectUnauthorized: true });
  socket.setTimeout(2000, () => process.exit(1));
  socket.on('error', () => process.exit(1));
  socket.once('secureConnect', () => {
    process.exit(socket.authorized && socket.getPeerCertificate().fingerprint256 === leaf.fingerprint256 ? 0 : 1);
  });
} catch { process.exit(1); }

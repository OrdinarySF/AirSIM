// Mounted only in the local, network-isolated profile. Never opens an Apple connection.
import http2 from 'node:http2';
import { once } from 'node:events';
import { createHash, generateKeyPairSync, verify } from 'node:crypto';
import { readFileSync, writeFileSync } from 'node:fs';
import { checkSettings, start } from './start.mjs';

const config = checkSettings(JSON.parse(readFileSync('/settings/config.json', 'utf8')), true);
const { privateKey, publicKey } = generateKeyPairSync('ec', { namedCurve: 'prime256v1' });
const endpoints = new Map();
const parse = part => JSON.parse(Buffer.from(part, 'base64url'));
for (const [environment, origin] of Object.entries({
  sandbox: 'https://api.sandbox.push.apple.com', production: 'https://api.push.apple.com',
})) {
  const server = http2.createServer();
  server.on('stream', async (stream, headers) => {
    try {
      const [header, claims, signature] = headers.authorization.slice(7).split('.');
      if (parse(header).kid !== config.APNS_KEY_ID || parse(header).alg !== 'ES256' ||
          parse(claims).iss !== config.APNS_TEAM_ID ||
          !verify('sha256', Buffer.from(header + '.' + claims), { key: publicKey, dsaEncoding: 'ieee-p1363' },
            Buffer.from(signature, 'base64url'))) throw new Error();
      const chunks = [];
      for await (const chunk of stream) chunks.push(chunk);
      const payload = JSON.parse(Buffer.concat(chunks));
      const type = headers['apns-push-type'], topic = headers['apns-topic'];
      const suffix = { alert: '', background: '', voip: '.voip', liveactivity: '.push-type.liveactivity' }[type];
      if (topic !== config.ALLOWED_BUNDLE_ID + suffix) throw new Error();
      if (!payload.box || !payload.id || Object.keys(payload).some(k=>!['aps','box','id','n','ct'].includes(k)) ||
          (type === 'alert' && (payload.aps.alert.body !== '收到加密通知，请解锁查看' ||
          payload.aps['mutable-content'] !== 1))) throw new Error();
      // Only the latest non-sensitive proof, in the mock container's tmpfs.
      const digest = createHash('sha256').update(JSON.stringify([payload.id,payload.box,payload.n,payload.ct])).digest('hex');
      writeFileSync('/tmp/proof.json', JSON.stringify({ environment, topic, type, digest }));
      stream.respond({ ':status': 200 });
      stream.end();
    } catch {
      if (!stream.destroyed) { stream.respond({ ':status': 400 }); stream.end(); }
    }
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  endpoints.set(origin, 'http://127.0.0.1:' + server.address().port);
}
console.log('Local test only. APNs simulated.');
await start({ ...config, APNS_P8: privateKey.export({ type: 'pkcs8', format: 'pem' }) },
  origin => http2.connect(endpoints.get(origin)));

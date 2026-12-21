// Synthetic container on the disposable internal bridge, never in the image.
import { readFileSync } from 'node:fs';
import assert from 'node:assert/strict';
import http from 'node:http';
import https from 'node:https';

const host = 'airsim-private-relay';
const pem = name => readFileSync('/probe/' + name);
const pair = dir => ({ cert: pem(dir + '/client.pem'), key: pem(dir + '/client.key') });
const request = (secure, fields = {}, port = 8787) => new Promise((resolve, reject) => {
  const req = (secure ? https : http).get({
    hostname: host, port, path: '/healthz', agent: false, timeout: 3000,
    ...(secure ? { ca: pem('edge/server-ca.pem'), minVersion: 'TLSv1.3' } : {}), ...fields,
  }, res => { res.resume(); resolve([res.statusCode, res.socket.getProtocol?.()]); });
  req.on('error', reject).on('timeout', () => req.destroy(new Error('timeout')));
});
assert.deepEqual(await request(true, pair('edge')), [200, 'TLSv1.3']);
await assert.rejects(request(true));
await assert.rejects(request(true, pair('fake')));
await assert.rejects(request(true, { ...pair('edge'), ca: pem('fake/server-ca.pem') }));
await assert.rejects(request(true, { ...pair('edge'), servername: 'invalid.local' }));
await assert.rejects(request(false));
for (const port of [8789, 8790, 8791]) await assert.rejects(request(false, {}, port));

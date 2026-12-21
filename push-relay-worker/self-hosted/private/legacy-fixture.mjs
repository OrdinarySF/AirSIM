// Mounted only by e2e.mjs on an offline disposable container. Persist through
// the legacy ECS DO/KV API, then simulate an unclean workerd shutdown.
import { readFileSync, writeFileSync } from 'node:fs';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { createServer } from 'node:http';
import { randomBytes, generateKeyPairSync } from 'node:crypto';
import { setTimeout as delay } from 'node:timers/promises';
import { generateConfig } from '/legacy-source/self-hosted/configure.mjs';
import http from 'node:http';
import { scopeOf } from './vault.mjs';

const config = JSON.parse(readFileSync('/settings/config.json'));
const { reg, heartbeat, dial, complete, sms } = JSON.parse(readFileSync('/synthetic.json'));
config.DASHBOARD_TOKEN = randomBytes(32).toString('hex');
writeFileSync('/data/.private-scope', scopeOf(config));
const { privateKey } = generateKeyPairSync('ec', { namedCurve: 'prime256v1' });
config.APNS_P8 = privateKey.export({ type: 'pkcs8', format: 'pem' });
const mock = createServer((req, res) => { req.resume(); res.writeHead(200).end(); });
mock.listen(8790, '127.0.0.1');
await once(mock, 'listening');
writeFileSync('/tmp/old.capnp', generateConfig({ config, dataDir: '/data', privateRelay:true }));
const child = spawn('node_modules/.bin/workerd', ['serve', '/tmp/old.capnp'], { stdio: 'ignore' });
try {
  const url = 'http://127.0.0.1:8787';
  for (let i = 0; i < 100; ++i) {
    try { if ((await fetch(url + '/healthz')).ok) break; } catch {}
    await delay(50);
  }
  for (const [path, body] of [['/v1/devices/register', reg], ['/v1/events/heartbeat', heartbeat],
    ['/v2/commands/enqueue', dial], ['/v2/commands/complete', complete], ['/v1/events/sms', sms]]) {
    const status = await new Promise((resolve,reject)=>{
      const req=http.request(url+path,{method:'POST', headers:{host:new URL(reg.relay_url).host,
        'content-type':'application/json','x-forwarded-proto':'https'}},res=>{
        res.resume();res.on('end',()=>resolve(res.statusCode));
      });
      req.on('error',reject);req.end(JSON.stringify(body));
    });
    if (status < 200 || status >= 300) throw new Error('Fixture failed '+path+' '+status);
  }
} finally {
  mock.close();
  if (child.exitCode === null) {
    child.kill('SIGKILL');
    await once(child, 'exit');
  }
}

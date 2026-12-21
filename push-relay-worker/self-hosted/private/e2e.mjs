import {endpoint} from '../../../tests/cloud/adapter.mjs';
import {duo} from '../../../tests/cloud/duo.mjs';
// Explicit opt-in Docker test. No existing project, credentials, trust store or phone is used.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { once } from 'node:events';
import { cpSync, mkdirSync, mkdtempSync, readFileSync, writeFileSync, rmSync } from 'node:fs';
import { createCipheriv, createDecipheriv, createHash, createHmac, generateKeyPairSync, hkdfSync, randomBytes, randomUUID } from 'node:crypto';
import https from 'node:https';
import http2 from 'node:http2';
import net from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import WebSocket from 'ws';

const sha = data => createHash('sha256').update(data).digest('hex');
const service = 'airsim-private-relay';
const agent_id = 'redmi-synthetic';
const slots = [0, 1].map(slot_index => ({
  id: 'com.android.phone/.TelephonyConnectionService\nsynthetic-' + slot_index + '\nUserHandle{0}',
  slot_index, label: 'SIM ' + (slot_index + 1), is_default_voice: slot_index === 0,
}));

// Match Android 157 E2ESMSCrypto and the iOS 218 NSE. No pairing key enters the container.
function sealedSMS(auth) {
  const key = randomBytes(32);
  const subkey = usage => Buffer.from(hkdfSync('sha256', key, Buffer.alloc(32), 'AirSIM-E2E/v1/' + usage, 32));
  const sender = 'synthetic-sender', content = 'synthetic-otp-' + randomUUID();
  const now = Date.now(), timestamp = new Date(now).toISOString();
  const delivery_id = 'android-sms-' + createHmac('sha256', subkey('delivery-id'))
    .update([sender, now, content].join('\0')).digest('hex');
  const aad = Buffer.from(['AirSIM-E2E/v1', 'incoming_sms', auth.device_id, agent_id, delivery_id].join('|'));
  const nonce = randomBytes(12);
  const plaintext = JSON.stringify({ sender, content, timestamp, truncated: false, sim_slot: 'SIM 2' });
  const cipher = createCipheriv('aes-256-gcm', subkey('sms-in'), nonce).setAAD(aad);
  const ciphertext = Buffer.concat([cipher.update(plaintext), cipher.final(), cipher.getAuthTag()]);
  const e2e = { v: 1, kid: subkey('kid').toString('hex').slice(0, 8),
    n: nonce.toString('base64url'), ct: ciphertext.toString('base64url') };
  const decipher = createDecipheriv('aes-256-gcm', subkey('sms-in'), nonce).setAAD(aad);
  decipher.setAuthTag(ciphertext.subarray(-16));
  assert.ok(Buffer.concat([decipher.update(ciphertext.subarray(0, -16)), decipher.final()]).toString() === plaintext);
  return { ...auth, agent_id, delivery_id, timestamp, event: 'incoming_sms', e2e };
}

// Never attach the matched line, request, URL or marker value to an assertion.
function checkPrivateMarkers(logs, markers, phase) {
  for (const [category, value] of Object.entries(markers)) {
    if (!logs.includes(value)) continue;
    const prefix = logs.split('\n').find(line => line.includes(value))?.split('|', 1)[0].trim();
    const source = [service, 'local-https'].find(name => prefix === name || prefix?.startsWith(name + '-'));
    assert.fail(`Private material detected in logs (service=${source ?? 'unknown'} phase=${phase} category=${category})`);
  }
}

test('private marker diagnostics retain the check and never echo matched material', () => {
  for (const source of [service, 'local-https', 'unrecognized']) {
    const logs = source + '-1  | synthetic-body';
    const label = source === 'unrecognized' ? 'unknown' : source;
    assert.throws(() => checkPrivateMarkers(logs, { token: 'synthetic-body' }, 'before-restart'),
      error => error.message === `Private material detected in logs (service=${label} phase=before-restart category=token)`);
  }
});

test('private Relay behind Caddy, real workerd and synthetic HTTP/2 APNs', { timeout: 1200000 }, async t => {
  if (!process.env.AIRSIM_LEGACY_REVISION) throw new Error('Set AIRSIM_LEGACY_REVISION to a local legacy Relay revision');
  const legacyRevision = execFileSync('git', ['rev-parse', '--verify', '--end-of-options',
    process.env.AIRSIM_LEGACY_REVISION + '^{commit}'], { cwd: import.meta.dirname, encoding: 'utf8' }).trim();
  const reserved = net.createServer().listen(0, '127.0.0.1');
  await once(reserved, 'listening');
  const port = reserved.address().port;
  await new Promise(resolve => reserved.close(resolve));
  const dir = mkdtempSync(join(tmpdir(), 'airsim-e2e-'));
  const project = 'airsim-test-' + randomBytes(6).toString('hex');
  const releaseImage = process.env.AIRSIM_TEST_IMAGE;
  const env = { ...process.env, AIRSIM_LOCAL_PORT: String(port), AIRSIM_LOCAL_DIR: dir,
    AIRSIM_PLATFORM: process.env.AIRSIM_PLATFORM || 'linux/amd64',
    AIRSIM_SETTINGS: join(dir, 'settings'), AIRSIM_RELAY_KEYS: join(dir, 'link/relay'),
    AIRSIM_IMAGE: releaseImage || project + ':test' };
  const options = { env, cwd: import.meta.dirname, encoding: 'utf8', stdio: ['ignore','pipe','pipe'], timeout: 240000 };
  const docker = (...args) => execFileSync('docker', args, options);
  const compose = (...args) => docker('compose', '-p', project, '-f', 'compose.yaml', '-f', 'local.yaml', ...args);
  const read = path => readFileSync(join(dir, path));
  const cleanup = () => compose('down', '--volumes');
  env.AIRSIM_LEGACY_VOLUME = project + '_legacy';
  const sockets = [];
  const close = () => { for (const ws of sockets.splice(0)) ws.terminate(); };
  t.after(() => {
    close();
    try { cleanup(); } finally {
      try { docker('volume', 'rm', env.AIRSIM_LEGACY_VOLUME); } catch {}
      rmSync(dir, { recursive: true, force: true });
      if (!releaseImage) {
        try { docker('image', 'rm', env.AIRSIM_IMAGE); } catch {}
      }
    }
  });

  execFileSync(process.execPath, ['setup.mjs'], options);
  if (releaseImage) {
    assert.match(releaseImage, /^airsim-private-relay:0\.9\.11-[a-f0-9]{12}-(amd64|arm64)$/);
    assert.equal(docker('image', 'inspect', '-f', '{{.Os}}/{{.Architecture}}', releaseImage).trim(), env.AIRSIM_PLATFORM);
  } else {
    docker('build', '--platform', env.AIRSIM_PLATFORM, '-t', env.AIRSIM_IMAGE, '-f', 'Dockerfile', '../../..');
  }
  const ca = read('ca.pem'), reg = JSON.parse(read('fixture.json'));
  const { device_id, device_secret, relay_url, bundle_id } = reg;
  const auth = { device_id, device_secret };
  const wss = relay_url.replace('https:', 'wss:');
  const codec = endpoint(reg,agent_id);
  const route = codec.route;
  const register='/v2/devices/register', update='/v2/events/update', enqueue='/v2/commands/enqueue';
  const registration = {bundle_id,voip_token:reg.voip_token,alert_token:reg.alert_token,environment:'sandbox'};
  function request(path, body, expected = 200, signed = codec.authorize(path,body)) {
    return new Promise((resolve, reject) => {
      const req = https.request(relay_url + path, { ca, agent: false, method: body ? 'POST' : 'GET',
        headers: { 'content-type': 'application/json',authorization:signed.header }, timeout: 12000 }, res => {
        const chunks = [];
        res.on('data', part => chunks.push(part));
        res.on('end', () => {
          try {
            assert.ok([expected].flat().includes(res.statusCode), path + ' returned ' + res.statusCode + ', expected ' + expected);
            const data=Buffer.concat(chunks);
            if (body && res.statusCode<300) signed.verify(res,data);
            resolve(data.length && res.headers['content-type']?.includes('json') ? JSON.parse(data) : {});
          } catch (err) { reject(err); }
        });
      });
      req.on('error', reject).on('timeout', () => req.destroy(new Error('HTTPS timeout')));
      req.end(body ? JSON.stringify(body) : undefined);
    });
  }
  function socket(url, secret, denied = false) {
    const ws = new WebSocket(url, { ca, handshakeTimeout: 20000, headers: secret ? { authorization: 'Bearer ' + secret } : {} });
    sockets.push(ws);
    const inbox = [];
    ws.on('message', (data, binary) => inbox.push(binary ? data : JSON.parse(data)));
    return new Promise((resolve, reject) => {
      ws.on('error', reject);
      ws.once('unexpected-response', (_, res) => {
        res.resume();
        if (denied && res.statusCode === 401) resolve();
        else reject(new Error('WSS returned ' + res.statusCode));
      });
      ws.once('open', () => denied ? reject(new Error('unexpected WSS access')) : resolve(Object.assign(async match => {
        for (let i = 0; i < 9000; i++) {
          const index = inbox.findIndex(match);
          if (index !== -1) return inbox.splice(index, 1)[0];
          await delay(1);
        }
        assert.fail('Missing WSS message');
      }, { ws, send: value => ws.send(JSON.stringify(value)) })));
    });
  }
  const up = () => compose('up', '-d', '--wait', '--wait-timeout', '75');
  const proof = () => JSON.parse(compose('exec', '-T', service, 'cat', '/tmp/proof.json'));
  const commandPath='/v2/commands/connect?route='+route;
  const connect=()=>socket(wss+commandPath,codec.authorize(commandPath).header.slice(7));
  const status=async()=> {
    const list=(await request('/v2/devices/status',{})).agents.filter(v=>v.route===route);
    assert.equal(list.length,1);
    return codec.open('snapshot',route,list[0].box);
  };
  const send = { ...auth, command_id: randomUUID(), type: 'send_sms', target_agent_id: agent_id,
    sim_account: slots[0].id, number: '000777111', message: 'synthetic-outgoing-' + randomUUID() };
  const dial = { ...auth, command_id: randomUUID(), type: 'dial', target_agent_id: agent_id,
    number: '000555222', sim_account: slots[1].id };
  const invalid = { ...reg, device_secret: 'invalid-'.repeat(5) };
  env.AIRSIM_VOLUME = project + '_state';
  env.AIRSIM_BACKUP_KEY = join(dir, 'backup.key');
  writeFileSync(env.AIRSIM_BACKUP_KEY, randomBytes(32), { mode: 0o600 });
  const vault = (...args) => execFileSync('bash', ['vault.sh', ...args], options);
  const initialize = () => { compose('create', service); vault('init'); };
  const settings = JSON.parse(read('settings/config.json'));
  const { PRIVATE_DEVICE_VERIFIER: verifier, ...runtimeSettings } = settings;
  const configDir = (name, values) => {
    const mount = join(dir, name);
    mkdirSync(mount, { mode: 0o700 });
    writeFileSync(join(mount, 'config.json'), JSON.stringify(values), { mode: 0o600 });
    return mount;
  };
  const initSettings = env.AIRSIM_SETTINGS;
  const runtime = configDir('runtime', runtimeSettings);
  const conflict = configDir('conflict', { ...settings, PRIVATE_DEVICE_VERIFIER:
    verifier.slice(0, 63) + (verifier.endsWith('a') ? 'b' : 'a') });
  compose('create', service);
  for (const path of [runtime, configDir('malformed', { ...settings, PRIVATE_DEVICE_VERIFIER: 'oops' }),
    configDir('wrong-value', { ...settings, PRIVATE_DEVICE_VERIFIER: '0'.repeat(64) })]) {
    env.AIRSIM_SETTINGS = path;
    assert.throws(() => vault('init'), e => e.status === 1 && !e.stderr.includes(verifier));
  }
  // A verifier with a correct UUID prefix but wrong secret suffix is only
  // distinguishable once the full credential is used. Never learn it online.
  env.AIRSIM_SETTINGS = conflict;
  initialize();
  env.AIRSIM_SETTINGS = runtime;
  up();
  await request(register,registration,401);
  await request('/v2/devices/status',{},401);
  cleanup();
  env.AIRSIM_SETTINGS = initSettings;
  initialize();
  t.diagnostic('Missing, malformed, UUID-inconsistent and full-secret mismatched bootstrap denied');
  env.AIRSIM_SETTINGS = runtime;
  up();
  const id = compose('ps', '-q', service).trim();
  const container = JSON.parse(docker('inspect', id))[0];
  assert.equal(container.Config.User, '1000:1000');
  assert.equal(container.HostConfig.ReadonlyRootfs, true);
  assert.deepEqual(container.HostConfig.CapDrop, ['ALL']);
  assert.ok(container.HostConfig.SecurityOpt.some(s => s.startsWith('no-new-privileges')));
  assert.deepEqual(Object.keys(container.NetworkSettings.Ports ?? {}), []);
  assert.deepEqual(container.Mounts.filter(m => m.RW && m.Type !== 'tmpfs').map(m => m.Destination), ['/data']);
  assert.ok(container.Mounts.filter(m => ['/settings','/run/airsim'].includes(m.Destination)).every(m => !m.RW));
  assert.equal(compose('exec', '-T', service, 'sh', '-c',
    'test ! -e /run/airsim/client.key && test ! -e /run/backup.key && test ! -e private/e2e.mjs && test ! -e private/setup.mjs && test ! -e /tmp/relay.capnp && test -S /tmp/apns.sock && test "$(id -u)" = 1000 && echo ok').trim(), 'ok');
  execFileSync('sh', ['link.sh', join(dir, 'fake')], options);
  const run = ['run', '--rm', '--read-only', '--cap-drop', 'ALL', '--platform', env.AIRSIM_PLATFORM];
  docker(...run, '--network', project + '_edge', '-v', join(dir, 'link/edge') + ':/probe/edge:ro',
    '-v', join(dir, 'fake/edge') + ':/probe/fake:ro', '-v', join(import.meta.dirname, 'probe.mjs') + ':/probe.mjs:ro',
    env.AIRSIM_IMAGE, 'node', '/probe.mjs');
  const client = http2.connect('https://localhost:' + port, { ca, family: 4 });
  try {
    await once(client, 'connect');
    assert.equal(client.alpnProtocol, 'h2');
    const post = client.request({ ':method': 'POST', ':path': register, 'content-type': 'application/json' });
    post.end(JSON.stringify(invalid));
    const [headers] = await once(post, 'response');
    post.resume();
    assert.equal(headers[':status'], 401);
    assert.equal(headers['cache-control'], 'no-store');
  } finally { client.destroy(); }
  t.diagnostic('Verified HTTP/2 alias, TLS 1.3 mTLS, wrong CAs/name, no-cert and HTTP refusal, closed internal ports and container permissions');
  const health = await request('/healthz');
  assert.equal(health.service, 'airsim-push-relay');
  assert.deepEqual(health.capabilities, { agent_command_routing: 1, e2e_sms: 1, plaintext_sms_out: 0, e2e_sms_out: 1, sealed_cloud:1 });
  for (const path of ['/', '/dashboard', '/dashboard/api/summary', '/scheduled', '/v1/feedback']) {
    await request(path, ['/scheduled', '/v1/feedback'].includes(path) ? {} : undefined, 404);
  }
  await request('/v1/devices/register',invalid,403);
  await request(register,registration,401,codec.authorize(register,registration,'agent'));
  await request(register,{...registration,device_id:randomUUID()},400);
  await request(register,{...registration,bundle_id:'wrong.bundle'},400);
  await request('/v2/devices/status',{},401);
  const proofOnce=codec.authorize(register,registration);
  assert.equal((await request(register,registration,200,proofOnce)).registered,true);
  await request(register,registration,401,proofOnce);
  await request(register,registration,401,codec.authorize(register,registration,'iphone',-240));
  assert.equal(compose('exec','-T',service,'node','-e',
    "fetch('http://127.0.0.1:8789/scheduled',{method:'POST'}).then(r=>console.log(r.status))").trim(),'200');
  await socket(wss+commandPath,invalid.device_secret,true);
  const heartbeat={...auth,event:'agent_heartbeat',agent_id,agent_version:'0.9.11',
    at_ok:true,cellular_state:'registered',command_routing_version:1,sim_slots:slots};
  const snapshot={wake:'snapshot',route,box:codec.seal('snapshot',route,heartbeat)};
  await request(update,snapshot,401,codec.authorize(update,snapshot,'iphone'));
  await request(update,snapshot);
  assert.deepEqual(await status(),heartbeat);
  const sms=sealedSMS(auth), inbound=codec.inbox(sms);
  const complete={...auth,command_id:dial.command_id,status:'completed',agent_id};
  const mediaSecrets={};
  const markers={bearer:'Bearer ',device_id,device_secret,voip:reg.voip_token,alert:reg.alert_token,
    dial:dial.number,send:send.number,message:send.message,sms:sms.e2e.ct,command:dial.command_id,
    agent_id,sim:'synthetic-1',receipt:sms.delivery_id,deviceHash:sha(device_secret),
    incoming:'000444999',signingKey:'BEGIN PRIVATE KEY',roleQuery:'?role=',tokenQuery:'token=',
    watch:randomBytes(32).toString('hex'),activity:randomBytes(32).toString('hex'),update:randomBytes(32).toString('hex'),
    root:codec.root.toString('hex'),snapshot:snapshot.box,route};
  await request('/v1/commands/enqueue',send,403);
  await request(enqueue,send,400);
  await request(update,{...inbound,code:'private'},400);
  await request(update,{...inbound,ct:''},400);
  await request(register,{...registration,watch_voip_token:markers.watch,live_activity_push_to_start_token:markers.activity},400);
  await request('/v1/live-activities/register',{update_token:markers.update},403);
  const result=cmd=>request('/v2/commands/result',{route,command_id:cmd.command_id});
  async function roundTrip(value,rx) {
    const cmd=codec.envelope(value);
    const queued=await request(enqueue,cmd,202);
    assert.equal(queued.agent_connected,true);
    const msg=await rx(m=>m.command_id===cmd.command_id);
    assert.equal(msg.type,'sealed');
    assert.deepEqual(codec.open('command',cmd.command_id,msg.box),value);
    assert.deepEqual((await request('/v2/commands/pull',{route})).commands.find(c=>c.command_id===cmd.command_id),msg);
    const receipt={command_id:cmd.command_id,status:'completed',result:{box:codec.seal('receipt',cmd.command_id,
      {ok:true,request:sha(cmd.box)})}};
    await request('/v2/commands/complete',{route:'x'.repeat(43),...receipt},403);
    await request('/v2/commands/complete',{route,...receipt,error:'clear'},404);
    await request('/v2/commands/complete',{route,...receipt},202);
    const final=await result(cmd);
    assert.equal(final.status,'completed');
    assert.deepEqual(codec.open('receipt',cmd.command_id,final.result.box),{ok:true,request:sha(cmd.box)});
    assert((await request(enqueue,cmd,202)).duplicate);
    await request(enqueue,codec.envelope({...value,number:'000333555'}),409);
    await request(enqueue,codec.envelope({...value,sim_account:slots[0].id}),409);
    return cmd;
  }
  async function outbound(value) {
    const rx=await connect();
    const voice=process.env.AIRSIM_VOICE_TEST ?
      await (await import('../../../tests/voice/relay.mjs')).voiceTest(t,device_id,agent_id,value) : null;
    const call={call_uuid:randomUUID(),call_id:'outgoing-'+value.command_id,call_secret:randomBytes(32).toString('hex'),
      generation:1,direction:'outgoing'};
    const intent={...value,call};
    const wire=await roundTrip(intent,rx);
    if(voice) {
      markers['dialMAC'+call.call_uuid]=value.voice_dial;
      await voice.verifyDial(codec.open('command',wire.command_id,wire.box));
    }
    mediaSecrets[call.call_uuid]=call.call_secret;
    markers.uuid=call.call_uuid;
    const connectMedia=codec.media(socket,wss,call);
    const path='/v2/calls/'+createHash('sha256').update(call.call_secret).digest('base64url')+'/connect?role=iphone';
    await socket(wss+path,null,true);
    await socket(wss+path,call.call_secret,true);
    await socket(wss+path+'&token='+call.call_secret,codec.authorize(path).header.slice(7),true);
    await socket(wss+path,codec.authorize(path,null,'agent').header.slice(7),true);
    if (voice) await voice.run(call,'outgoing',connectMedia);
    else {
      const a=await connectMedia('agent'),i=await connectMedia('iphone');
      i.ws.send(JSON.stringify({action:'voice_hello'}));
      await a.receive(m=>m.action==='voice_hello');
      a.ws.send(JSON.stringify({status:'challenge'}));
      await i.receive(m=>m.status==='challenge');
      const bytes=Buffer.alloc(349);bytes.write('ASV1');bytes[4]=1;i.ws.send(bytes);
      assert.deepEqual(await a.receive(Buffer.isBuffer),bytes);
    }
    for(const action of ['dtmf','reject','end']) await roundTrip({command_id:randomUUID(),target_agent_id:agent_id,
      type:action==='dtmf'?'dtmf':'call_control',action,number:'#',call},rx);
    return {wire,voice};
  }
  const {wire,voice}=await outbound({...dial});
  const assertProof=(value,environment,type)=>{
    const digest=sha(JSON.stringify([value.id,value.box,value.n,value.ct]));
    assert.deepEqual(proof(),{environment,type,topic:bundle_id+(type==='voip'?'.voip':''),digest});
  };
  for(const environment of ['sandbox','production']) {
    await request(register,{...registration,environment});
    const call={agent_id,event:'incoming_call',call_id:randomUUID(),call_uuid:randomUUID(),generation:1,
      call_secret:randomBytes(32).toString('hex'),number:markers.incoming};
    mediaSecrets[call.call_uuid]=call.call_secret;
    const ring=codec.push(call,'voip');
    assert((await request(update,ring,202)).pushed);
    assertProof(ring,environment,'voip');
    if(environment==='sandbox')await voice?.run(call,'incoming',codec.media(socket,wss,call));
    for(const phase of ['active','ended']){
      const state=codec.push({...call,event:'call_owner',phase},phase==='active'?'silent':'alert');
      assert((await request(update,state,202)).pushed);
      assertProof(state,environment,phase==='active'?'background':'alert');
      assert((await request(update,state,202)).duplicate);
    }
    const event=environment==='sandbox'?inbound:codec.inbox(sealedSMS(auth));
    assert((await request(update,event,202)).pushed);assertProof(event,environment,'alert');
  }
  if (process.env.OUT && process.env.HOST_CP) {
    const id = 'INBOUND-'+randomUUID();
    const text = 'OTP-'+randomUUID();
    const input={delivery_id:id,sender:'000900099',content:text,sim_slot:'SIM 2'};
    const sealed=JSON.parse(execFileSync('java',['-cp',process.env.HOST_CP,'com.airsim.phonecontrol.Fixture','inbox'],
      {input:JSON.stringify(input)}));
    assert((await request(update,sealed,202)).pushed);
    assertProof(sealed,'production','alert');
    const decoded=JSON.parse(execFileSync(join(process.env.OUT,'swift'),['inbox'],{input:JSON.stringify(sealed)}));
    assert.equal(decoded.delivery_id,id);
    Object.assign(markers,{id,text,incomingSMS:sealed.ct,box:sealed.box,sender:input.sender});
    t.diagnostic('Java sealed SMS delivered to isolated bridge with exact digest and opened by Swift');
  }
  const race=codec.inbox(sealedSMS(auth));
  const attempts=await Promise.all(Array.from({length:5},()=>request(update,race,[202,503])));
  assert.equal(attempts.filter(body=>body.pushed).length,1);
  assert((await request(update,race,202)).duplicate);
  markers.race=race.id;
  t.diagnostic('Verified role proofs, sealed command results and conflicts, WSS/HTTP, APNs JWT and sandbox/production topics, concurrent receipts');
  const checkLogs = phase => {
    let logs;
    try { logs = compose('logs', '--no-color'); }
    catch { assert.fail(`Cannot verify private logs (phase=${phase})`); }
    checkPrivateMarkers(logs, { ...markers, ...mediaSecrets }, phase);
  };
  close();
  checkLogs('before-restart');
  compose('kill', '-s', 'SIGKILL', service);
  compose('down');
  up();
  assert.equal((await request('/healthz')).capabilities.plaintext_sms_out, 0);
  assert.deepEqual((await status()).sim_slots,slots);
  await request(register,registration,401,codec.authorize(register,registration,'agent'));
  await request(register,registration);
  assert((await request(update,inbound,202)).duplicate);
  assert((await request(enqueue,wire,202)).duplicate);
  await request(enqueue,{...wire,box:'x'.repeat(400)},409);
  await request(enqueue,send,400);
  const smsMarkers=[];
  const scanSMS=data=>{for(const marker of smsMarkers)assert(!data.includes(marker));};
  await duo({dir,device:device_id,secret:device_secret,origin:relay_url,reg:registration,hasCA:true,
    post:(p,b,_,code=200)=>request(p,b,code),markers:smsMarkers,scan:scanSMS});
  Object.assign(markers,Object.fromEntries(smsMarkers.map((value,i)=>['duo'+i,value])));
  await request(update,snapshot);
  checkLogs('after-restart');
  t.diagnostic('Recreated containers with original volume, verified SMS and dial dedupe, plaintext refusal and log redaction');
  close();
  compose('down');
  const archive = name => execFileSync('docker', [...run, '--network', 'none', '-v', name + ':/data:ro',
    env.AIRSIM_IMAGE, 'tar', '-C', '/data', '-cf', '-', '.'],
    { ...options, encoding: 'buffer', maxBuffer: 32 * 1024 * 1024 });
  const scan = data => {
    scanSMS(data);
    for (const value of Object.values(markers)) {
      assert.ok(!data.includes(value) && !data.includes(Buffer.from(value, 'utf16le')), 'Sensitive marker in storage');
    }
    for (const path of ['backup.key','link/relay/store.key','link/relay/receipt.key','link/edge/client.key','link/relay/server.key']) {
      assert.ok(!data.includes(read(path)) && !data.includes(read(path).toString('hex')), 'Secret in storage');
    }
  };
  scan(archive(env.AIRSIM_VOLUME));
  const backupFile = join(dir, 'snapshot');
  vault('verify');
  vault('backup', backupFile);
  const damaged = read('snapshot');
  scan(damaged);
  damaged[damaged.length - 1] ^= 1;
  writeFileSync(join(dir, 'damaged'), damaged);
  const refused = (...args) => assert.throws(() => vault(...args), e => e.status === 1 &&
    e.stderr.includes('Private volume operation failed'));
  refused('init');
  docker('volume', 'rm', project + '_state');
  compose('create');
  refused('restore', join(dir, 'damaged'));
  writeFileSync(join(dir, 'link/relay/store.key'), randomBytes(32));
  vault('restore', backupFile);
  vault('verify');
  up();
  assert.deepEqual((await status()).sim_slots,slots);
  assert.equal((await result(wire)).status,'completed');
  assert((await request(enqueue,wire,202)).duplicate);
  assert((await request(update,inbound,202)).duplicate);
  t.diagnostic('Scanned SQLite/WAL and separate sealed backup, refused tampering, restored across store key rotation');
  cleanup();

  // Exercise legacy WAL import in a fresh, networkless container.
  const legacy = env.AIRSIM_LEGACY_VOLUME;
  docker('volume', 'create', legacy);
  // Exercise the selected legacy private entrypoint.
  const legacyRoot=join(dir,'legacy-source');
  mkdirSync(legacyRoot);
  const archiveSource=execFileSync('git',['archive',legacyRevision,'src','self-hosted'],
    {cwd:join(import.meta.dirname,'../..'),maxBuffer:16*1024*1024});
  execFileSync('tar',['-xf','-','-C',legacyRoot],{input:archiveSource});
  writeFileSync(join(dir, 'seed.json'), JSON.stringify({ reg, heartbeat, dial, complete, sms }), { mode: 0o600 });
  docker(...run, '--network', 'none', '--tmpfs', '/tmp:uid=1000,gid=1000,mode=0700,size=16m',
    '-v', legacyRoot+':/legacy-source:ro', '-v', legacy + ':/data', '-v', env.AIRSIM_SETTINGS + ':/settings:ro',
    '-v', join(dir, 'seed.json') + ':/synthetic.json:ro',
    '-v', join(import.meta.dirname, 'legacy-fixture.mjs') + ':/app/self-hosted/private/seed.mjs:ro',
    env.AIRSIM_IMAGE, 'node', 'private/seed.mjs');
  const old = archive(legacy);
  for (const marker of [device_id, reg.voip_token, reg.alert_token, sms.delivery_id, dial.command_id]) {
    assert.ok(old.includes(marker), 'Expected legacy positive control');
  }
  compose('create', service);
  docker(...run, '--network', 'none', '-v', env.AIRSIM_VOLUME + ':/data', env.AIRSIM_IMAGE, 'mkdir', '/data/.building');
  refused('verify');
  refused('migrate');
  cleanup();
  compose('create', service);
  env.AIRSIM_SETTINGS = conflict;
  refused('migrate');
  env.AIRSIM_SETTINGS = runtime;
  vault('migrate');
  assert.ok(old.equals(archive(legacy)), 'Legacy volume was modified');
  vault('verify');
  env.AIRSIM_SETTINGS = conflict;
  refused('verify');
  env.AIRSIM_SETTINGS = runtime;
  scan(archive(env.AIRSIM_VOLUME));
  up();
  assert.deepEqual((await request('/v2/devices/status',{})).agents,[]);
  assert((await request(update,inbound,202)).pushed);
  assertProof(inbound,'sandbox','alert');
  await request(update,snapshot);
  assert.deepEqual((await status()).sim_slots,slots);
  await resultLegacy();
  async function resultLegacy() {
    await request('/v2/commands/result',{route,command_id:dial.command_id},404);
    await request(enqueue,wire,409);
    await request(register,{...registration,device_secret:'cannot-replace'},400);
    assert((await request(register,registration)).registered);
    assert((await request(update,inbound,202)).duplicate);
  }
  close();
  await roundTrip({...dial,command_id:randomUUID()},await connect());
  close();
  checkLogs('migrated');
  const untrusted = join(dir, 'untrusted.yaml');
  writeFileSync(untrusted, JSON.stringify({ services: {
    'local-https': { volumes: [join(dir, 'fake/edge') + ':/run/airsim-edge:ro'] },
  } }));
  compose('-f', untrusted, 'up', '-d', '--no-deps', '--wait', 'local-https');
  await delay(1000);
  await request(register,registration,502);
  checkLogs('caddy-untrusted');
  t.diagnostic('Wrong Caddy trust set fails with 502, no HTTP fallback and no logged credentials');
  t.diagnostic('Read-only legacy WAL migration and incomplete-stage rejection, registration and SMS/command dedup preserved');
  cleanup();

  // Exercise the real entrypoint on an internal network with a disposable signing key.
  // No push events here. The APNs bridge cannot reach the Internet.
  const isolated = join(dir, 'isolated.yaml');
  writeFileSync(isolated, JSON.stringify({ services: {
    [service]: { command: ['node', 'private/start.mjs'], restart: 'no' },
  } }));
  const production = (...args) => compose('-f', isolated, ...args);
  // Never edit a previously mounted config in place. Desktop bind mounts can
  // briefly return the old length and a truncated JSON document after a rewrite.
  function syntheticSettings(name, environment, pem) {
    const mount = join(dir, name);
    mkdirSync(mount, { mode: 0o700 });
    writeFileSync(join(mount, 'config.json'), JSON.stringify({ ...settings, APNS_ENVIRONMENT: environment }),
      { mode: 0o600 });
    if (pem) writeFileSync(join(mount, 'AuthKey.p8'), pem, { mode: 0o600 });
    env.AIRSIM_SETTINGS = mount;
  }
  const startupFails = () => assert.throws(() => production('run', '--rm', '--no-deps', service),
    error => error.status === 1 && (error.stderr + error.stdout).includes('Private Relay startup failed'));
  syntheticSettings('missing-key', 'production');
  startupFails();
  const { privateKey } = generateKeyPairSync('ec', { namedCurve: 'prime256v1' });
  const pem = privateKey.export({ type: 'pkcs8', format: 'pem' });
  syntheticSettings('production', 'production', pem);
  initialize();
  production('up', '-d', '--wait', '--wait-timeout', '75');
  await request(register,registration,400);
  await request(register,{...registration,environment:'production'});
  await outbound({...dial,command_id:randomUUID()});
  close();
  checkLogs('production-entrypoint');
  t.diagnostic('Offline production entrypoint verified registration environment and media without APNs egress');
  production('down');
  const valid = env.AIRSIM_RELAY_KEYS;
  const alterKeys = (path, change) => {
    env.AIRSIM_RELAY_KEYS = join(dir, path);
    cpSync(valid, env.AIRSIM_RELAY_KEYS, { recursive: true });
    change(env.AIRSIM_RELAY_KEYS);
    startupFails();
  };
  alterKeys('no-store', root => rmSync(join(root, 'store.key')));
  alterKeys('wrong-store', root => writeFileSync(join(root, 'store.key'), randomBytes(32)));
  alterKeys('wrong-receipt', root => writeFileSync(join(root, 'receipt.key'), randomBytes(32)));
  alterKeys('no-tls', root => rmSync(join(root, 'server.key')));
  env.AIRSIM_RELAY_KEYS = valid;
  syntheticSettings('sandbox', 'sandbox', pem);
  startupFails();
  env.AIRSIM_SETTINGS = join(dir, 'production');
  docker(...run, '--network', 'none', '-v', env.AIRSIM_VOLUME + ':/data', env.AIRSIM_IMAGE, 'node', '-e', `
    const root = '/data/sealed-v1/airsim-ecs-v1-AgentStatusRegistry/';
    const file = require('fs').readdirSync(root).find(f => /^[a-f0-9]{64}[.]sqlite$/.test(f));
    const db = new (require('node:sqlite').DatabaseSync)(root + file);
    db.exec('UPDATE sealed SET body=zeroblob(100) WHERE slot=0');
    db.close();
  `);
  startupFails();
  t.diagnostic('Refused missing/wrong keys, damaged database, sandbox registration and cross-environment volume reuse');
});

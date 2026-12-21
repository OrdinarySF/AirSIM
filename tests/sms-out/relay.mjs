import { execFileSync, spawn } from 'node:child_process';
import { writeFileSync, mkdirSync } from 'node:fs';
import { join } from 'node:path';
import { fixture } from './fixture.mjs';
import { randomUUID } from 'node:crypto';
import assert from 'node:assert/strict';
import { setTimeout as delay } from 'node:timers/promises';

// Only the TLS/WSS transport adapter lives in Node. No LAN client or server exists here.
export async function smsTest(t, { auth, agent_id, heartbeat, status, request, socket, commandPath, close, dir, reg }) {
  const { swift, phone, slots, root } = fixture(auth.device_id, agent_id);
  const markers = [root, Buffer.from(root,'base64'), Buffer.from(root,'base64').toString('base64url'),
    ...slots.map(s => s.id), ...slots.map(s => s.label)];
  function scan(value) {
    const bytes = Buffer.isBuffer(value) ? value : Buffer.from(typeof value === 'string' ? value : JSON.stringify(value));
    for (const marker of markers) assert.ok(!bytes.includes(marker), 'SMS private marker detected');
  }
  async function post(path, body, expected) {
    scan(body);
    const response = await request(path, body, expected);
    scan(response);
    return response;
  }
  const roster = phone('roster').response;
  await post('/v1/events/heartbeat', { ...heartbeat, ...roster }, 202);
  const directory = await status();
  scan(directory);
  const lines = swift('roster', {box:directory.agents[0].sms_out_v1});
  assert.equal(lines.length,2);
  const enqueue = '/v2/commands/enqueue';
  const complete = '/v2/commands/complete';
  const result = '/v2/commands/result';
  const pull = '/v2/commands/pull';
  for (const slot of lines) {
    const index = slot.slot_index;
    const number = index ? '000000991222' : '000000991111';
    const marker = 'synth-private-' + randomUUID();
    const body = marker + (index ? '加密长短信'.repeat(380) : ' English short');
    markers.push(number,marker,'加密长短信'.repeat(3));
    const { request: original, command } = swift('send', { number, body, slot });
    const send = {...auth,...command};
    const query = {...auth, command_id: command.command_id, target_agent_id:agent_id};
    const owner = {...auth,agent_id};
    const receive = index ? null : await socket(commandPath,auth.device_secret);
    await post('/v1/commands/enqueue',send,400);
    await post(enqueue,{...send,sim_account:'override'},400);
    await post(enqueue,{...send,number:'override'},400);
    await post(enqueue,{...send,message:'override'},400);
    const queued = await post(enqueue,send,202);
    assert.equal(queued.agent_connected,!index);
    assert.ok(!queued.result && queued.accepted);
    assert.ok((await post(enqueue,send,202)).duplicate);
    await post(enqueue,{...send,box:send.box+'a'},409);
    await post(result,{...query,target_agent_id:'other'},403);
    const match = item => item.command_id === command.command_id;
    const delivered = receive ? await receive(match) : (await post(pull,owner)).commands.find(match);
    scan(delivered);
    assert.ok(delivered.box === command.box && !('number' in delivered) && !('message' in delivered));
    const first = phone('race',delivered);
    scan(first.log);
    scan(first.response);
    assert.equal(first.calls.length,1);
    const call = first.calls[0];
    assert.ok(call.number === number && call.body === body && call.sub === slot.sub_id);
    assert.equal(call.segments > 1,Boolean(index));
    // Simulate the lost completion: close the socket or abandon the HTTP response,
    // then restart Android and retrieve the same pending request from the Relay.
    close();
    await delay(100);
    const again = index ? (await post(pull,owner)).commands.find(match)
      : await (await socket(commandPath,auth.device_secret))(match);
    scan(again);
    const replay = phone('restart',again);
    assert.equal(replay.calls.length,0);
    scan(replay.response);
    await post(complete,{ ...owner,...replay.response,result:{sent:true} },400);
    await post(complete,{ ...owner,...replay.response,agent_id:'other' },403);
    if (index) {
      await post(complete,{...owner,...replay.response},202);
    } else {
      close();
      const channel = await socket(commandPath,auth.device_secret);
      scan(await channel(match));
      channel.send(replay.response);
    }
    let final;
    for (let i=0;i<20;i++) {
      final = await post(result,query);
      if (final.status === 'completed') break;
      await delay(100);
    }
    assert.equal(final.status,'completed');
    assert.deepEqual(Object.keys(final.result),['box']);
    const receipt = swift('receipt',{ request:original, box:final.result.box });
    assert.deepEqual(receipt,{code:'sent', segments:call.segments});
    close();
    await delay(100);
    t.diagnostic('SMS SIM '+(index+1)+': '+(index?'HTTP pull/complete':'WSS reconnect/complete')+
      ', verified target and body, one system invocation, '+call.segments+' fake segments, authenticated receipt');
  }
  if (process.env.AIRSIM_SMS_SIM) {
    const sim = process.env.AIRSIM_SMS_SIM;
    const run = (...args) => execFileSync('xcrun', ['simctl', ...args], {encoding:'utf8'}).trim();
    const device = Object.values(JSON.parse(run('list','devices','-j')).devices).flat()
      .find(d => d.udid === sim && d.name === 'AirSIM-Disposable-' + process.env.AIRSIM_SMS_RUN);
    assert.ok(device && device.state === 'Booted');
    run('keychain',sim,'add-root-cert',join(dir,'ca.cer'));
    const cache = join(run('get_app_container',sim,'org.example.airsim.personal','data'),'Library','Caches');
    mkdirSync(cache,{recursive:true});
    writeFileSync(join(cache,'local-relay-fixture.json'),JSON.stringify({...reg,sms_test_root:root}),{mode:0o600});
    markers.push('SIMULATOR-ENGLISH','模拟器长短信','000000551100','000000551101');
    const child = spawn('xcodebuild',['-project','AirSIM.xcodeproj','-scheme','AirSIM',
      '-destination','platform=iOS Simulator,id='+sim, '-derivedDataPath',process.env.AIRSIM_SMS_DD,
      '-parallel-testing-enabled','NO','CODE_SIGNING_ALLOWED=NO',
      '-only-testing:AirSIMTests/PersonalClientTests/testLoopbackRelayRegistration','test-without-building'],
      {cwd: new URL('../../iOS/',import.meta.url), timeout: 95000});
    let output = '';
    for (const stream of [child.stdout,child.stderr]) stream.on('data',b=> {output += b.toString();});
    const finished = new Promise(resolve => child.on('exit',resolve));
    const ids = new Set();
    while (child.exitCode === null && !child.signalCode) {
      const batch = await post(pull, {...auth,agent_id});
      for (const item of batch.commands) {
        assert.equal(item.type,'sms_out_v1');
        const delivered = phone('simulator',item);
        scan(delivered.response);
        for (const call of delivered.calls) {
          const index = ids.size;
          assert.ok(index < 2 && call.sub === 41+index && call.number === '00000055110'+index &&
            call.body === (index ? '模拟器长短信'.repeat(200) : 'SIMULATOR-ENGLISH'));
          ids.add(item.command_id);
        }
        await post(complete,{ ...auth,agent_id,...delivered.response },202);
      }
      await delay(350);
    }
    const code = await finished;
    scan(output);
    if (code !== 0 || ids.size !== 2) {
      for (const line of output.split('\n').filter(s=>/error:|failed|skipped/.test(s))) t.diagnostic(line.slice(0,180));
      assert.fail('isolated Duo integration did not complete');
    }
    t.diagnostic('Duo simulator: Swift URLSession sent both lines and verified original + recovered receipts; two calls.');
  }
  t.diagnostic('Scanned HTTPS payloads, WSS, Android log and sealed roster. Log and volume scans follow.');
  return scan;
}

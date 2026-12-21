// The CLI pipes and ws clients stay outside the Relay. No test key crosses HTTPS/WSS.
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { randomBytes, randomUUID } from 'node:crypto';
import { createInterface } from 'node:readline';
import { setTimeout as delay } from 'node:timers/promises';
import { resolve } from 'node:path';

function endpoint(t, file, args) {
  const child = spawn(file, args, { cwd: resolve(import.meta.dirname, '../..'), stdio: ['pipe', 'pipe', 'inherit'] });
  t.after(() => child.kill());
  const output = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
  return async input => {
    child.stdin.write(JSON.stringify(input) + '\n');
    const { value, done } = await output.next();
    assert.ok(!done, 'voice endpoint exited');
    return JSON.parse(value);
  };
}

export async function voiceTest(t, device_id, agent_id, dial) {
  const swift = endpoint(t, process.env.AIRSIM_VOICE_TEST, []);
  const java = endpoint(t, 'android/phone-control-app/test-voice.sh', ['cli']);
  const binding = { root: randomBytes(32).toString('base64url'), device_id, agent_id };
  const reset = async identity => {
    for (const endpoint of [swift, java]) {
      assert.equal((await endpoint({ ...binding, ...identity })).status, 'ready');
    }
  };
  await reset({ call_id: 'preflight', call_uuid: randomUUID(), generation: 1, direction: 'outgoing' });
  Object.assign(dial, await swift({ dial: { command_id: dial.command_id, number: dial.number, sim_account: dial.sim_account } }));

  async function verifyDial(command) {
    const { type, number, sim_account, command_id, voice_time, voice_dial, call } = command;
    const { call_id, call_uuid, generation, direction } = call;
    const signed = { type, number, sim_account, command_id, voice_time, voice_dial, call: { call_id, call_uuid, generation, direction } };
    assert.equal((await java({ dial: signed })).status, 'verified');
    for (const change of [{ number: '000001' }, { sim_account: '' }, { voice_time: 0 }, { voice_dial: '' }]) {
      assert.equal((await java({ dial: { ...signed, ...change } })).status, 'voice_error');
    }
    t.diagnostic('ASV1 Swift dial verified by Java after HTTPS enqueue / WSS delivery, modified number and SIM refused');
  }

  async function run(call, direction, connect) {
    const identity = { call_id: call.call_id, call_uuid: call.call_uuid, generation: 1, direction };
    let lastWire;
    const times = [];
    // Keep the Android session alive for the first reconnect. The next one replaces both peers.
    const rounds = direction === 'outgoing' ? 3 : 1;
    let android, previousConnection;
    for (let round = 0; round < rounds; round++) {
      if (round === 1) {
        assert.equal((await swift({ ...binding, ...identity })).status, 'ready');
      } else {
        await reset(identity);
        android = await connect('agent');
      }
      const ios = await connect('iphone');
      const peer = await android.receive(m => m.event === 'peer_connected' && m.role === 'iphone');
      assert.match(peer.connection_id, /^[a-f0-9-]{36}$/);
      assert.notEqual(peer.connection_id, previousConnection);
      previousConnection = peer.connection_id;
      if (round === 1) {
        // Simulate the Android pump still writing under the old session. Even after
        // ownership is inherited this must not reach the new iPhone's receive queue.
        const old = await java({ seal: randomBytes(320).toString('base64url') });
        assert.ok(old.wire);
        android.ws.send(Buffer.from(old.wire, 'base64url'));
      }
      async function forward(from, to, message, key) {
        from.ws.send(JSON.stringify(message));
        return to.receive(m => m[key] === message[key]);
      }
      const hello = await swift({ status: 'hello' });
      const routed = await forward(ios, android, { ...hello, connection_id: 'forged' }, 'action');
      assert.equal(routed.connection_id, peer.connection_id);
      const challenge = await java(routed);
      assert.equal(challenge.status, 'voice_challenge');
      const receivedChallenge = await forward(android, ios, challenge, 'status');
      assert.equal((await swift({ ...receivedChallenge, voice_mac: challenge.voice_i })).status, 'voice_error');
      const answer = await swift(receivedChallenge);
      assert.equal(answer.action, 'answer');
      const before = randomBytes(320).toString('base64url');
      for (const peer of [swift, java]) {
        assert.equal((await peer({ seal: before })).status, 'voice_error');
      }
      const receivedAnswer = await forward(ios, android, answer, 'action');
      assert.equal(receivedAnswer.connection_id, peer.connection_id);
      assert.equal((await java({ ...receivedAnswer, voice_mac: challenge.voice_mac })).status, 'voice_error');
      const ack = await java(receivedAnswer);
      assert.equal(ack.status, 'answer_ok');
      assert.equal((await swift(await forward(android, ios, ack, 'status'))).status, 'verified');
      const active = await java({ active: true });
      assert.equal(active.status, 'active');
      assert.equal((await swift(await forward(android, ios, active, 'status'))).status, 'verified');
      if (lastWire) assert.equal((await java({ open: lastWire })).status, 'voice_error');

      const start = performance.now();
      for (let n = 0; n < 50; n++) {
        const wait = start + n * 20 - performance.now();
        if (wait > 0) await delay(wait);
        const began = performance.now();
        const up = randomBytes(320), down = randomBytes(320);
        const [sealedUp, sealedDown] = await Promise.all([
          swift({ seal: up.toString('base64url') }), java({ seal: down.toString('base64url') }),
        ]);
        ios.ws.send(Buffer.from(sealedUp.wire, 'base64url'));
        android.ws.send(Buffer.from(sealedDown.wire, 'base64url'));
        const [onAndroid, onIOS] = await Promise.all([android.receive(Buffer.isBuffer), ios.receive(Buffer.isBuffer)]);
        for (const [wire, sealed, plain, dir] of [[onAndroid, sealedUp, up, 1], [onIOS, sealedDown, down, 2]]) {
          assert.ok(wire.length === 349 && wire.toString('ascii', 0, 4) === 'ASV1' && wire[4] === dir);
          assert.ok(wire.readBigUInt64BE(5) === BigInt(n) && !wire.includes(plain));
          assert.ok(wire.toString('base64url') === sealed.wire, 'opaque forwarding');
        }
        const [iosRx, androidRx] = await Promise.all([
          swift({ open: onIOS.toString('base64url') }), java({ open: onAndroid.toString('base64url') }),
        ]);
        assert.ok(iosRx.pcm === down.toString('base64url') && androidRx.pcm === up.toString('base64url'));
        lastWire = sealedUp.wire;
        times.push(performance.now() - began);
      }
      for (const [from, to, sender, recipient] of [[ios, android, swift, java], [android, ios, java, swift]]) {
        const { wire } = await sender({ seal: before });
        const changed = Buffer.from(wire, 'base64url');
        changed[13] ^= 1;
        // The private relay filters malformed frames; also check both receivers
        // independently. The next intact frame proves nothing leaked ahead of it.
        for (const invalid of [changed.subarray(1), Buffer.alloc(320), Buffer.alloc(340)]) {
          from.ws.send(invalid);
          assert.equal((await recipient({ open: invalid.toString('base64url') })).status, 'voice_error');
        }
        for (const invalid of [changed]) {
          from.ws.send(invalid);
          const received = await to.receive(Buffer.isBuffer);
          assert.equal((await recipient({ open: received.toString('base64url') })).status, 'voice_error');
        }
        assert.ok((await recipient({ open: wire })).pcm === before);
        assert.equal((await recipient({ open: wire })).status, 'voice_error');
      }
      // Leave the first iPhone open for live replacement. Its delayed close must
      // never surface as a disconnect for the next iPhone on the surviving agent.
      if (round !== 0 || rounds === 1) {
        ios.ws.close();
        const end = await android.receive(m => m.event === 'peer_disconnected' && m.role === 'iphone');
        assert.equal(end.connection_id, peer.connection_id);
        android.ws.close();
      }
    }
    times.sort((a, b) => a - b);
    t.diagnostic('ASV1 ' + direction + ' sessions=' + rounds + ' duplex pairs=' + times.length +
      ' bytes=349 exact recovery, scoped reconnect and rejection checks passed, local duplex p95=' + times[Math.floor(times.length * .95)].toFixed(2) + ' ms');
  }
  return { verifyDial, run };
}

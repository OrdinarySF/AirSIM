import test from 'node:test';
import assert from 'node:assert/strict';
import { randomBytes, randomUUID } from 'node:crypto';
import { seal, open, terminalRecord, samePayload, sealedStore, receiptKey } from '../private/sealed.mjs';
import outbound from '../outbound.mjs';

const keys = Object.fromEntries(['STORE', 'RECEIPT', 'INTENT'].map(kind =>
  ['PRIVATE_' + kind + '_KEY', randomBytes(32).toString('hex')]));

test('private AES-GCM rejects corruption, mismatched context and key', () => {
  const root = randomBytes(32), aad = randomBytes(32), data = { marker: randomUUID() };
  const a = seal(root, aad, data);
  assert.ok(!a.includes(data.marker) && !a.equals(seal(root, aad, data)));
  assert.ok(open(root, aad, a).marker === data.marker);
  assert.throws(() => open(root, randomBytes(32), a));
  assert.throws(() => open(randomBytes(32), aad, a));
  for (const n of [0, 32, 44, a.length - 1]) {
    const copy = Buffer.from(a);
    copy[n] ^= 1;
    assert.throws(() => open(root, aad, copy));
  }
  assert.throws(() => open(root, aad, a.subarray(0, 50)));
});

test('private terminal records forget payload and retry traces while retaining idempotence and results', () => {
  for (const [type, field] of [['dial', 'number'], ['dtmf', 'number'], ['sms_out_v1', 'box'], ['sealed', 'box']]) {
    for (const status of ['completed', 'expired', 'failed']) {
      const marker = randomUUID();
      const command = { type, command_id: randomUUID(), [field]: marker, voice_dial: marker, sim_account: marker };
      const record = { command, status, attempts: 2, retry_count: 3, result: { box: randomUUID() } };
      const terminal = terminalRecord(keys, record);
      assert.ok(!JSON.stringify(terminal).includes(marker));
      assert.ok(!('attempts' in terminal) && !('retry_count' in terminal));
      assert.ok(terminal.result.box === record.result.box && samePayload(keys, terminal, command));
      assert.ok(!samePayload(keys, terminal, { ...command, [field]: randomUUID() }));
      assert.ok(!samePayload(keys, terminal, { ...command, sim_account: randomUUID() }));
      if (type === 'sealed') assert.ok(!samePayload(keys, terminal, {...command, target_agent_id: randomUUID()}));
      assert.ok(terminalRecord(keys, terminal) === terminal);
      assert.ok(terminalRecord(keys, { ...record, status: 'delivered' }).command[field] === marker);
    }
  }
});

test('opaque key names and authenticated buckets preserve paging, fail on missing or swapped rows', () => {
  const rows = new Map();
  const state = { id: 'synthetic-object', storage: {
    transactionSync: fn => fn(),
    sql: { exec(sql, n, body) {
      if (sql.startsWith('INSERT')) rows.set(n, body);
      if (sql.startsWith('SELECT')) return { one: () => ({ body: rows.get(n) }) };
    } },
  } };
  const store = sealedStore(state, keys, 'AgentStatusRegistry', []);
  const marker = randomUUID();
  const name = 'dedupe:sms:' + marker;
  const receipt = receiptKey(keys, name);
  store.put(name, { value: '1' });
  assert.ok(receipt.startsWith('receipt:') && !receipt.includes(marker));
  assert.equal(store.get(name).value, '1');
  for (const key of ['heartbeat:2', 'heartbeat:1']) store.put(key, marker);
  assert.deepEqual([...store.list({ prefix: 'heartbeat:', startAfter: 'heartbeat:1', limit: 1 }).keys()], ['heartbeat:2']);
  for (const bytes of rows.values()) assert.ok(!bytes.includes(marker));
  assert.ok(store.delete(receipt) && !store.get(name));
  const original = rows.get(1);
  rows.set(1, rows.get(0));
  assert.throws(() => store.list());
  rows.set(1, original);
  rows.delete(0);
  assert.throws(() => store.list());
});

test('private push IPC allows only Apple device POST and provider headers', async () => {
  const env = { APNS_HTTP: { fetch(request) {
    assert.deepEqual([...request.headers.keys()].sort(), ['apns-topic', 'authorization', 'x-airsim-apns-origin']);
    return new Response(null, { status: 204 });
  } } };
  const path = '/3/device/' + randomBytes(32).toString('hex');
  const req = (target, method = 'POST') => outbound.fetch(new Request(target, { method, headers: {
    'x-airsim-device-id': randomUUID(), 'apns-topic': 'test.local', 'apns-debug': 'test',
    'authorization': 'bearer ' + randomUUID(), 'cookie': 'test', 'x-airsim-apns-origin': 'invalid',
  } }), env);
  const url = 'https://api.sandbox.push.apple.com' + path;
  assert.equal((await req(url)).status, 204);
  for (const [other, method] of [[url, 'GET'], [url + '?sensitive'], ['https://invalid.local' + path],
    ['https://api.push.apple.com:8443' + path], ['http://api.push.apple.com' + path]]) {
    assert.equal((await req(other, method)).status, 403);
  }
});

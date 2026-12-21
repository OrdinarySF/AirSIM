import { createHash, hkdfSync } from 'node:crypto';
import { once } from 'node:events';
import { spawn } from 'node:child_process';
import { closeSync, cpSync, existsSync, fsyncSync, lstatSync, mkdirSync, mkdtempSync, openSync,
  readFileSync, readdirSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { setTimeout as delay } from 'node:timers/promises';
import { isDeepStrictEqual } from 'node:util';
import { seal, open, terminalRecord } from './sealed.mjs';
import { checkSettings, matchesID } from './settings.mjs';

const kinds = ['AgentStatusRegistry', 'LocalKV', 'DeviceCommandSession'];
const directory = '/data/sealed-v1';
const stage = '/data/.building';
const q = JSON.stringify;
const check = ok => { if (!ok) throw new Error('Invalid private volume'); };
const sha = value => createHash('sha256').update(value).digest('hex');
const read = path => readFileSync(path, 'utf8');

export function scopeOf(config) {
  return sha(q([config.PRIVATE_DEVICE_ID, config.PRIVATE_ORIGIN, config.ALLOWED_BUNDLE_ID,
    config.APNS_ENVIRONMENT, config.APNS_TEAM_ID]));
}

function key(path) {
  const stat = lstatSync(path);
  check(stat.isFile() && stat.size === 32 && !(stat.mode & 0o077));
  const value = readFileSync(path);
  check(value.length === 32 && !value.equals(Buffer.alloc(32)));
  return value;
}

function bindings(config) {
  const store = key('/run/airsim/store.key'), receipt = key('/run/airsim/receipt.key');
  check(!store.equals(receipt));
  const scope = scopeOf(config);
  const derive = (secret, use) => Buffer.from(hkdfSync('sha256', secret, scope, 'AirSIM/private/v1/' + use, 32)).toString('hex');
  const PRIVATE_RECEIPT_KEY = derive(receipt, 'receipts');
  return {
    PRIVATE_DEVICE_ID: config.PRIVATE_DEVICE_ID, PRIVATE_RECEIPT_KEY,
    PRIVATE_INTENT_KEY: derive(receipt, 'intent'),
    PRIVATE_MEDIA_KEY: derive(store, 'media'),
    PRIVATE_STORE_KEY: derive(store, 'store/' + sha(PRIVATE_RECEIPT_KEY)),
  };
}

function transferConfig(mode, data, keys) {
  const modules = ['transfer.mjs', 'sealed.mjs'].map(name =>
    `(name = ${q(name)}, esModule = ${q(read(new URL(name, import.meta.url)))})`);
  const namespaces = kinds.map(name =>
    `(className = ${q(name)}, uniqueKey = ${q('airsim-ecs-v1-' + name)}, enableSql = true)`);
  const vars = Object.entries({ ...keys, MODE: mode }).map(([name, text]) =>
    `(name = ${q(name)}, text = ${q(text)})`);
  const refs = kinds.map(name => `(name = ${q(name)}, durableObjectNamespace = ${q(name)})`);
  return `using Workerd = import "/workerd/workerd.capnp";
    const config :Workerd.Config = (
      services = [
        (name = "transfer", worker = (modules = [${modules}], compatibilityDate = "2026-08-20",
          compatibilityFlags = ["nodejs_compat"], bindings = [${[...vars, ...refs]}],
          durableObjectNamespaces = [${namespaces}], durableObjectStorage = (localDisk = "data"))),
        (name = "data", disk = (path = ${q(data)}, writable = true))],
      sockets = [(name = "transfer", address = "127.0.0.1:8791", http = (), service = "transfer")]);`;
}

// Only a single phone is allowed. Never silently discard a second command
// object or silently create an empty replacement for a truncated database.
function inventory(root, legacy) {
  const files = [];
  for (const entry of readdirSync(root, { withFileTypes: true })) {
    if (legacy && entry.name === '.private-scope' && entry.isFile()) continue;
    const kind = entry.name.slice('airsim-ecs-v1-'.length);
    check(entry.isDirectory() && entry.name === 'airsim-ecs-v1-' + kind && [...kinds, 'CallMediaSession'].includes(kind));
    for (const file of readdirSync(join(root, entry.name), { withFileTypes: true })) {
      check(file.isFile() && /^(metadata|[a-f0-9]{64})\.sqlite(-wal|-shm)?$/.test(file.name));
      if (kind !== 'CallMediaSession' && !file.name.startsWith('metadata.')) {
        files.push([kind, file.name]);
      }
    }
  }
  return files;
}

async function transfer(mode, data, keys, source = {}) {
  const files = inventory(data, mode === 'legacy');
  const work = mkdtempSync('/tmp/transfer-');
  const file = join(work, 'offline.capnp');
  writeFileSync(file, transferConfig(mode, data, keys), { mode: 0o600 });
  const child = spawn('node_modules/.bin/workerd', ['serve', file], { stdio: 'ignore' });
  const exit = once(child, 'exit');
  try {
    const url = 'http://127.0.0.1:8791/volume';
    let ready = false;
    for (let i = 0; i < 200 && child.exitCode === null; ++i) {
      try {
        const probe = await fetch(url, { signal: AbortSignal.timeout(500) });
        if (probe.status === 404) { ready = true; break; }
      } catch {}
      await delay(40);
    }
    check(ready);
    const response = await fetch(url, { method: 'POST', body: q(source), signal: AbortSignal.timeout(30000) });
    check(response.ok);
    const { snapshot, objects } = await response.json();
    for (const [kind, name] of files) {
      check(name.startsWith(objects[kind] + '.sqlite') &&
        files.some(([k, f]) => k === kind && f === objects[kind] + '.sqlite'));
    }
    if (mode === 'verify') {
      for (const kind of kinds) check(files.some(([k]) => k === kind));
    }
    return snapshot;
  } finally {
    child.kill('SIGTERM');
    const timer = setTimeout(() => child.kill('SIGKILL'), 3000);
    await exit;
    clearTimeout(timer);
    rmSync(work, { recursive: true });
  }
}

async function copySnapshot(root, keys, legacy = false) {
  inventory(root, legacy);
  const copy = mkdtempSync('/tmp/offline-');
  try {
    cpSync(root, copy, { recursive: true });
    return await transfer(legacy ? 'legacy' : 'verify', copy, keys);
  } finally { rmSync(copy, { recursive: true }); }
}

function syncDir(path) {
  const fd = openSync(path, 'r');
  try { fsyncSync(fd); } finally { closeSync(fd); }
}

function checkVolume() {
  const entries = readdirSync('/data');
  check(entries.length === 1 && entries[0] === 'sealed-v1' && lstatSync(directory).isDirectory());
}

function registration(snapshot, config) {
  const { PRIVATE_DEVICE_ID: id, PRIVATE_DEVICE_VERIFIER: supplied } = config;
  const status = new Map(snapshot.AgentStatusRegistry);
  const mirror = new Map(snapshot.LocalKV);
  const name = 'device:' + id;
  const values = [];
  if (status.has('private:bootstrap')) values.push(status.get('private:bootstrap'));
  for (const [key, value] of [...status, ...mirror]) {
    if (!key.startsWith('device:')) continue;
    const record = typeof value?.value === 'string' ? JSON.parse(value.value) : value;
    check(key === name && record.device_id === id);
    values.push(record.secret_hash);
  }
  // A configuration edit must never enroll a device or replace an existing
  // binding. The configured verifier is only a consistency check after init.
  if (supplied !== undefined) check(values.length && values.every(v => v === supplied));
  check(values.every(v => matchesID(v, id) && v === values[0]));
  return status.get('private:bootstrap');
}

export async function unlock(config) {
  checkVolume();
  const keys = bindings(config);
  // Verify every bucket before exposing the first live socket. No snapshot
  // endpoint exists once the real service is running.
  const snapshot = await transfer('verify', directory, keys);
  return { ...keys, PRIVATE_DEVICE_VERIFIER: registration(snapshot, config) };
}

function prepare(snapshot, keys) {
  for (const kind of kinds) {
    check(Array.isArray(snapshot[kind]));
    snapshot[kind] = snapshot[kind].filter(([key, item]) => {
      if (key.startsWith('dashboard:') || key.startsWith('rate:')) return false;
      const commands = kind === 'DeviceCommandSession';
      const expiry = kind === 'LocalKV' ? item.expiration : item.expires_at_ms;
      if (commands) {
        check(Number.isFinite(expiry) && item.command?.command_id &&
          key === (item.command.type === 'sealed' ? 'sealed-command:' : 'command:') + item.command.command_id);
        if (item.command.type === 'sealed') {
          check(item.command.target_agent_id && (item.command.box || item.private_intent));
        }
        // No implicit replay of a pending side effect on an imported snapshot.
        if (['pending', 'delivered'].includes(item.status)) {
          check(expiry <= Date.now());
          item.status = 'expired';
          item.completed_at_ms = expiry;
        }
        if (item.command?.type === 'send_sms') {
          check(expiry <= Date.now());
          return false;
        }
      }
      return !Number.isFinite(expiry) || expiry + (commands ? 600000 : 0) > Date.now();
    }).map(([key, item]) => [key, kind === 'DeviceCommandSession' ? terminalRecord(keys, item) : item])
      .sort(([a], [b]) => a < b ? -1 : a > b ? 1 : 0);
  }
  return snapshot;
}

async function run(op) {
  process.umask(0o077);
  const input = JSON.parse(read('/settings/config.json'));
  const config = checkSettings(input, input.APNS_ENVIRONMENT === 'mock');
  const keys = bindings(config);
  if (op === 'local-init') {
    check(config.APNS_ENVIRONMENT === 'mock');
    if (existsSync(directory)) { checkVolume(); return; }
    op = 'init';
  }
  const backup = () => {
    const secret = key('/run/backup.key');
    for (const name of ['store', 'receipt']) check(!secret.equals(key('/run/airsim/' + name + '.key')));
    return [secret, Buffer.from(q(['AirSIM/backup/1', scopeOf(config), sha(keys.PRIVATE_RECEIPT_KEY)]))];
  };
  if (op === 'backup' || op === 'verify') {
    checkVolume();
    const snapshot = await copySnapshot(directory, keys);
    registration(snapshot, config);
    if (op === 'backup') {
      const bytes = seal(...backup(), snapshot);
      await new Promise((resolve, reject) => process.stdout.write(bytes, err => err ? reject(err) : resolve()));
    }
    return;
  }
  check(['init', 'migrate', 'restore'].includes(op));
  check(readdirSync('/data').length === 0);
  let snapshot;
  if (op === 'init') {
    check(config.PRIVATE_DEVICE_VERIFIER);
    snapshot = Object.fromEntries(kinds.map(k => [k, []]));
    snapshot.AgentStatusRegistry.push(['private:bootstrap', config.PRIVATE_DEVICE_VERIFIER]);
  } else if (op === 'migrate') {
    check(read('/legacy/.private-scope') === scopeOf(config));
    snapshot = await copySnapshot('/legacy', keys, true);
  } else {
    const chunks = [];
    for await (const chunk of process.stdin) chunks.push(chunk);
    snapshot = open(...backup(), Buffer.concat(chunks));
  }
  registration(snapshot, config);
  prepare(snapshot, keys);
  mkdirSync(stage, { mode: 0o700 });
  check(isDeepStrictEqual(snapshot, await transfer('import', stage, keys, snapshot)));
  check(isDeepStrictEqual(snapshot, await transfer('verify', stage, keys)));
  for (const kind of kinds) syncDir(join(stage, 'airsim-ecs-v1-' + kind));
  syncDir(stage);
  renameSync(stage, directory);
  syncDir('/data');
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  try { await run(process.argv[2]); }
  catch {
    console.error('Private volume operation failed. Check keys, scope, source integrity, pending jobs and empty destination.');
    process.exit(1);
  }
}

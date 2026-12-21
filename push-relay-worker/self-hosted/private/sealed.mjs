// Private workerd adapter only. One small personal installation per volume.
// Native SQL transactions and alarms stay with the owning Durable Object.
import { Buffer } from 'node:buffer';
import { createCipheriv, createDecipheriv, createHmac, hkdfSync, randomBytes } from 'node:crypto';

const version = 'AirSIM/private/storage/1';
const buckets = 64;
const context = (...fields) => Buffer.from(JSON.stringify([version, ...fields]));
const derive = (root, salt, info) => Buffer.from(hkdfSync('sha256', root, salt, info, 32));
const index = (key, name) => createHmac('sha256', key).update(name).digest();

// A fresh per-write key also isolates nonce spaces after a crash or restore.
export function seal(root, aad, value) {
  const salt = randomBytes(32), iv = randomBytes(12);
  const cipher = createCipheriv('aes-256-gcm', derive(root, salt, aad), iv);
  cipher.setAAD(aad);
  const body = cipher.update(JSON.stringify(value), 'utf8');
  return Buffer.concat([salt, iv, body, cipher.final(), cipher.getAuthTag()]);
}

export function open(root, aad, data) {
  const raw = Buffer.from(data);
  if (raw.length <= 60) throw new Error('Truncated sealed record');
  const key = derive(root, raw.subarray(0, 32), aad);
  const cipher = createDecipheriv('aes-256-gcm', key, raw.subarray(32, 44), { authTagLength: 16 });
  cipher.setAAD(aad);
  cipher.setAuthTag(raw.subarray(-16));
  const plain = Buffer.concat([cipher.update(raw.subarray(44, -16)), cipher.final()]);
  return JSON.parse(plain.toString('utf8'));
}

export function mediaID(env, id) {
  return index(Buffer.from(env.PRIVATE_MEDIA_KEY, 'hex'), id).toString('hex');
}

// No persistent copy of SMS/call receipt IDs. The receipt key is independent
// of the volume key so it can be kept when re-encrypting an existing dataset.
export function receiptKey(env, key) {
  if (!key.startsWith('dedupe:')) return key;
  return 'receipt:' + index(Buffer.from(env.PRIVATE_RECEIPT_KEY, 'hex'), key).toString('hex');
}

// The command owner still needs routing, linked completion IDs, the result
// and (for a dial retry) the original call descriptor. A terminal record
// never needs the request body for delivery again.
function fingerprint(env, command) {
  return index(Buffer.from(env.PRIVATE_INTENT_KEY, 'hex'), JSON.stringify([
    command.command_id, command.type, command.number, command.sim_account || '', command.box,
    ...(command.type === 'sealed' ? [command.target_agent_id] : []),
  ])).toString('hex');
}

export function terminalRecord(env, value) {
  if (!['completed', 'failed', 'expired'].includes(value.status) || value.private_intent) return value;
  const command = { ...value.command };
  const record = { ...value, command };
  for (const field of ['accepted_at', 'created_at_ms', 'completed_at', 'delivered_at', 'attempts',
    'retry_count', 'rescue_due_at_ms']) delete record[field];
  for (const field of ['voice_time', 'voice_dial', 'issued_at', 'expires_at']) delete command[field];
  if (['dial', 'dtmf', 'sms_out_v1', 'sealed'].includes(command.type)) {
    record.private_intent = fingerprint(env, command);
    for (const field of ['number', 'sim_account', 'box']) delete command[field];
  }
  return record;
}

export function samePayload(env, record, offer) {
  return record.private_intent === fingerprint(env, offer);
}

export function sealedStore(state, env, kind, initial) {
  const raw = state.storage;
  const sql = raw.sql;
  const id = state.id.toString();
  const root = Buffer.from(env.PRIVATE_STORE_KEY, 'hex');
  const lookup = derive(root, Buffer.alloc(32), context(kind, id, 'index'));
  const slot = key => index(lookup, key)[0] % buckets;
  const aad = n => context(kind, id, 'data', n);
  // Encrypt both logical names and values. Even empty buckets are authenticated,
  // so a missing row cannot be mistaken for a fresh registry or unused ID.
  function load(n) {
    const row = sql.exec('SELECT body FROM sealed WHERE slot=?', n).one();
    return new Map(open(root, aad(n), row.body));
  }
  function save(n, rows) {
    sql.exec('INSERT OR REPLACE INTO sealed(slot,body) VALUES (?,?)', n, seal(root, aad(n), [...rows]));
  }
  if (initial !== undefined) {
    const groups = Array.from({ length: buckets }, () => new Map());
    for (const [key, value] of initial) {
      const group = groups[slot(key)];
      if (group.has(key)) throw new Error('Duplicate entry');
      group.set(key, value);
    }
    raw.transactionSync(() => {
      sql.exec('CREATE TABLE sealed (slot INTEGER PRIMARY KEY, body BLOB NOT NULL)');
      groups.forEach((rows, n) => save(n, rows));
    });
  }
  function change(key, update) {
    const name = receiptKey(env, key);
    const n = slot(name);
    const rows = load(n);
    const result = update(rows, name);
    save(n, rows);
    return result;
  }
  const store = {
    get(key) {
      const name = receiptKey(env, key);
      return load(slot(name)).get(name);
    },
    put(key, value) {
      if (key.startsWith('dashboard:')) return;
      if (kind === 'AgentStatusRegistry' && key.startsWith('device:')) {
        return raw.transactionSync(() => {
          const expected = store.get(key)?.secret_hash ?? store.get('private:bootstrap');
          if (expected && expected !== value.secret_hash) throw new Error('Binding conflict');
          change(key, (rows, name) => { rows.set(name, value); });
          store.delete('private:bootstrap');
        });
      }
      change(key, (rows, name) => {
        rows.set(name, kind === 'DeviceCommandSession' ? terminalRecord(env, value) : value);
      });
    },
    delete(key) { return change(key, (rows, name) => rows.delete(name)); },
    list({ prefix = '', startAfter = '', limit = Infinity } = {}) {
      const entries = [];
      for (let n = 0; n < buckets; ++n) {
        for (const [key, value] of load(n)) {
          if (typeof key !== 'string' || slot(key) !== n) throw new Error('Invalid sealed index');
          if (key.startsWith(prefix) && key > startAfter) entries.push([key, value]);
        }
      }
      entries.sort(([a], [b]) => a < b ? -1 : a > b ? 1 : 0);
      return new Map(entries.slice(0, limit));
    },
    // SQLite DO transactions also encompass direct SQL on this object's storage.
    transaction(fn) { return raw.transaction(() => fn(store)); },
    getAlarm() { return raw.getAlarm(); },
    setAlarm(time) { return raw.setAlarm(time); },
    deleteAlarm() { return raw.deleteAlarm(); },
  };
  return store;
}

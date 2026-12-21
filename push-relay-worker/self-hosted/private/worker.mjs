// Only this Compose profile uses this entrypoint. Keep the Cloudflare and ECS adapters intact.
import app, { AgentStatusRegistry as Registry, DeviceCommandSession as Commands, Maintenance as Cleanup, LocalKV as KV } from '../entry.mjs';
import { privateFetch, registry, completion } from '../../src/private-cloud.mjs';
import { kvBinding } from '../kv.mjs';
import { sealedStore, mediaID, samePayload } from './sealed.mjs';
export { CallMediaSession } from '../../src/private-cloud.mjs';

export class LocalKV extends KV {
  constructor(state, env) {
    super(state, env);
    this.storage = sealedStore(state, env, 'LocalKV');
  }
}

// workerd persists actor names in its alarm database. Never use a phone
// identifier as the name of the single private command object.
function privateBindings(env) {
  const wrap = (ns, name) => ({
    idFromName: id => ns.idFromName(name(id)),
    get: id => ns.get(id),
  });
  return {
    ...env,
    COMMANDS: wrap(env.COMMANDS, id => {
      if (id !== env.PRIVATE_DEVICE_ID) throw new Error('Invalid command scope');
      return 'private-commands';
    }),
    MEDIA: wrap(env.MEDIA, id => mediaID(env, id)),
  };
}

// Upstream lazily removes expired records on access or agent reconnect. A personal
// instance can go days without a reconnect and has no dashboard readers.
const sweep = 'https://retention.internal/expired';
async function removeExpired(storage, graceMs) {
  const cutoff = Date.now() - graceMs;
  let startAfter;
  for (;;) {
    const page = await storage.list({ limit: 128, ...(startAfter ? { startAfter } : {}) });
    for (const [key, item] of page) {
      startAfter = key;
      const stale = key.startsWith('heartbeat:') && Number.isFinite(item?.received_at_ms) &&
        item.received_at_ms <= cutoff - 30 * 86400000;
      if (stale || (Number.isFinite(item?.expires_at_ms) && item.expires_at_ms <= cutoff)) await storage.delete(key);
    }
    if (page.size < 128) return new Response(null, { status: 204 });
  }
}

export class AgentStatusRegistry extends Registry {
  constructor(state, env) {
    super(state, env);
    this.storage = sealedStore(state, env, 'AgentStatusRegistry');
  }
  async fetch(request) {
    if (request.url === sweep) return removeExpired(this.storage, 0);
    if (request.url === 'https://status.internal/events') return new Response(null, { status: 204 });
    return (await registry(this.storage,request)) ?? super.fetch(request);
  }
}

export class DeviceCommandSession extends Commands {
  constructor(state, env) {
    super(state, env);
    this.storage = sealedStore(state, env, 'DeviceCommandSession');
    this.intentKeys = { PRIVATE_INTENT_KEY: env.PRIVATE_INTENT_KEY };
  }
  completeCommand(value, agent) {
    return completion(value) ? super.completeCommand(value, agent) : false;
  }
  // sealedStore applies the keyed fingerprint and strips terminal payloads
  // atomically. The shared adapter must not discard the input before that.
  async retirePayload() {}
  async dispatch(request) {
    if (request.url === sweep) return removeExpired(this.storage, 600000);
    if (new URL(request.url).pathname !== '/enqueue') return super.dispatch(request);
    const offer = await request.clone().json();
    if (this.storage.get('command:' + offer.command_id)) return deny(409);
    const key = this.prefix + offer.command_id;
    const storage = this.storage;
    const record = storage.get(key);
    if (!record?.private_intent) return super.dispatch(request);
    if (!samePayload(this.intentKeys, record, offer)) {
      return Response.json({ error: 'command id belongs to another operation' }, { status: 409 });
    }
    record.command.box = offer.box;
    this.storage = { ...storage, get: name => name === key ? record : storage.get(name) };
    try { return await super.dispatch(request); }
    finally { this.storage = storage; }
  }
}

export class Maintenance extends Cleanup {
  async fetch(request) {
    if (request.method === 'GET' && new URL(request.url).pathname === '/healthz') {
      return app.fetch(request, this.env, this.ctx);
    }
    // Legacy dashboard pruning cannot infer offline state from sealed heartbeats
    // and must never delete the pinned verifier of the only device.
    if (request.method !== 'POST' || !['/scheduled','/sweep'].includes(new URL(request.url).pathname)) return deny(404);
    for (const [ns, id] of [[this.env.STATUS, 'agent-heartbeats'], [this.env.COMMANDS, 'private-commands']]) {
      const result = await ns.get(ns.idFromName(id)).fetch(sweep);
      if (!result.ok) return new Response(null, { status: 503 });
    }
    return Response.json({ok:true});
  }
}

const deny = status => new Response(null, { status });
export default {
  async fetch(request, env, ctx) {
    const { origin, pathname } = new URL(request.url);
    const origins = new Set([env.PRIVATE_ORIGIN,
      ...String(env.PRIVATE_ORIGIN_ALIASES || '').split(',').map(value => value.trim()).filter(Boolean)]);
    if (request.method === 'GET' && pathname === '/healthz') {
      const health = await (await app.fetch(request, env, ctx)).json();
      health.capabilities.plaintext_sms_out = 0;
      health.capabilities.e2e_sms_out = 1;
      health.capabilities.sealed_cloud = 1;
      return Response.json(health);
    }
    if (!origins.has(origin) || !/^\/v[12]\//.test(pathname) || pathname === '/v1/feedback') {
      return deny(404);
    }
    if (!pathname.startsWith('/v2/')) return deny(403);
    return privateFetch(request, {...privateBindings(env), DEVICES:kvBinding(env.KV_STORE)});
  },
};

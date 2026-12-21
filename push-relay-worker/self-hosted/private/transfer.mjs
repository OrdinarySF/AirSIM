// This module is only loaded by a short-lived offline workerd, never by
// the serving config. No application, APNs or business alarm processing.
import { sealedStore, receiptKey } from './sealed.mjs';

const names = {
  AgentStatusRegistry: 'agent-heartbeats',
  LocalKV: 'devices-v1',
  DeviceCommandSession: 'private-commands',
};

function snapshotClass(kind) {
  return class {
    constructor(state, env) { this.state = state; this.env = env; }
    async alarm() { await this.state.storage.setAlarm(Date.now() + 15000); }
    async fetch(request) {
      const { state, env } = this;
      if (env.MODE === 'legacy') {
        const rows = [];
        for (const [name, item] of await state.storage.list()) {
          if (name.startsWith('dashboard:') || name.startsWith('rate:')) continue;
          if (name.startsWith('receipt:')) throw new Error('Unexpected key');
          rows.push([receiptKey(env, name), item]);
        }
        return Response.json(rows);
      }
      const initial = env.MODE === 'import' ? await request.json() : undefined;
      const store = sealedStore(state, env, kind, initial);
      if (initial && kind === 'LocalKV') await store.setAlarm(Date.now() + 3600000);
      const records = [...store.list()];
      if (initial) await state.storage.sync();
      return Response.json(records);
    }
  };
}

export const AgentStatusRegistry = snapshotClass('AgentStatusRegistry');
export const DeviceCommandSession = snapshotClass('DeviceCommandSession');
export const LocalKV = snapshotClass('LocalKV');

export default {
  async fetch(request, env) {
    if (request.method !== 'POST' || new URL(request.url).pathname !== '/volume') return new Response(null, { status: 404 });
    const source = await request.json();
    const snapshot = {}, objects = {};
    for (const [kind, name] of Object.entries(names)) {
      const ns = env[kind];
      const id = ns.idFromName(env.MODE === 'legacy' && kind === 'DeviceCommandSession' ? env.PRIVATE_DEVICE_ID : name);
      objects[kind] = id.toString();
      const result = await ns.get(id).fetch('https://transfer.internal', {
        method: 'POST', body: JSON.stringify(source[kind] ?? null),
      });
      if (!result.ok) throw new Error('Storage failure');
      snapshot[kind] = await result.json();
    }
    return Response.json({ snapshot, objects });
  },
};

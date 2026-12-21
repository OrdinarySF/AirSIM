// Imported only by the Personal workerd entrypoint. No business keys live here.
import {sendAPNs} from './index.mjs';
import {claimSMSDelivery} from './status-store.mjs';
import {constantTimeEqual} from './auth-crypto.mjs';

const utf8 = new TextEncoder();
const token = /^[a-zA-Z0-9_-]{43}$/;
const uuid = /^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/;
const matches = (pattern, value) => typeof value === 'string' && pattern.test(value);
const exact = (value, fields) => value && typeof value === 'object' &&
  Object.keys(value).sort().join(',') === fields.split(' ').sort().join(',');
const box = value => matches(/^[a-zA-Z0-9_-]{81,44000}$/, value);
const deny = (status = 400) => new Response(null, {status});
const post = body => ({method:'POST', body:JSON.stringify(body)});
const status = env => env.STATUS.get(env.STATUS.idFromName('agent-heartbeats'));
const b64 = bytes => btoa(String.fromCharCode(...new Uint8Array(bytes)))
  .replaceAll('+','-').replaceAll('/','_').replaceAll('=','');

async function mac(key, input) {
  return b64(await crypto.subtle.sign('HMAC', key, utf8.encode(input)));
}

// Existing volumes already contain this verifier. An empty volume must be provisioned
// out of band. Never ask a client for its bearer or verifier on an unauthenticated 401.
async function authenticate(req, env, body) {
  const url = new URL(req.url);
  // An unavailable binding store is never an empty one. Refuse mismatched
  // mirrors before permitting the one-time offline bootstrap on an empty volume.
  const idPath = 'https://status.internal/device/'+env.PRIVATE_DEVICE_ID;
  const [saved,mirror] = await Promise.all([
    status(env).fetch(idPath),env.DEVICES.get('device:'+env.PRIVATE_DEVICE_ID,'json')
  ]);
  if (!saved.ok && saved.status !== 404) return;
  const device = saved.ok ? await saved.json() : mirror;
  if (mirror && (mirror.device_id !== env.PRIVATE_DEVICE_ID ||
      !constantTimeEqual(mirror.secret_hash,device?.secret_hash))) return;
  if (device && (device.device_id !== env.PRIVATE_DEVICE_ID ||
      (env.PRIVATE_DEVICE_VERIFIER && !constantTimeEqual(device.secret_hash,env.PRIVATE_DEVICE_VERIFIER)))) return;
  if (!device) {
    const bootstrap = await status(env).fetch('https://status.internal/bootstrap');
    if (!bootstrap.ok || !constantTimeEqual((await bootstrap.json()).hash,env.PRIVATE_DEVICE_VERIFIER)) return;
  }
  const hash = device ? device.secret_hash : env.PRIVATE_DEVICE_VERIFIER;
  if (!matches(/^[0-9a-f]{64}$/, hash)) return;
  const id = [hash.slice(0,8), hash.slice(8,12), '4'+hash.slice(13,16),
    (8 | (parseInt(hash[16],16) & 3)).toString(16)+hash.slice(17,20), hash.slice(20,32)].join('-');
  if (id !== env.PRIVATE_DEVICE_ID) return;
  const verifier = await crypto.subtle.importKey('raw', Uint8Array.from(hash.match(/../g), s => parseInt(s,16)),
      {name:'HMAC', hash:'SHA-256'}, false, ['sign']);
  const agent = ['/v2/events/update','/v2/commands/connect','/v2/commands/pull','/v2/commands/complete'].includes(url.pathname)
    || (url.pathname.startsWith('/v2/calls/') && url.search === '?role=agent');
  const role = await crypto.subtle.sign('HMAC',verifier,utf8.encode('AirSIM/Role/v1\n'+(agent?'agent':'iphone')));
  const key = await crypto.subtle.importKey('raw',role,{name:'HMAC',hash:'SHA-256'},false,['sign']);
  const auth = req.headers.get('authorization')?.match(/^Bearer (\d{10}\.[0-9a-f-]{36})\.([a-zA-Z0-9_-]{43})$/);
  if (!auth || Math.abs(Date.now()/1000 - Number(auth[1].slice(0,10))) > 90) return;
  const input = ['AirSIM/Request/v1', req.method, url.pathname+url.search, auth[1], body].join('\n');
  if (!constantTimeEqual(auth[2], await mac(key, input))) return;
  if (!(await status(env).fetch('https://status.internal/nonce',post({id:auth[1]}))).ok) return;
  return {device, hash, key, proof:auth[2], idPath};
}

export async function registry(storage, req) {
  const path = new URL(req.url).pathname;
  if (path === '/bootstrap') return Response.json({hash:await storage.get('private:bootstrap')});
  if (path === '/nonce') {
    const {id} = await req.json();
    const fresh = await storage.transaction(async tx => {
      const key = 'request:'+id;
      if (await tx.get(key)) return false;
      await tx.put(key,{expires_at_ms:Date.now()+200000});
      return true;
    });
    return deny(fresh ? 204 : 409);
  }
  if (path === '/snapshots') {
    if (req.method === 'POST') {
      const {route, box} = await req.json();
      await storage.put('snapshot:'+route, {box, expires_at_ms:Date.now()+180000});
      return Response.json({accepted:true});
    }
    const records = await storage.list({prefix:'snapshot:'});
    const agents = [];
    for (const [key,value] of records) {
      if (value.expires_at_ms > Date.now()) agents.push({route:key.slice(9), box:value.box});
    }
    return Response.json({agents});
  }
}

async function update(env, device, value) {
  const {wake, id, box:sealed} = value;
  if (wake === 'snapshot' && exact(value,'wake route box') && matches(token,value.route) && box(sealed))
    return status(env).fetch('https://status.internal/snapshots',post(value));
  const sms = exact(value,'wake id box n ct') && wake === 'alert' &&
    matches(/^[A-Za-z0-9_-]{16}$/,value.n) && matches(/^[A-Za-z0-9_-]{23,3300}$/,value.ct);
  if ((!sms && !exact(value,'wake id box')) || !matches(token,id) || !box(sealed) ||
      !['alert','silent','voip'].includes(wake)) return deny();
  const voip = wake === 'voip', alert = wake === 'alert';
  const target = voip ? device.voip_token : device.alert_token;
  if ((!target && !(voip && device.alert_token)) || device.bundle_id !== env.ALLOWED_BUNDLE_ID ||
      (env.APNS_ENVIRONMENT !== 'mock' && device.environment !== env.APNS_ENVIRONMENT)) return deny(409);
  const aps = alert ? {alert:{title:'AirSIM',body:'收到加密通知，请解锁查看'}, sound:'default',
     'mutable-content':1, 'content-available':1} : {'content-available':1};
  const payload = {aps, id, box:sealed, ...(sms ? {n:value.n,ct:value.ct} : {})};
  if (utf8.encode(JSON.stringify(payload)).length > 4096) return deny(413);
  const delivery = await claimSMSDelivery(env, 'dedupe:sms:sealed:'+id);
  if (delivery.status === 'sent') return Response.json({duplicate:true},{status:202});
  if (delivery.status !== 'claimed') return deny(503);
  try {
    if (!target) throw new Error();
    await sendAPNs(env,device,target,{
      topic:device.bundle_id + (voip ? '.voip' : ''),
      pushType:voip ? 'voip' : alert ? 'alert' : 'background',
      priority:voip || alert ? '10' : '5', collapseID:id,
      expiration:voip ? 0 : Math.floor(Date.now()/1000)+(alert ? 86400 : 90), payload
    });
  } catch {
    if (voip && device.alert_token) {
      // Only an opaque ring can reach the fallback. Its inner expiry and
      // one-shot identifier are identical even on ambiguous provider failures.
      try {
        payload.aps = {alert:{title:'AirSIM',body:'收到加密通知，请解锁查看'},
          sound:'default','mutable-content':1,'content-available':1};
        await sendAPNs(env,device,device.alert_token,{topic:device.bundle_id,pushType:'alert',
          priority:'10',collapseID:id,expiration:0,payload});
        await delivery.finish(true);
        return Response.json({pushed:true},{status:202});
      } catch { /* always return a fixed provider error */ }
    }
    await delivery.finish(false);
    return Response.json({error:'APNs delivery failed'},{status:502});
  }
  await delivery.finish(true);
  return Response.json({pushed:true},{status:202});
}

export function completion(value) {
  return exact(value,'command_id status result') && matches(uuid,value.command_id) &&
    value.status === 'completed' && exact(value.result,'box') && box(value.result.box);
}

async function dispatch(req,env,auth,body) {
  const {pathname:path,search} = new URL(req.url);
  const commands = env.COMMANDS.get(env.COMMANDS.idFromName(env.PRIVATE_DEVICE_ID));
  const base = 'https://commands.internal/';
  if (req.method === 'GET') {
    if (!auth.device || req.headers.get('upgrade')?.toLowerCase() !== 'websocket') return deny();
    const headers = new Headers({upgrade:'websocket'});
    const socket = path.match(/^\/v2\/calls\/([A-Za-z0-9_-]{43})\/connect$/);
    if (socket && /^\?role=(agent|iphone)$/.test(search)) {
      headers.set('x-airsim-role',search.slice(6));
      return env.MEDIA.get(env.MEDIA.idFromName('sealed:'+socket[1]))
        .fetch('https://media.internal/session',{headers});
    }
    if (path === '/v2/commands/connect' && /^\?route=[A-Za-z0-9_-]{43}$/.test(search)) {
      headers.set('x-airsim-agent-id',search.slice(7));
      return commands.fetch(base+'connect',{headers});
    }
    return deny(404);
  }
  if (search || req.method !== 'POST') return deny();
  const value = JSON.parse(body);
  if (path === '/v2/devices/register') {
    const {voip_token,alert_token,environment,bundle_id} = value;
    if (!exact(value,'voip_token alert_token environment bundle_id') ||
        ![voip_token,alert_token].every(t => matches(/^(?:[0-9a-f]{32,512})?$/,t)) ||
        (!voip_token && !alert_token) || bundle_id !== env.ALLOWED_BUNDLE_ID ||
        !['sandbox','production'].includes(environment) ||
        (env.APNS_ENVIRONMENT !== 'mock' && environment !== env.APNS_ENVIRONMENT)) return deny();
    const registration = JSON.stringify({device_id:env.PRIVATE_DEVICE_ID,
      secret_hash:auth.hash,bundle_id,environment,voip_token,alert_token,registered_at:new Date().toISOString()});
    if (!(await status(env).fetch(auth.idPath,{method:'PUT',body:registration})).ok) return deny(503);
    await env.DEVICES.put('device:'+env.PRIVATE_DEVICE_ID,registration);
    return Response.json({registered:true});
  }
  if (!auth.device) return deny(401);
  if (path === '/v2/devices/status' && exact(value,''))
    return status(env).fetch('https://status.internal/snapshots');
  if (path === '/v2/events/update') return update(env,auth.device,value);
  const {route,command_id} = value;
  if (!matches(token,route)) return deny();
  const headers = {'x-airsim-agent-id':route};
  if (path === '/v2/commands/pull' && exact(value,'route'))
    return commands.fetch(base+'pending',{method:'POST',headers});
  if (!matches(uuid,command_id)) return deny();
  if (path === '/v2/commands/complete') {
    const {route:_,...receipt} = value;
    if (completion(receipt)) return commands.fetch(base+'complete',{...post(receipt),headers});
  }
  if (path === '/v2/commands/result' && exact(value,'route command_id'))
    return commands.fetch(base+'result/'+command_id+'?target_agent_id='+route);
  if (path === '/v2/commands/enqueue' && exact(value,'route command_id box') && box(value.box))
    return commands.fetch(base+'enqueue',post({type:'sealed',command_id,box:value.box,target_agent_id:route,
       expires_at:new Date(Date.now()+120000).toISOString()}));
  return deny(404);
}

export async function privateFetch(req,env) {
  try {
    if (!['POST','GET'].includes(req.method)) return deny(405);
    const body = req.method === 'GET' ? '' : await req.text();
    if (utf8.encode(body).length > 65536) return deny(413);
    const auth = await authenticate(req,env,body);
    if (!auth) return deny(401);
    const response = await dispatch(req,env,auth,body);
    if (response.status === 101) return response;
    const data = await response.text();
    const signature = await mac(auth.key,['AirSIM/Response/v1',auth.proof,response.status,data].join('\n'));
    return new Response(data,{status:response.status,headers:{'Cache-Control':'no-store',
        'Content-Type':'application/json','X-AirSIM-Proof':signature}});
  } catch { return deny(400); }
}

// Only untrusted transport liveness is visible. ASV1 grants media access at
// endpoints. Do not cache application control messages across socket replacement.
export class CallMediaSession {
  constructor(state) { this.state = state; }
  peers(role) {
    return this.state.getWebSockets(role).filter(s => !s.deserializeAttachment().retired && s.readyState === 1);
  }
  fetch(req) {
    const role = req.headers.get('x-airsim-role');
    if (!['iphone','agent'].includes(role)) return deny();
    for (const old of this.peers(role)) {
      old.serializeAttachment({retired:true});
      old.close(4001,'replaced');
    }
    const [client,server] = Object.values(new WebSocketPair());
    const connection_id = crypto.randomUUID();
    server.serializeAttachment({role,connection_id});
    this.state.acceptWebSocket(server,[role]);
    for (const peer of this.peers(role === 'agent' ? 'iphone' : 'agent')) {
      peer.serializeAttachment({...peer.deserializeAttachment(), exchanged:false});
    }
    this.notify(server,'peer_connected');
    return new Response(null,{status:101,webSocket:client});
  }
  notify(socket,event) {
    const {role,connection_id,retired} = socket.deserializeAttachment();
    if (retired || !role) return;
    for (const other of this.peers(role === 'agent' ? 'iphone' : 'agent'))
      other.send(JSON.stringify({event,role,connection_id}));
  }
  webSocketMessage(socket,message) {
    const {role,connection_id,retired} = socket.deserializeAttachment();
    if (retired || !role || socket.readyState !== 1) return;
    if (typeof message === 'string') {
      if (message.length > 4096) return;
      let value;
      try { value = JSON.parse(message); } catch { return; }
      if (!exact(value,'box') || !box(value.box)) return;
      message = JSON.stringify({box:value.box,connection_id});
      socket.serializeAttachment({role,connection_id,exchanged:true});
    } else {
      const bytes = new Uint8Array(message);
      if (bytes.length !== 349 || bytes[0] !== 65 || bytes[1] !== 83 || bytes[2] !== 86 ||
          bytes[3] !== 49 || bytes[4] !== (role === 'agent' ? 2 : 1)) return;
    }
    // No cached media may cross a peer replacement before a new exchange.
    // Only the endpoints can grant ASV1 access.
    for (const peer of this.peers(role === 'agent' ? 'iphone' : 'agent')) {
      if (typeof message === 'string' ||
          (socket.deserializeAttachment().exchanged && peer.deserializeAttachment().exchanged)) peer.send(message);
    }
  }
  webSocketClose(socket) { this.notify(socket,'peer_disconnected'); }
  webSocketError(socket) { this.notify(socket,'peer_disconnected'); }
}

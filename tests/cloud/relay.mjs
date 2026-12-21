// All test servers, including the post-TLS proxy and HTTP/2 APNs simulator,
// listen on loopback only. workerd has no general internet binding.
import assert from 'node:assert/strict';
import {duo} from './duo.mjs';
import {execFileSync, spawn} from 'node:child_process';
import {once} from 'node:events';
import {createHash,createHmac,generateKeyPairSync,randomUUID} from 'node:crypto';
import {readFileSync, writeFileSync, mkdirSync, readdirSync, statSync} from 'node:fs';
import {setTimeout as delay} from 'node:timers/promises';
import net from 'node:net';
import tls from 'node:tls';
import https from 'node:https';
import http2 from 'node:http2';
import WebSocket from '../../push-relay-worker/self-hosted/node_modules/ws/wrapper.mjs';
import {generateConfig} from '../../push-relay-worker/self-hosted/configure.mjs';
import {createAPNsBridge} from '../../push-relay-worker/self-hosted/apns-bridge.mjs';

const dir = process.env.OUT;
const host = '127.0.0.1';
const java = (mode, data={}) => JSON.parse(execFileSync('java',['-cp',process.env.HOST_CP,
  'com.airsim.phonecontrol.Fixture',mode],{input:JSON.stringify(data)}));
const swift = (mode,data={}) => JSON.parse(execFileSync(dir+'/swift',[mode],{input:JSON.stringify(data)}));
const sha = text => createHash('sha256').update(text).digest('hex');
const secret = 'synthetic-secret';
const hash = sha(secret);
const device = [hash.slice(0,8),hash.slice(8,12),'4'+hash.slice(13,16),
  (8|parseInt(hash[16],16)&3).toString(16)+hash.slice(17,20),hash.slice(20,32)].join('-');
const roleKey = path => createHmac('sha256',Buffer.from(hash,'hex')).update('AirSIM/Role/v1\n'+
    (/events|pull|complete|role=agent|commands\/connect/.test(path)?'agent':'iphone')).digest();
const mac = (path,text) => createHmac('sha256',roleKey(path)).update(text).digest('base64url');
const logs = [], traffic = [], pushes = [], sockets = [];
const markers = [secret,'fixture-agent','fixture-device','SYNTHETIC-LINE','SYNTHETIC-ERROR','SYNTHETIC-DISPLAY',
  'SYNTHETIC-SMS','SYNTHETIC-DELIVERY','SYNTHETIC-ACCOUNT','SYNTHETIC-HANDSET','90001999222',
  'SYNTHETIC-CALL-SECRET','"dial"','"dtmf"','"call_control"','"answer"','"end"','"reject"','"sms_out_v1"'];
const scan = data => {
  for (const marker of markers) assert(!data.includes(marker),'Synthetic marker escaped, index '+markers.indexOf(marker));
};
async function listen(server) {
  server.listen(0,host); await once(server,'listening'); return server.address().port;
}
async function port() { const server=net.createServer(); const p=await listen(server);server.close();return p; }
const workPort = await port(), maintenancePort=await port();
const apns = http2.createServer();
let rejectPush = false;
apns.on('stream',async (stream,headers)=>{
  const parts = []; for await (const chunk of stream) parts.push(chunk);
  const bytes=Buffer.concat(parts); assert(bytes.length<=4096);
  const payload=JSON.parse(bytes);
  pushes.push({headers,payload});
  const fail=rejectPush===true || rejectPush===headers['apns-push-type'];
  stream.respond({':status':fail?400:200});stream.end(fail?'SYNTHETIC-ERROR':'');
});
const mockPort=await listen(apns);
const bridge=createAPNsBridge({connect:()=>http2.connect('http://'+host+':'+mockPort)});
const socketPath=dir+'/apns.sock';
bridge.server.listen(socketPath);await once(bridge.server,'listening');
execFileSync('sh',['push-relay-worker/self-hosted/private/link.sh',dir+'/link']);
const pem=name=>readFileSync(dir+'/link/'+name,'utf8');
const target={host,port:workPort,servername:'airsim-private-relay',minVersion:'TLSv1.3',
  cert:pem('edge/client.pem'),key:pem('edge/client.key'),ca:pem('edge/server-ca.pem')};
const vaultKeys=Object.fromEntries(['STORE','INTENT','RECEIPT','MEDIA'].map(name=>['PRIVATE_'+name+'_KEY',sha(randomUUID())]));
const link={cert:pem('relay/server.pem'),key:pem('relay/server.key'),clientCA:pem('relay/client-ca.pem')};
const cert = readFileSync(dir+'/server.crt');
const proxy=https.createServer({cert,key:readFileSync(dir+'/server.key')},async(req,res)=>{
  const parts=[];for await (const chunk of req) parts.push(chunk);
  const data=Buffer.concat(parts);
  traffic.push(req.url,JSON.stringify(req.headers),data.toString());
  const upstream=https.request({...target,path:req.url,method:req.method,
    headers:{...req.headers,'x-forwarded-proto':'https'}},r=>{
    res.writeHead(r.statusCode,r.headers);
    r.on('data',b=>traffic.push(b.toString())); r.pipe(res);
  });
  upstream.on('error',()=>res.writeHead(502).end());upstream.end(data);
});
proxy.on('upgrade',(req,socket,head)=>{
  traffic.push(req.url,JSON.stringify(req.headers));
  const upstream=tls.connect(target,()=>{
    upstream.write('GET '+req.url+' HTTP/1.1\r\nX-Forwarded-Proto: https\r\n'+
      Object.entries(req.headers).map(([k,v])=>k+': '+v+'\r\n').join('')+'\r\n');
    upstream.write(head);socket.pipe(upstream).pipe(socket);
  });
  upstream.on('error',()=>socket.destroy());socket.on('error',()=>upstream.destroy());
  socket.on('close',()=>upstream.destroy());
});
const proxyPort=await listen(proxy);
const origin='https://'+host+':'+proxyPort;
const {privateKey}=generateKeyPairSync('ec',{namedCurve:'prime256v1'});
const dataDir=dir+'/volume';mkdirSync(dataDir);
let worker;
async function stop(){
  for (const s of sockets) s.terminate();
  if (worker && worker.exitCode===null && !worker.signalCode) {
    const exit=once(worker,'exit');worker.kill();await exit;
  }
}
async function start(verifier,allowed=device,seed=false) {
  await stop();
  const config={APNS_TEAM_ID:'fixture',APNS_KEY_ID:'fixture',
    APNS_P8:privateKey.export({type:'pkcs8',format:'pem'}),DASHBOARD_TOKEN:'test'.repeat(10),
    PRIVATE_ORIGIN:origin,PRIVATE_DEVICE_ID:allowed,APNS_ENVIRONMENT:'mock',
    ALLOWED_BUNDLE_ID:'test.local.airsim',ALLOW_PLAINTEXT_SMS_OUT:'false'};
  Object.assign(config,vaultKeys,{PRIVATE_DEVICE_VERIFIER:verifier});
  let configText=generateConfig({config,dataDir,httpPort:workPort,maintenancePort,privateRelay:true,tls:link})
      .replace('unix:/tmp/apns.sock','unix:'+socketPath);
  // Test-only constructor seeds the same three empty encrypted stores as
  // offline init. No production network request can enter this code.
  configText=configText.replaceAll(/sealedStore\(state, env, '([A-Za-z]+)'\);/g,
      (_,kind)=>"sealedStore(state, env, '"+kind+"',state.storage.sql.exec('SELECT name FROM sqlite_master WHERE name=?','sealed').toArray().length ? undefined : []);" );
  if (seed) configText=configText.replace("async fetch(request) {", "async fetch(request) { this.storage.put('private:bootstrap','"+hash+"');");
  configText=configText.replace('0.0.0.0:'+workPort,host+':'+workPort);
  writeFileSync(dir+'/workerd.capnp',configText);
  worker=spawn('push-relay-worker/self-hosted/node_modules/.bin/workerd',['serve',dir+'/workerd.capnp']);
  worker.stdout.on('data',b=>logs.push(b.toString()));worker.stderr.on('data',b=>logs.push(b.toString()));
  for (let i=0;i<80;i++) {
    if (worker.exitCode!==null) throw new Error('workerd stopped');
    try { const r=await fetch('http://'+host+':'+maintenancePort+'/healthz');
      if (r.ok) return;
    } catch {}
    await delay(50);
  }
  throw new Error('workerd not ready');
}
function proof(method,path,body,offset=0) {
  const stamp=(Math.floor(Date.now()/1000)+offset)+'.'+randomUUID();
  return 'Bearer '+stamp+'.'+mac(path,['AirSIM/Request/v1',method,path,stamp,body].join('\n'));
}
function post(path,value,authorization,expected=200) {
  const body=JSON.stringify(value);
  authorization ??= proof('POST',path,body);
  return new Promise((resolve,reject)=>{
    const req=https.request(origin+path,{ca:cert,method:'POST',headers:{authorization,
      'content-type':'application/json','content-length':Buffer.byteLength(body)}},async res=>{
      try {
        const parts=[];for await(const b of res)parts.push(b);
        const data=Buffer.concat(parts).toString();
        assert.equal(res.statusCode,expected,path+' returned '+res.statusCode);
        if (expected<300) assert.equal(res.headers['x-airsim-proof'],
          mac(path,['AirSIM/Response/v1',authorization.split('.').at(-1),expected,data].join('\n')));
        resolve(data?JSON.parse(data):{});
      } catch(err) {reject(err);}
    });req.on('error',reject);req.end(body);
  });
}
async function connect(path) {
  const authorization=path.endsWith('iphone') ? swift('proof',{method:'GET',path,body:''}).value
    : 'Bearer '+java('proof',{method:'GET',path,body:''}).value;
  const socket=new WebSocket(origin.replace('https','wss')+path,{ca:cert,headers:{authorization}});
  sockets.push(socket); socket.items=[];
  socket.on('message',(data,binary)=>{
    traffic.push(data.toString());socket.items.push(binary?data:JSON.parse(data));
  });
  await once(socket,'open');return socket;
}
async function waitFor(check){
  for(let n=0;n<120;n++){const value=check();if(value)return value;await delay(25);}
  throw new Error('missing event');
}
function scanFiles(root) {
  for(const name of readdirSync(root)) {
    const path=root+'/'+name;
    if(statSync(path).isDirectory())scanFiles(path);else scan(readFileSync(path));
  }
}

try {
  java('queue');java('negative');swift('negative',{id:'a'.repeat(43)});
  console.log('PASS binding, queue reopen, rotation, missing keys, control replay and box negatives');
  const register='/v2/devices/register', status='/v2/devices/status', update='/v2/events/update';
  const reg={voip_token:'b'.repeat(64),alert_token:'a'.repeat(64),bundle_id:'test.local.airsim',environment:'sandbox'};
  await start(null);await post(register,reg,null,401);
  await start(hash);await post(register,reg,null,401);
  await start(hash,randomUUID(),true);await post(register,reg,null,401);
  await start(null);await post(register,reg,null,401);
  await start(hash);
  const auth=swift('proof',{method:'POST',path:register,body:JSON.stringify(reg)}).value;
  await post(register,reg,'Bearer '+java('proof',{method:'POST',path:register,body:JSON.stringify(reg)}).value,401);
  await post(register,reg,auth);
  await post(register,reg,auth,401);
  await post(register,reg,proof('POST',register,JSON.stringify(reg),-300),401);
  await post(register,reg,proof('POST',status,JSON.stringify(reg)),401);
  await post(register,{...reg,extra:true},null,400);
  await post('/v1/devices/register',{},null,403);
  await post('/v2/commands/enqueue',{type:'send_sms'},null,400);
  await post(update,{event:'legacy'},null,400);
  await start(hash.slice(0,32)+'f'.repeat(32));await post(register,reg,null,401);
  await start(null);await post(register,reg,auth,401);
  const heartbeat=java('update',{event:'agent_heartbeat',agent_id:'fixture-agent',device_name:'SYNTHETIC-HANDSET',
    sim_slots:[{id:'SYNTHETIC-ACCOUNT',label:'SYNTHETIC-LINE'}],phone_number:'90001999222',device_secret:secret});
  const proofHeader='Bearer '+java('proof',{method:'POST',path:update,body:JSON.stringify(heartbeat),...swift('credential')}).value;
  await post(update,heartbeat,proofHeader);
  const snapshot=swift('snapshot',await post(status,{}));
  assert.equal(snapshot.device_name,'SYNTHETIC-HANDSET');assert.equal(snapshot.agents.length,1);
  console.log('PASS real workerd, offline bootstrap, wrong device/conflict/replay/expiry, restart and sealed status');
  const base='/v2/commands/',route=heartbeat.route;
  let agent=await connect(base+'connect?route='+route);
  for (const type of ['dial','dtmf','end','reject','sms_out_v1']) {
    const id=randomUUID();
    const value={type,command_id:id,target_agent_id:'fixture-agent',number:type==='dtmf'?'#':'90001999222',
      sim_account:'SYNTHETIC-ACCOUNT',line:{slot:0,subscription:41},call:{call_secret:'SYNTHETIC-CALL-SECRET',call_uuid:randomUUID()}};
    if(type==='end'||type==='reject'){value.type='call_control';value.action=type;}
    const cmd=swift('command',{id,value});
    await post(base+'enqueue',cmd,null,202);
    assert((await post(base+'enqueue',cmd,null,202)).duplicate);
    await post(base+'enqueue',{...cmd,box:'x'.repeat(200)},null,409);
    if(type==='end') { agent.terminate(); agent=await connect(base+'connect?route='+route); }
    const delivered=await waitFor(()=>agent.items.find(item=>item.command_id===id));
    assert.equal(delivered.box,cmd.box);
    const pulled=await post(base+'pull',{route});
    assert.equal(pulled.commands[0].box,cmd.box);
    assert.deepEqual(java('execute',{...delivered,target_agent_id:'wrong'}),{});
    const receipt=java('execute',delivered);
    assert(receipt.result?.box);
    if(type==='dtmf') await post(base+'complete',{...receipt,route},null,202);
    else agent.send(JSON.stringify(receipt));
    await delay(100);
    const response=await post(base+'result',{route,command_id:id});
    const inner=swift('receipt',{id,box:cmd.box,value:response});
    assert.equal(inner.result.type,value.type);assert.equal(inner.result.number,value.number);
    assert.equal(inner.error,'SYNTHETIC-ERROR');
    assert((await post(base+'enqueue',cmd,null,202)).duplicate);
    await post(base+'enqueue',{...cmd,box:'x'.repeat(200)},null,409);
  }
  console.log('PASS HTTPS + WSS command routing, duplicate, conflict, rejoin, pull and bound receipt');
  const call_uuid=randomUUID(), call_id=randomUUID();
  markers.push(call_uuid,call_id);
  const event={call_uuid,call_id,agent_id:'fixture-agent',generation:1,number:'90001999222',caller_name:'SYNTHETIC-DISPLAY',
      call_secret:'SYNTHETIC-CALL-SECRET',direction:'incoming',slot_index:1};
  const ring=java('update',{...event,event:'incoming_call'});
  const owner=java('update',{...event,event:'call_owner',phase:'active'});
  const missed=java('update',{...event,event:'call_owner',phase:'ended',missed:true});
  const sms=java('inbox',{delivery_id:'SYNTHETIC-DELIVERY',sender:'90001999222',content:'SYNTHETIC-SMS'+'界'.repeat(1500),sim_slot:'SIM 2'});
  const short=java('inbox',{delivery_id:'SYNTHETIC-DELIVERY-2',sender:'90001999222',content:'SYNTHETIC-SMS'});
  assert.equal(Buffer.from(short.ct,'base64url').length,512+16);
  assert.equal(swift('inbox',short).delivery_id,'SYNTHETIC-DELIVERY-2');
  rejectPush=true;await post(update,sms,null,502);rejectPush=false;
  for (const [item,kind] of [[sms,'inbox'],[ring,'ring'],[owner,'notice'],[missed,'notice']]) {
    assert((await post(update,item,null,202)).pushed);
    const {payload,headers}=pushes.at(-1);
    assert.equal(headers['apns-push-type'],item.wake==='silent'?'background':item.wake);
    const opened=swift(kind,{...payload,number:'wrong',agent_id:'wrong',timestamp:0});
    if(kind==='inbox') assert.equal(opened.delivery_id,'SYNTHETIC-DELIVERY');
    else assert.equal(opened.number,event.number);
    assert((await post(update,item,null,202)).duplicate);
  }
  console.log('PASS mock APNs HTTP/2 bridge, long SMS, locked/wrong-key/tamper, PushKit, active and missed wake');
  const fallback=java('update',{...event,event:'incoming_call',call_uuid:randomUUID()});
  rejectPush='voip';
  await post(update,fallback,null,202);
  rejectPush=false;
  assert.equal(pushes.at(-1).headers['apns-push-type'],'alert');
  assert.equal(swift('ring',pushes.at(-1).payload).call_id,call_id);
  const session='/v2/calls/'+route+'/connect?role=';
  const phone=await connect(session+'iphone'),hostSocket=await connect(session+'agent');
  const control=swift('control',{id:call_uuid,value:{action:'answer',call_id}});
  phone.send(JSON.stringify(control));
  const received=await waitFor(()=>hostSocket.items.find(x=>x.box));
  assert.equal(java('control',{id:call_uuid,...received}).action,'answer');
  hostSocket.send(JSON.stringify(java('signal',{call_uuid,status:'answer_ok'})));
  const signal=await waitFor(()=>phone.items.find(x=>x.box));
  assert.equal(swift('signal',{...signal,id:call_uuid}).status,'answer_ok');
  const frame=Buffer.alloc(349);frame.write('ASV1');frame[4]=1;
  phone.send(Buffer.alloc(320));phone.send(frame);
  assert.deepEqual(await waitFor(()=>hostSocket.items.find(Buffer.isBuffer)),frame);
  const next=await connect(session+'iphone');next.send(JSON.stringify(control));
  await waitFor(()=>hostSocket.items.filter(x=>x.box).length===2);
  assert.equal(hostSocket.items.filter(Buffer.isBuffer).length,1);
  await duo({dir,device,secret,origin,reg,post,scan,markers});
  await stop();
  scan(traffic.join('\n'));scan(JSON.stringify(pushes));scan(logs.join('\n'));scanFiles(dataDir);
  assert(!traffic.join('').includes(hash));
  console.log('PASS socket replacement, binary filter, synthetic marker scan at proxy, workerd, volume, APNs and logs');
} finally {
  await stop();await bridge.close();apns.close();proxy.closeAllConnections();proxy.close();
}

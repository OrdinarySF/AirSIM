// Independent reference implementation used only by the offline Docker tests.
import assert from 'node:assert/strict';
import {createHash,createHmac,randomBytes,randomUUID,hkdfSync,createCipheriv,createDecipheriv} from 'node:crypto';

const hash = value => createHash('sha256').update(value).digest();
const mac = (key,data) => createHmac('sha256',key).update(data).digest();
const field = value => {
  const length=Buffer.alloc(4);length.writeUInt32BE(Buffer.byteLength(value));
  return Buffer.concat([length,Buffer.from(value)]);
};
export function endpoint({device_id,device_secret}, agent, root=randomBytes(32)) {
  const ctx=Buffer.concat([Buffer.from('AirSIM/Cloud/v1'),field(device_id),field(agent)]);
  const info=(use,id)=>Buffer.concat([ctx,field(use),field(id)]);
  const alias=(use,id='')=>mac(root,Buffer.concat([Buffer.from('AirSIM/Alias/v1'),info(use,id)])).toString('base64url');
  const route=alias('route');
  function seal(use,id,v) {
    const salt=randomBytes(32),iv=randomBytes(12),aad=info(use,id);
    const key=hkdfSync('sha256',root,salt,aad,32);
    const cipher=createCipheriv('aes-256-gcm',key,iv).setAAD(aad);
    const data=Buffer.from(JSON.stringify({t:Math.floor(Date.now()/1000),v}));
    const padded=Buffer.concat([data,Buffer.alloc((512-data.length%512)%512,32)]);
    return Buffer.concat([salt,iv,cipher.update(padded),cipher.final(),cipher.getAuthTag()]).toString('base64url');
  }
  function open(use,id,box) {
    const raw=Buffer.from(box,'base64url'),aad=info(use,id);
    const key=hkdfSync('sha256',root,raw.subarray(0,32),aad,32);
    const cipher=createDecipheriv('aes-256-gcm',key,raw.subarray(32,44)).setAAD(aad);
    cipher.setAuthTag(raw.subarray(-16));
    return JSON.parse(Buffer.concat([cipher.update(raw.subarray(44,-16)),cipher.final()])).v;
  }
  function authorize(path,body,role,offset=0) {
    role ??= /events|pull|complete|role=agent|commands\/connect/.test(path)?'agent':'iphone';
    const key=mac(hash(device_secret),'AirSIM/Role/v1\n'+role);
    const stamp=(Math.floor(Date.now()/1000)+offset)+'.'+randomUUID();
    const proof=mac(key,['AirSIM/Request/v1',body?'POST':'GET',path,stamp,body?JSON.stringify(body):''].join('\n')).toString('base64url');
    return {header:'Bearer '+stamp+'.'+proof,
      verify(res,data) {
        assert(res.headers['x-airsim-proof']===mac(key,['AirSIM/Response/v1',proof,res.statusCode,data].join('\n')).toString('base64url'));
      }};
  }
  function envelope(value) {
    const command_id=value.command_id;
    return {route,command_id,box:seal('command',command_id,value)};
  }
  function push(value,wake) {
    const id=alias('wake',value.call_uuid+'/'+value.event+'/'+(value.phase||''));
    return {wake,id,box:seal(wake==='voip'?'ring':'notice',id,value)};
  }
  function inbox(value) {
    const id=alias('delivery',value.delivery_id);
    const {n,ct}=value.e2e;
    const digest=hash(n+'.'+ct).toString('base64url');
    return {id,wake:'alert',box:seal('inbox',id,{delivery_id:value.delivery_id,digest}),n,ct};
  }
  function media(socket,wss,call) {
    return async role=>{
      const path='/v2/calls/'+hash(call.call_secret).toString('base64url')+'/connect?role='+role;
      const rx=await socket(wss+path,authorize(path).header.slice(7));
      const unpack=m=>m.box ? {...open(role==='agent'?'control':'signal',call.call_uuid,m.box),connection_id:m.connection_id} : m;
      return {ws:{
        send(value){
          if(Buffer.isBuffer(value))return rx.ws.send(value);
          rx.ws.send(JSON.stringify({box:seal(role==='agent'?'signal':'control',call.call_uuid,JSON.parse(value))}));
        },
        close:()=>rx.ws.close(),
      },receive:async match=>unpack(await rx(m=>match(unpack(m))))};
    };
  }
  return {root,route,seal,open,authorize,envelope,push,inbox,media};
}

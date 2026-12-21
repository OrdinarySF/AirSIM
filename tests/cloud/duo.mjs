import assert from 'node:assert/strict';
import {fixture} from '../sms-out/fixture.mjs';
import {execFileSync,spawn} from 'node:child_process';
import {mkdirSync,writeFileSync} from 'node:fs';
import {once} from 'node:events';
import {setTimeout as delay} from 'node:timers/promises';

export async function duo({dir,device,secret,origin,reg,post,scan,markers,hasCA=false}) {
  const update='/v2/events/update', base='/v2/commands/';
  if (process.env.AIRSIM_SMS_SIM) {
    const sim=process.env.AIRSIM_SMS_SIM;
    const run=(...args)=>execFileSync('xcrun',['simctl',...args],{encoding:'utf8'}).trim();
    const deviceInfo=Object.values(JSON.parse(run('list','devices','-j')).devices).flat()
        .find(d=>d.udid===sim && d.name==='AirSIM-Disposable-'+process.env.AIRSIM_SMS_RUN);
    assert(deviceInfo && deviceInfo.state==='Booted');
    const {phone,root}=fixture(device,'redmi-synthetic');
    const directory=phone('directory').response;
    await post(update,directory);
    markers.push(root,'redmi-synthetic','synthetic-account-','SIMULATOR-ENGLISH','模拟器长短信','00000055110');
    if (!hasCA) execFileSync('openssl',['x509','-in',dir+'/server.crt','-outform','der','-out',dir+'/ca.cer']);
    run('keychain',sim,'add-root-cert',dir+'/ca.cer');
    const cache=run('get_app_container',sim,'org.example.airsim.personal','data')+'/Library/Caches';
    mkdirSync(cache,{recursive:true});
    writeFileSync(cache+'/local-relay-fixture.json',JSON.stringify({...reg,device_id:device,device_secret:secret,
      relay_url:origin,sms_test_root:root}),{mode:0o600});
    const child=spawn('xcodebuild',['-project','AirSIM.xcodeproj','-scheme','AirSIM',
      '-destination','platform=iOS Simulator,id='+sim,'-derivedDataPath',process.env.AIRSIM_SMS_DD,
      '-parallel-testing-enabled','NO','CODE_SIGNING_ALLOWED=YES','CODE_SIGN_IDENTITY=-','DEVELOPMENT_TEAM=','AIRSIM_BASE_BUNDLE=org.example.airsim.personal',
      'AIRSIM_WIDGET_APP_GROUP=group.org.example.airsim.personal.widgets',
      '-only-testing:AirSIMTests/PersonalClientTests/testLoopbackRelayRegistration','test-without-building'],
      {cwd:'iOS',timeout:180000});
    const finished=once(child,'exit');
    let output='';
    for(const stream of [child.stdout,child.stderr])stream.on('data',b=>{output+=b;});
    let calls=0;
    try {
      while(child.exitCode===null && !child.signalCode) {
        const batch=await post(base+'pull',{route:directory.route});
        for(const item of batch.commands) {
          assert.equal(item.type,'sealed');
          const delivery=phone('private',item);
          scan(delivery.log);
          assert.equal(delivery.calls.length,1);
          const [call]=delivery.calls;
          assert.equal(call.sub,41+calls);assert.equal(call.number,'00000055110'+calls);
          assert.equal(call.body,calls?'模拟器长短信'.repeat(200):'SIMULATOR-ENGLISH');
          calls++;
          const retry=phone('private',item);
          assert.equal(retry.calls.length,0);
          await post(base+'complete',{route:directory.route,...retry.response},null,202);
        }
        await delay(300);
      }
      const [exit]=await finished;
      scan(output);
      if(exit!==0) console.error(output.split('\n').filter(s=>/: error:|testLoopback.*failed/.test(s)).slice(-4));
      assert.equal(exit,0);assert.equal(calls,2);
      console.log('PASS Duo URLSession, Java host, Fake SmsManager SIM 1/2 and recovered sealed receipts');
    } finally { if(child.exitCode===null)child.kill(); }
  }
}

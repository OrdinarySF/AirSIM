package com.airsim.phonecontrol;

import android.content.Context;
import org.json.JSONObject;
import java.util.Arrays;
import java.util.UUID;
import static java.nio.charset.StandardCharsets.UTF_8;

public class Fixture {
    static Context app = new Context();
    static JSONObject reg;
    static byte[] root = new byte[32], inbox = new byte[32];
    static void check(boolean value) { if (!value) throw new AssertionError(); }

    static void queue() throws Exception {
        RelayEgressGate.shared.enableAfterRestore();
        String target = PrivateCloud.queueTarget(app,reg,inbox);
        var store = new StandaloneSMSStore(app);
        var message = new JSONObject().put("delivery_id","fixture").put("content","test");
        store.ingest(message,true,1,target);
        store.ingest(new JSONObject().put("delivery_id","legacy"),true,1);
        store = new StandaloneSMSStore(app.reopen());
        check(store.localMessages().length()==2 && !store.localMessages().toString().contains(target));
        check(store.cloudPending(target).length()==1 && store.cloudPending("").length()==0);
        check(PrivateCloud.queueTarget(app,reg,null).isEmpty());
        check(store.cloudPending(PrivateCloud.queueTarget(app,reg,new byte[32])).length()==0);
        reg.put("relay_url","https://alias.invalid");
        try { PrivateCloud.queueTarget(app,reg,inbox); throw new AssertionError("changed scope accepted"); }
        catch (java.security.GeneralSecurityException rejected) {}
        reg.put("relay_url","https://relay.invalid");
        reg.put("device_id","changed");
        try { PrivateCloud.queueTarget(app,reg,inbox); throw new AssertionError("changed scope accepted"); }
        catch (java.security.GeneralSecurityException rejected) {}
        reg.put("device_id","fixture-device");
        Arrays.fill(root,(byte)2);
        VoiceKeyStore.stage(app,"fixture-device","fixture-agent",root);
        try { PrivateCloud.route(app,reg); throw new AssertionError(); }
        catch (java.security.GeneralSecurityException expected) {}
        VoiceKeyStore.trust(app,VoiceCrypto.fingerprint(root));
        check(store.cloudPending(PrivateCloud.queueTarget(app,reg,inbox)).length()==0);
        check(VoiceKeyStore.reserveControl(app,"fixture",new JSONObject()));
        check(!VoiceKeyStore.reserveControl(app.reopen(),"fixture",new JSONObject()));
        var digit = new JSONObject().put("type","dtmf").put("call",new JSONObject().put("call_uuid","test"))
                .put("sequence",3);
        check(VoiceKeyStore.reserveControl(app,"third",digit));
        check(!VoiceKeyStore.reserveControl(app.reopen(),"second",digit.put("sequence",2)));
        store.markCloudSent("fixture");
        check(store.cloudPending(target).length()==0 && store.localMessages().length()==2);
        VoiceKeyStore.forget(app);
        try { PrivateCloud.route(app,reg); throw new AssertionError(); } catch (Exception expected) {}
    }

    public static void main(String[] args) throws Exception {
        JSONObject input = new JSONObject(new String(System.in.readAllBytes(),UTF_8));
        reg = new JSONObject().put("device_id","fixture-device").put("android_agent_id","fixture-agent")
                .put("device_secret","synthetic-secret").put("relay_url","https://relay.invalid");
        Arrays.fill(inbox,(byte)5);
        VoiceKeyStore.stage(app,"fixture-device","fixture-agent",root);
        VoiceKeyStore.trust(app,VoiceCrypto.fingerprint(root));
        CloudBox channel = new CloudBox(root,"fixture-device","fixture-agent");
        JSONObject result = new JSONObject();
        switch (args[0]) {
            case "queue" -> queue();
            case "update" -> result = PrivateCloud.update(app,reg,input);
            case "inbox" -> result = PrivateCloud.inbox(reg,inbox,CloudSMSEvent.body(new JSONObject()
                .put("agent_id","fixture-agent").put("device_id","fixture-device"),input,
                "2026-06-01T10:00:00Z",E2ESMSCrypto.keys(inbox),true));
            case "proof" -> result.put("value",new RelayProof(input.optString("credential","synthetic-secret"),input.getString("method"),
                    input.getString("path"),input.getString("body")).token());
            case "signal" -> result.put("box",channel.seal("signal",input.getString("call_uuid"),input));
            case "control" -> result = channel.open("control",input.getString("id"),input.getString("box"),20);
            case "execute" -> {
                RelayEgressGate.shared.enableAfterRestore();
                var receipt = PrivateCloud.execute(app,reg,input,()->true);
                result = receipt == null ? result : receipt;
            }
            case "negative" -> {
                String id = UUID.randomUUID().toString();
                String sealed = channel.seal("signal",id,reg);
                for (var c : new CloudBox[]{new CloudBox(root,"fixture-device","wrong"),
                        new CloudBox(root,"wrong","fixture-agent"),new CloudBox(inbox,"fixture-device","fixture-agent")}) {
                    try { c.open("signal",id,sealed,10); throw new AssertionError(); }
                    catch (Exception expected) {}
                }
                for (String test : new String[]{"direction","id","tag","expired"}) {
                    try {
                        channel.open(test.equals("direction")?"control":"signal",test.equals("id")?"other":id,
                                test.equals("tag") ? sealed.substring(0,100)+"?"+sealed.substring(101) : sealed,
                                test.equals("expired") ? -10 : 10);
                        throw new AssertionError();
                    } catch (Exception expected) {}
                }
            }
        }
        System.out.print(result);
    }
}

// No real device state or platform telephony. Keep production registration checks,
// request admission, crypto, queue and encrypted reply construction.
class StandaloneAgentStore {
    StandaloneAgentStore(Context ignored) {}
    JSONObject registration() { return Fixture.reg; }
}
class StandaloneAgentService { static void clearPrivateEvents() {} }
class StandaloneCloudMediaManager {
    static StandaloneCloudMediaManager get(Context ignored) { return new StandaloneCloudMediaManager(); }
    void close() {}
}
class StandaloneAgentGateway {
    static StandaloneAgentGateway get(Context ignored) { return new StandaloneAgentGateway(); }
    JSONObject executeCloudCommand(JSONObject command, java.util.function.BooleanSupplier live) throws Exception {
        Fixture.check(live.getAsBoolean());
        return new JSONObject().put("command_id",command.getString("command_id")).put("status","completed")
                .put("result",command).put("error","SYNTHETIC-ERROR");
    }
}

class SimSlotJson {
    static org.json.JSONArray slots(Context context) {
        return new org.json.JSONArray().put(new JSONObject().put("id","SYNTHETIC-ACCOUNT")
                .put("slot_index",0).put("sub_id",41));
    }
}

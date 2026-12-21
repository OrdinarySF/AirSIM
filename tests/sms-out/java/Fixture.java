package com.airsim.phonecontrol;

import android.content.Context;
import android.telephony.SmsManager;
import org.json.JSONArray;
import org.json.JSONObject;
import java.io.File;
import java.nio.file.Files;
import java.util.Base64;
import java.util.concurrent.Executors;

/** Only compiled on the desktop JVM. No sockets, Android runtime or actual SIM. */
public class Fixture {
    static JSONObject input;
    static String mode;
    static JSONArray slots;
    static JSONObject registration;
    static int reads;
    public static void main(String[] args) throws Exception {
        input = new JSONObject(new String(System.in.readAllBytes(), java.nio.charset.StandardCharsets.UTF_8));
        mode = input.getString("mode");
        slots = input.getJSONArray("slots");
        registration = input.getJSONObject("registration");
        Context app = new Context(new File(args[0]));
        SmsManager.mode = mode;
        if (!"blocked".equals(mode)) RelayEgressGate.shared.enableAfterRestore();
        var gateway = StandaloneAgentGateway.get(app);
        var command = input.optJSONObject("command");
        JSONObject response;
        if ("directory".equals(mode) || "private".equals(mode)) {
            registration.put("android_agent_id",registration.getString("agent"));
            if ("directory".equals(mode)) {
                var event = new JSONObject().put("agent_id", registration.getString("agent"))
                        .put("event","agent_heartbeat").put("command_routing_version",1).put("sim_slots",slots);
                HostProfile.smsRoster(app,registration,event);
                response = PrivateCloud.update(app,registration,event);
            } else response = PrivateCloud.execute(app,registration,command,()->true);
        } else if ("roster".equals(mode)) {
            response = new JSONObject().put("agent_id", registration.getString("agent"))
                    .put("sim_slots", slots);
            HostProfile.smsRoster(app, registration, response);
        } else if ("local".equals(mode)) {
            var result = gateway.forward("POST", "/api/sms/send", command.toString());
            response = new JSONObject(result.payload()).put("http", result.status());
        } else if ("media".equals(mode)) {
            response = gateway.executeMediaCommand(command, () -> true);
        } else if ("race".equals(mode)) {
            var pool = Executors.newFixedThreadPool(8);
            try {
                var futures = new java.util.ArrayList<java.util.concurrent.Future<JSONObject>>();
                for (int i=0; i<8; i++) futures.add(pool.submit(() -> gateway.executeCloudCommand(command)));
                response = futures.get(0).get();
                for (var future : futures)
                    if (!future.get().has("result")) throw new AssertionError("replay lost receipt");
            } finally { pool.shutdownNow(); }
        } else {
            response = gateway.executeCloudCommand(command, () -> !"revoked".equals(mode));
        }
        System.out.print(new JSONObject().put("response", response).put("log", BridgeLog.read())
                .put("calls", SmsManager.calls));
    }
}

// Replace device-only key/registration storage and Telecom inventory. All command
// parsing, routing, AEAD, journaling, permission checks and submission code is production.
class StandaloneAgentStore {
    StandaloneAgentStore(Context app) {}
    JSONObject registration() { return Fixture.registration; }
}
class StandaloneSMSStore { StandaloneSMSStore(Context app) {} }
class VoiceKeyStore {
    static VoiceSession.Binding trusted(Context app, String relay) throws Exception {
        if ("unverified".equals(Fixture.mode) || ("revokeLate".equals(Fixture.mode) && ++Fixture.reads > 3))
            throw new java.security.GeneralSecurityException();
        var r = Fixture.registration;
        return new VoiceSession.Binding(r.getString("device_id"), r.getString("agent"),
                Base64.getDecoder().decode(Fixture.input.getString("root")));
    }
}
class SimSlotJson {
    static JSONArray slots(Context app) { return Fixture.slots; }
}
class DefaultCallAccount {
    record Snapshot() {}
    static Snapshot snapshot(Context app) { return new Snapshot(); }
    static int smsSubscription(Snapshot s, String key) {
        for (int i=0;i<Fixture.slots.length();i++) {
            JSONObject slot = Fixture.slots.getJSONObject(i);
            if (slot.getString("id").equals(key)) return slot.getInt("sub_id");
        }
        throw new IllegalStateException();
    }
}

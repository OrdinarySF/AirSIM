package com.airsim.phonecontrol;

import android.content.Context;
import java.security.GeneralSecurityException;
import java.security.MessageDigest;
import java.util.UUID;
import java.util.function.BooleanSupplier;
import org.json.JSONObject;

/** The Personal service calls this boundary for both socket and pull delivery. */
final class PrivateCloud {
    static VoiceSession.Binding trusted(Context context, JSONObject registration) throws Exception {
        var key = VoiceKeyStore.trusted(context, registration.getString("relay_url"));
        if (key.device().equals(registration.optString("device_id")) &&
                key.agent().equals(registration.optString("android_agent_id"))) return key;
        key.close();
        throw new GeneralSecurityException();
    }

    static String route(Context context, JSONObject registration) throws Exception {
        try (var key = trusted(context, registration)) {
            return new CloudBox(key).alias("route", "");
        }
    }

    static boolean current(Context context, JSONObject registration, VoiceSession.Binding key) {
        try (var active = trusted(context, registration)) {
            return MessageDigest.isEqual(key.root(), active.root());
        } catch (Exception unavailable) { return false; }
    }

    static String queueTarget(Context context) {
        try {
            JSONObject registration = new StandaloneAgentStore(context).registration();
            if (registration == null || !registration.optBoolean("cloud_enabled",true)) return "";
            return queueTarget(context, registration, E2EKeyStore.forRegistration(context,registration));
        } catch (Exception unavailable) { return ""; }
    }

    static String queueTarget(Context context, JSONObject registration, byte[] inbox) throws Exception {
        if (inbox == null) return "";
        try (var key = trusted(context,registration)) {
            String origin = VoiceKeyStore.origin(registration.getString("relay_url"));
            String pair = new CloudBox(key).alias("queue-generation",origin);
            return new CloudBox(inbox,key.device(),key.agent()).alias("queue-target",pair);
        }
    }

    static JSONObject update(Context context, JSONObject registration, JSONObject event) throws Exception {
        try (var key = trusted(context, registration)) {
            var channel = new CloudBox(key);
            if (registration.has("_expected_route") &&
                    !channel.alias("route","").equals(registration.getString("_expected_route")))
                throw new GeneralSecurityException();
            event.remove("device_secret");
            event.remove("device_id");
            String kind = event.getString("event");
            if ("agent_heartbeat".equals(kind)) {
                String route = channel.alias("route","");
                return new JSONObject().put("route",route).put("wake","snapshot")
                        .put("box",channel.seal("snapshot",route,event));
            }
            String call = event.getString("call_uuid");
            String phase = event.optString("phase");
            boolean ring = "incoming_call".equals(kind);
            boolean missed = "call_owner".equals(kind) && "ended".equals(phase) && event.optBoolean("missed");
            if (missed) event.put("notification_status","missed");
            String id = channel.alias("wake",call+"/"+kind+"/"+phase);
            return new JSONObject().put("wake",ring ? "voip" : missed ? "alert" : "silent").put("id",id)
                    .put("box",channel.seal(ring ? "ring" : "notice",id,event));
        }
    }

    // Preserve original SMS ciphertext and Android delivery identity for LAN dedup.
    // The lookup ID is a keyed pseudonym. Even a legacy unkeyed delivery ID is hidden.
    static JSONObject inbox(JSONObject registration, byte[] key, JSONObject sms) throws Exception {
        CloudBox channel = new CloudBox(key,registration.getString("device_id"),registration.getString("android_agent_id"));
        String delivery = sms.getString("delivery_id");
        String id = channel.alias("delivery",delivery);
        JSONObject inner = sms.getJSONObject("e2e");
        JSONObject metadata = new JSONObject().put("delivery_id",delivery)
                .put("digest",CloudBox.digest(inner.getString("n")+"."+inner.getString("ct")));
        return new JSONObject().put("wake","alert").put("id",id).put("box",channel.seal("inbox",id,metadata))
                .put("n",inner.getString("n")).put("ct",inner.getString("ct"));
    }

    static boolean matchesLine(Context context, JSONObject command) {
        String account = command.optString("sim_account");
        if (!"dial".equals(command.optString("type")) || account.isEmpty()) return true;
        try {
            JSONObject line = command.getJSONObject("line");
            int slot = line.getInt("slot"), sub = line.getInt("subscription");
            if (slot < 0 || slot >= 8 || sub < 0 || sub == Integer.MAX_VALUE) return false;
            var slots = SimSlotJson.slots(context);
            int matches = 0;
            for (int i=0; i<slots.length(); ++i) {
                JSONObject entry = slots.getJSONObject(i);
                boolean a = account.equals(entry.getString("id"));
                boolean b = slot == entry.getInt("slot_index");
                boolean c = sub == entry.getInt("sub_id");
                if (a && b && c) matches++;
                else if (a || b || c) return false;
            }
            return matches == 1;
        } catch (Exception invalid) { return false; }
    }

    static JSONObject execute(Context context, JSONObject registration, JSONObject wire, BooleanSupplier live) throws Exception {
        try (var key = trusted(context,registration)) {
            CloudBox channel = new CloudBox(key);
            String id = wire.getString("command_id");
            String input = wire.getString("box");
            if (!"sealed".equals(wire.optString("type")) || !UUID.fromString(id).toString().equals(id)
                    || !channel.alias("route","").equals(wire.optString("target_agent_id"))) return null;
            JSONObject command = channel.open("command",id,input,120);
            if (!id.equals(command.getString("command_id")) ||
                    !key.agent().equals(command.getString("target_agent_id"))) return null;
            String type = command.getString("type");
            if (!"sms_out_v1".equals(type)) {
                if (!"dial".equals(type) && !"dtmf".equals(type) && !("call_control".equals(type)
                        && ("end".equals(command.optString("action")) || "reject".equals(command.optString("action")))))
                    return null;
                channel.open("command",id,input,30);
                if ("dial".equals(type))
                    command.getJSONObject("call").put("relay_url",registration.getString("relay_url"));
            }
            final long deadline = System.nanoTime() + 3_000_000_000L;
            BooleanSupplier active = () -> live.getAsBoolean() && current(context,registration,key);
            if (!active.getAsBoolean()) return null;
            BooleanSupplier admitted = "sms_out_v1".equals(type) ? active :
                    () -> System.nanoTime() <= deadline && active.getAsBoolean() && matchesLine(context,command);
            JSONObject result = StandaloneAgentGateway.get(context).executeCloudCommand(command, admitted);
            if (!active.getAsBoolean()) return null;
            result.put("request",CloudBox.digest(input));
            return new JSONObject().put("command_id",id).put("status","completed")
                    .put("result",new JSONObject().put("box",channel.seal("receipt",id,result)));
        }
    }
}

package com.airsim.phonecontrol;

import android.content.Context;
import android.system.Os;
import android.system.OsConstants;
import android.telephony.SubscriptionManager;
import org.json.JSONArray;
import org.json.JSONObject;
import java.security.MessageDigest;
import java.time.Instant;
import java.util.function.BooleanSupplier;
import static com.airsim.phonecontrol.SMSJournal.Outcome;

final class HostSMS {
    static SMSJournal journal(Context context) {
        return new SMSJournal(context.getNoBackupFilesDir(), dir -> {
            var fd = Os.open(dir.getAbsolutePath(), OsConstants.O_RDONLY, 0);
            try { Os.fsync(fd); } finally { Os.close(fd); }
        });
    }

    static void heartbeat(Context context, JSONObject registration, JSONObject heartbeat) throws Exception {
        JSONArray slots = heartbeat.getJSONArray("sim_slots");
        heartbeat.put("sim_slots", new JSONArray()).put("phone_number", "");
        try (var binding = VoiceKeyStore.trusted(context, registration.getString("relay_url"))) {
            if (!binding.device().equals(registration.getString("device_id"))
                    || !binding.agent().equals(heartbeat.getString("agent_id"))) return;
            heartbeat.put("sms_out_v1", new SealedSMS(binding).roster(slots));
        } catch (Exception unavailable) {
            // Never publish unsealed slots or advertise SMS authority without a trusted binding.
        }
    }

    static JSONObject cloud(Context context, JSONObject command, BooleanSupplier current) throws Exception {
        try {
            String relay = new StandaloneAgentStore(context).registration().getString("relay_url");
            try (var binding = VoiceKeyStore.trusted(context, relay)) {
                return new SealedSMS(binding).execute(command, journal(context), new SealedSMS.Endpoint() {
                    public boolean current() {
                        if (!current.getAsBoolean()) return false;
                        try (var active = VoiceKeyStore.trusted(context, relay)) {
                            return active.agent().equals(binding.agent()) && active.device().equals(binding.device())
                                    && MessageDigest.isEqual(active.root(), binding.root());
                        } catch (Exception revoked) { return false; }
                    }
                    public JSONArray slots() { return SimSlotJson.slots(context); }
                    public Outcome send(AgentCommand sms, SealedSMS.Line line, long issued) {
                        return boundSend(context, sms, line, issued, this::current);
                    }
                });
            }
        } catch (Exception rejected) {
            // Do not echo exception text, decrypted JSON, or framework errors over HTTP/WSS.
            return new JSONObject().put("command_id", command.optString("command_id"))
                    .put("status", "failed").put("error", "sms_rejected");
        }
    }

    private static Outcome boundSend(Context context, AgentCommand sms, SealedSMS.Line line,
                                     long issued, BooleanSupplier current) {
        var result = SMSCommandExecutor.executeBound(context, sms, line.subscription(), send -> {
            // Serialize revocation with handoff only, never hold the pairing lock waiting for callbacks.
            synchronized (VoiceKeyStore.class) {
                var subscriptions = context.getSystemService(SubscriptionManager.class);
                var info = subscriptions == null ? null : subscriptions.getActiveSubscriptionInfo(line.subscription());
                if (info == null || info.getSubscriptionId() != line.subscription()
                        || info.getSimSlotIndex() != line.slot() || !line.matches(SimSlotJson.slots(context))
                        || !current.getAsBoolean() || !SMSJournal.fresh(issued, Instant.now().getEpochSecond()))
                    return false;
                send.run();
                return true;
            }
        });
        if (result.success()) return new Outcome("sent", result.segments());
        String error = result.error();
        if (error.startsWith("系统短信发送失败")) return new Outcome("failed", 0);
        if (error.contains("权限")) return new Outcome("permission", 0);
        if (error.equals("sms_line_changed")) return new Outcome("line", 0);
        if (error.contains("不支持系统短信") || error.contains("服务不可用") || error.contains("分段失败"))
            return new Outcome("unavailable", 0);
        return Outcome.unknown();
    }

    static AgentCommandDispatcher.Result local(Context context, JSONObject input) {
        try {
            String id = input.getString("request_id");
            AgentCommand sms = new AgentCommand(id, "send_sms", "", input.getString("phone"),
                    input.getString("message"), input.optString("sim_account"));
            long issued = input.getLong("time");
            // Local requests are already authenticated by VoWLAN. Never share a cached
            // outcome across different intents or between a local and a cloud envelope.
            String digest = "lan:" + PairingCrypto.base64URL(VoiceCrypto.hash(
                    input.toString().getBytes(java.nio.charset.StandardCharsets.UTF_8)));
            Outcome result = journal(context).once(id, digest, issued, () -> {
                if (input.has("slot") || input.has("subscription")) {
                    var line = new SealedSMS.Line(sms.simAccount, input.optInt("slot", -1), input.optInt("subscription", -1));
                    if (!line.matches(SimSlotJson.slots(context))) return new Outcome("line", 0);
                    return boundSend(context, sms, line, issued, () -> true);
                }
                var legacy = SMSCommandExecutor.execute(context, sms);
                return legacy.success() ? new Outcome("sent", legacy.segments()) : Outcome.unknown();
            });
            if ("sent".equals(result.code())) return AgentCommandDispatcher.Result.success(result.segments());
            if ("line".equals(result.code())) return AgentCommandDispatcher.Result.failure("发送线路已变化，请重新选择");
            if ("permission".equals(result.code())) return AgentCommandDispatcher.Result.failure("请在安卓允许短信权限");
        } catch (Exception invalid) { /* fail closed */ }
        return AgentCommandDispatcher.Result.failure("短信发送结果尚未确认，请先核实，勿重复发送");
    }
}

package com.airsim.phonecontrol;

import android.content.Context;
import android.content.SharedPreferences;
import org.json.JSONObject;
import java.net.URI;
import java.security.GeneralSecurityException;
import java.time.Instant;
import java.util.Arrays;
import java.util.Iterator;
import javax.crypto.Cipher;
import javax.crypto.SecretKey;
import javax.crypto.spec.GCMParameterSpec;

import static com.airsim.phonecontrol.VoiceCrypto.*;

/** One cloud registration, distinct from the multi-client LAN pairing list.
 * Trust is authenticated inside the wrapped record. No plaintext fallback. */
final class VoiceKeyStore {
    private static final String RECORD = "wrapped";
    private static final String DIALS = "dials";
    private static final String CLOCK = "clock";

    record State(String fingerprint, boolean trusted) {}
    private record Scope(String device, String agent, String relay) {
        byte[] aad() { return join(field(device), field(agent), field(relay)); }
    }

    static String origin(String url) throws GeneralSecurityException {
        URI uri = URI.create(url);
        String host = uri.getHost();
        int port = uri.getPort();
        if (!"https".equalsIgnoreCase(uri.getScheme()) || host == null || uri.getRawUserInfo() != null
                || uri.getRawFragment() != null || uri.getRawQuery() != null || port == 0 || port > 65535
                || !(uri.getRawPath().isEmpty() || uri.getRawPath().equals("/")))
            throw new GeneralSecurityException();
        return "https://" + host.toLowerCase(java.util.Locale.ROOT)
                + (port == -1 || port == 443 ? "" : ":" + port);
    }

    private static Scope scope(Context context) throws Exception {
        JSONObject registration = new StandaloneAgentStore(context).registration();
        if (registration == null || registration.optBoolean("local_mode")) throw new GeneralSecurityException();
        return new Scope(registration.getString("device_id"), registration.getString("android_agent_id"),
                origin(registration.getString("relay_url")));
    }

    /** Token refresh may preserve a pairing, switching cloud identities cannot. */
    static synchronized void registrationChanged(Context context, JSONObject previous, JSONObject next) throws Exception {
        if (previous == null || prefs(context).getString(RECORD, "").isEmpty()) return;
        if (next.optBoolean("local_mode") || !next.optString("device_id").equals(previous.optString("device_id"))
                || !next.optString("android_agent_id").equals(previous.optString("android_agent_id"))
                || !origin(next.getString("relay_url")).equals(origin(previous.optString("relay_url")))) {
            forget(context);
        }
    }

    private static SharedPreferences prefs(Context context) {
        return HostPreferences.open(context, "voice_v1");
    }

    static synchronized void forget(Context context) throws Exception {
        // Revoke running sessions as well as persistent access on replacement.
        StandaloneCloudMediaManager.get(context).close();
        if (HostProfile.PERSONAL) StandaloneAgentService.clearPrivateEvents();
        boolean cleared = prefs(context).edit().remove(RECORD).remove(DIALS).remove(CLOCK).commit();
        VoiceWrappingKey.delete();
        if (!cleared) throw new GeneralSecurityException();
    }

    static synchronized void stage(Context context, String device, String agent, byte[] root) throws Exception {
        Scope current = scope(context);
        if (!current.device.equals(device) || !current.agent.equals(agent) || root.length != 32)
            throw new GeneralSecurityException();
        if (HostProfile.PERSONAL) {
            StandaloneCloudMediaManager.get(context).close();
            StandaloneAgentService.clearPrivateEvents();
        }
        save(context, current, root, false, VoiceWrappingKey.create());
    }

    private static void save(Context context, Scope current, byte[] root, boolean trusted, SecretKey key) throws Exception {
        Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
        cipher.init(Cipher.ENCRYPT_MODE, key);
        cipher.updateAAD(current.aad());
        byte[] record = Arrays.copyOf(root, 33);
        record[32] = (byte) (trusted ? 1 : 0);
        try {
            byte[] encrypted = cipher.doFinal(record);
            String wrapped = PairingCrypto.base64URL(join(cipher.getIV(), encrypted));
            if (!prefs(context).edit().putString(RECORD, wrapped).commit()) {
                // SharedPreferences mutates its memory view even on a failed disk commit.
                forget(context);
                throw new GeneralSecurityException();
            }
        } finally { Arrays.fill(record, (byte) 0); }
    }

    private static byte[] read(Context context, Scope current) throws Exception {
        byte[] wrapped = PairingCrypto.decodeBase64URL(prefs(context).getString(RECORD, ""));
        if (wrapped.length != 12 + 33 + 16) throw new GeneralSecurityException();
        Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
        cipher.init(Cipher.DECRYPT_MODE, VoiceWrappingKey.load(), new GCMParameterSpec(128, wrapped, 0, 12));
        cipher.updateAAD(current.aad());
        return cipher.doFinal(wrapped, 12, wrapped.length - 12);
    }

    static synchronized State state(Context context) throws Exception {
        byte[] record = read(context, scope(context));
        byte[] root = Arrays.copyOf(record, 32);
        try { return new State(fingerprint(root), record[32] == 1); }
        finally {
            Arrays.fill(root, (byte) 0);
            Arrays.fill(record, (byte) 0);
        }
    }

    static synchronized void trust(Context context, String displayed) throws Exception {
        Scope current = scope(context);
        byte[] record = read(context, current);
        byte[] root = Arrays.copyOf(record, 32);
        try {
            if (!fingerprint(root).equals(displayed)) throw new GeneralSecurityException();
            save(context, current, root, true, VoiceWrappingKey.load());
        } finally {
            Arrays.fill(root, (byte) 0);
            Arrays.fill(record, (byte) 0);
        }
    }

    static boolean validMediaSecret(String value) {
        return value.matches("[A-Za-z0-9_-]{24,256}");
    }

    static synchronized String mediaOrigin(Context context, String relay) throws Exception {
        String current = scope(context).relay;
        if (!current.equals(origin(relay))) throw new GeneralSecurityException();
        return current;
    }

    static synchronized VoiceSession.Binding trusted(Context context, String relay) throws Exception {
        Scope current = scope(context);
        if (!current.relay.equals(origin(relay))) throw new GeneralSecurityException();
        byte[] record = read(context, current);
        try {
            if (record[32] != 1) throw new GeneralSecurityException();
            return new VoiceSession.Binding(current.device, current.agent, Arrays.copyOf(record, 32));
        } finally { Arrays.fill(record, (byte) 0); }
    }

    static synchronized boolean reserveControl(Context context, String id, JSONObject command) {
        try {
            long now = Instant.now().getEpochSecond();
            SharedPreferences storage = prefs(context);
            JSONObject seen = new JSONObject(storage.getString("controls", "{}"));
            if (seen.has(id) || now < storage.getLong(CLOCK,0)-30) return false;
            for (Iterator<String> it = seen.keys(); it.hasNext();) {
                if (seen.getLong(it.next()) < now-180) it.remove();
            }
            if (seen.length() >= 1024) return false;
            var edit = storage.edit();
            if ("dtmf".equals(command.optString("type"))) {
                String session = CloudBox.digest(command.getJSONObject("call").getString("call_uuid"));
                long seq = command.getLong("sequence");
                if (seq <= 0 || (session.equals(storage.getString("dtmfSession",""))
                        && seq <= storage.getLong("dtmfSequence",0))) return false;
                edit.putString("dtmfSession",session).putLong("dtmfSequence",seq);
            }
            return edit.putString("controls",seen.put(id,now).toString())
                    .putLong(CLOCK,Math.max(now,storage.getLong(CLOCK,0))).commit();
        } catch (Exception invalid) { return false; }
    }

    /** Reserve before dispatch, including across process death. Never store a number or SIM. */
    static synchronized boolean reserveDial(Context context, JSONObject command) {
        try {
            JSONObject call = command.getJSONObject("call");
            if (!validMediaSecret(call.optString("call_secret"))) return false;
            call.put("relay_url", origin(call.getString("relay_url")));
            long now = Instant.now().getEpochSecond();
            try (VoiceSession.Binding binding = trusted(context, call.getString("relay_url"))) {
                binding.verifyDial(command, now);
            }
            String id = command.getString("command_id").toLowerCase(java.util.Locale.ROOT);
            SharedPreferences storage = prefs(context);
            long high = storage.getLong(CLOCK, 0);
            if (now < high - 120) return false;
            JSONObject seen = new JSONObject(storage.getString(DIALS, "{}"));
            if (seen.has(id)) return false;
            for (Iterator<String> it = seen.keys(); it.hasNext();) {
                if (seen.getLong(it.next()) < now - 240) it.remove();
            }
            if (seen.length() >= 512) return false;
            seen.put(id, command.getLong("voice_time"));
            return storage.edit().putString(DIALS, seen.toString()).putLong(CLOCK, Math.max(high, now)).commit();
        } catch (Exception unavailable) { return false; }
    }
}

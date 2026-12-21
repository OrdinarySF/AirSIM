package com.airsim.phonecontrol;

import android.content.Context;
import org.json.JSONObject;
import java.security.SecureRandom;
import java.time.Instant;
import static com.airsim.phonecontrol.VoiceCrypto.*;
import static com.airsim.phonecontrol.PairingCrypto.*;
import static java.nio.charset.StandardCharsets.UTF_8;

final class VoiceFixture {
    private static final byte[] ROOT = new byte[32];
    private static final String DEVICE = "test-device", AGENT = "test-agent";
    private static final String RELAY = "https://example.invalid";

    static void stage(Context context) throws Exception {
        JSONObject registration = new JSONObject().put("device_id", DEVICE).put("android_agent_id", AGENT)
                .put("relay_url", RELAY).put("android_device_name", "test").put("android_agent_kind", "standalone")
                .put("android_phone_number", "test");
        context.getSharedPreferences("standalone_agent", 0).edit()
                .putString("registration", registration.toString()).apply();
        VoiceKeyStore.stage(context, DEVICE, AGENT, ROOT);
    }

    static void trust(Context context) throws Exception {
        stage(context);
        VoiceKeyStore.trust(context, fingerprint(ROOT));
    }

    static JSONObject signDial(JSONObject command) throws Exception {
        long time = Instant.now().getEpochSecond();
        byte[] input = join(field(DEVICE), field(AGENT), field(command.getString("command_id")),
                field(command.getString("number")), field(""), number(time));
        return command.put("voice_time", time).put("voice_dial", base64URL(mac(ROOT, "AirSIMVoiceDial/v1", input)));
    }

    static JSONObject proof(JSONObject next, JSONObject challenge, String direction) throws Exception {
        byte[] ios = decodeBase64URL(challenge.getString("voice_i"));
        byte[] android = decodeBase64URL(challenge.getString("voice_a"));
        byte[] c = join("AirSIMVoice/v1".getBytes(UTF_8), field(DEVICE), field(AGENT),
                field(next.getString("call_id")), field(next.getString("call_uuid")),
                number(next.getLong("generation")), field(direction), ios, android);
        if (!base64URL(mac(ROOT, "A", c)).equals(challenge.getString("voice_mac"))) throw new AssertionError();
        return next.put("voice_i", base64URL(ios)).put("voice_a", base64URL(android))
                .put("voice_mac", base64URL(mac(ROOT, "I", c)));
    }

    static StandaloneWebSocket controlSocket(JSONObject... commands) throws Exception {
        byte[] ios = new byte[32];
        new SecureRandom().nextBytes(ios);
        JSONObject hello = new JSONObject(commands[0].toString()).put("action", "voice_hello").put("voice_i", base64URL(ios));
        StandaloneWebSocket[] owner = new StandaloneWebSocket[1];
        return owner[0] = new StandaloneWebSocket(new StandaloneWebSocket.Read() {
            int index = -1;
            public StandaloneWebSocket.Message run() throws Exception {
                if (index == commands.length) throw new java.io.EOFException("fixture exhausted");
                JSONObject next = index++ < 0 ? hello : new JSONObject(commands[index - 1].toString());
                if (next != hello) {
                    StandaloneWebSocket socket = owner[0];
                    JSONObject challenge = new JSONObject(socket.text.get(0));
                    if (!base64URL(ios).equals(challenge.getString("voice_i"))) throw new AssertionError();
                    proof(next, challenge, socket.direction);
                }
                return new StandaloneWebSocket.Message(1, next.toString().getBytes(UTF_8));
            }
        });
    }
}

package com.airsim.phonecontrol;

import org.json.JSONObject;

import java.security.GeneralSecurityException;
import java.security.MessageDigest;
import java.security.SecureRandom;
import java.util.Arrays;
import java.util.Locale;
import java.util.UUID;

import static com.airsim.phonecontrol.VoiceCrypto.*;
import static java.nio.charset.StandardCharsets.UTF_8;

/** One Android endpoint on one WebSocket. No state is restored across connections. */
final class VoiceSession implements AutoCloseable {
    record Binding(String device, String agent, byte[] root) implements AutoCloseable {
        Binding {
            if (device.isBlank() || agent.isBlank() || root.length != 32) throw new IllegalArgumentException();
        }

        void verifyDial(JSONObject command, long now) throws Exception {
            String id = command.getString("command_id").toLowerCase(Locale.ROOT);
            JSONObject call = command.getJSONObject("call");
            long time = integer(command, "voice_time");
            String number = command.getString("number");
            String account = command.optString("sim_account", "");
            require("dial".equals(command.optString("type")) && UUID.fromString(id).toString().equals(id)
                    && time >= now - 120 && time <= now + 120 && !number.isEmpty()
                    && ("outgoing-" + id).equals(call.optString("call_id"))
                    && integer(call, "generation") == 1 && "outgoing".equals(call.optString("direction"))
                    && UUID.fromString(call.getString("call_uuid")).toString().equalsIgnoreCase(call.getString("call_uuid")));
            byte[] input = join(field(device), field(agent), field(id), field(number), field(account), number(time));
            require(MessageDigest.isEqual(mac(root, "AirSIMVoiceDial/v1", input), decode(command, "voice_dial")));
        }

        @Override public void close() { Arrays.fill(root, (byte) 0); }
    }

    private final Binding binding;
    private final String callID, uuid;
    private final long generation;
    private final byte[] prefix;
    private final SecureRandom random;
    private byte[] ios, android, transcript;
    private Frames frames;
    private boolean verified;
    private boolean closed;

    VoiceSession(Binding binding, String callID, String uuid, long generation, String direction, SecureRandom random) {
        if (callID.isBlank() || uuid.isBlank() || generation <= 0
                || !("incoming".equals(direction) || "outgoing".equals(direction))) throw new IllegalArgumentException();
        this.binding = binding;
        this.callID = callID;
        this.uuid = uuid.toLowerCase(Locale.ROOT);
        this.generation = generation;
        this.random = random;
        prefix = join("AirSIMVoice/v1".getBytes(UTF_8), field(binding.device), field(binding.agent),
                field(callID), field(this.uuid), number(generation), field(direction));
    }

    private static void require(boolean ok) throws GeneralSecurityException {
        if (!ok) throw new GeneralSecurityException("voice_authentication_failed");
    }

    private static long integer(JSONObject value, String name) throws Exception {
        Object n = value.get(name);
        require(n instanceof Long || n instanceof Integer);
        return ((Number) n).longValue();
    }

    private static byte[] decode(JSONObject message, String name) throws Exception {
        String text = message.optString(name, "");
        require(text.length() == 43);
        byte[] bytes = PairingCrypto.decodeBase64URL(text);
        require(bytes.length == 32 && PairingCrypto.base64URL(bytes).equals(text));
        return bytes;
    }

    private void check(JSONObject message, String action) throws Exception {
        require(!closed && action.equals(message.optString("action")) && callID.equals(message.optString("call_id"))
                && uuid.equalsIgnoreCase(message.optString("call_uuid")) && generation == integer(message, "generation"));
    }

    private JSONObject status(String status, String label) throws Exception {
        return new JSONObject().put("status", status).put("call_id", callID).put("call_uuid", uuid)
                .put("generation", generation).put("voice_mac", PairingCrypto.base64URL(mac(binding.root, label, transcript)));
    }

    synchronized JSONObject challenge(JSONObject hello) throws Exception {
        check(hello, "voice_hello");
        byte[] nonce = decode(hello, "voice_i");
        if (!Arrays.equals(ios, nonce)) {
            frames = null;
            verified = false;
            ios = nonce;
            android = new byte[32];
            random.nextBytes(android);
            transcript = join(prefix, ios, android);
        }
        return status("voice_challenge", "A").put("voice_i", PairingCrypto.base64URL(ios))
                .put("voice_a", PairingCrypto.base64URL(android));
    }

    synchronized void verifyAnswer(JSONObject answer) throws Exception {
        check(answer, "answer");
        require(transcript != null && Arrays.equals(ios, decode(answer, "voice_i"))
                && Arrays.equals(android, decode(answer, "voice_a"))
                && MessageDigest.isEqual(mac(binding.root, "I", transcript), decode(answer, "voice_mac")));
        verified = true;
    }

    // Called only after Telecom admission. Retried answers must never rewind counters.
    synchronized JSONObject acknowledge() throws Exception {
        require(!closed && verified);
        if (frames == null) frames = new Frames(binding.root, transcript);
        return status("answer_ok", "K");
    }

    synchronized JSONObject active() throws Exception {
        require(frames != null);
        return status("active", "T");
    }

    synchronized boolean ready() { return frames != null; }

    synchronized byte[] seal(byte[] pcm) throws GeneralSecurityException {
        require(frames != null);
        return frames.seal(pcm);
    }

    synchronized byte[] open(byte[] wire) throws GeneralSecurityException {
        require(frames != null);
        return frames.open(wire);
    }

    @Override public synchronized void close() {
        closed = true;
        frames = null;
        binding.close();
    }
}

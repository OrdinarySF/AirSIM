package com.airsim.phonecontrol;

import org.json.JSONObject;
import java.nio.file.Files;
import java.nio.file.Path;
import java.security.SecureRandom;
import java.util.Arrays;

import static com.airsim.phonecontrol.PairingCrypto.*;

public final class VoiceTests {
    private static JSONObject vector;

    private static void check(boolean condition) {
        if (!condition) throw new AssertionError();
    }

    private interface Attempt { void run() throws Exception; }
    private static void reject(Attempt attempt) {
        try { attempt.run(); }
        catch (Exception expected) { return; }
        throw new AssertionError("accepted invalid voice input");
    }

    private static String text(String name) { return vector.getString(name); }
    private static byte[] bytes(String name) { return decodeBase64URL(text(name)); }

    private static VoiceSession session(String root, String id, SecureRandom entropy) {
        return new VoiceSession(new VoiceSession.Binding(text("device_id"), text("agent_id"), bytes(root)),
                id, text("call_uuid"), 1, "outgoing", entropy);
    }

    private static final SecureRandom FIXED = new SecureRandom() {
        @Override public void nextBytes(byte[] value) {
            System.arraycopy(bytes("voice_a"), 0, value, 0, value.length);
        }
    };

    private static void authenticatedClaim() throws Exception {
        PairingSession session = PairingSession.create(1);
        var client = generateKeyMaterial();
        String device = text("device_id"), agent = text("agent_id");
        byte[] shared = sharedSecret(client.privateRaw, session.publicKey());
        byte[] key = deriveKey(shared, session.id(), session.code());
        byte[] claim = seal(new byte[]{1}, key, session.id());
        reject(() -> session.voiceRoot(device, agent));
        session.claim(client.publicRaw, claim, 2);
        check(Arrays.equals(session.voiceRoot(device, agent),
                VoiceCrypto.pair(shared, session.id(), client.publicRaw, session.publicKey(), device, agent)));
        session.destroy();
        reject(() -> session.voiceRoot(device, agent));
    }

    public static void main(String[] args) throws Exception {
        vector = new JSONObject(Files.readString(Path.of(args[0])));
        authenticatedClaim();
        byte[] secret = new byte[32];
        for (int i = 0; i < secret.length; i++) secret[i] = (byte) (32 + i);
        byte[] shared = sharedSecret(secret, bytes("ios_pub"));
        check(Arrays.equals(shared, bytes("shared")));
        byte[] root = VoiceCrypto.pair(shared, text("session_id"), bytes("ios_pub"), bytes("android_pub"),
                text("device_id"), text("agent_id"));
        check(Arrays.equals(root, bytes("root")) && VoiceCrypto.fingerprint(root).equals(text("fingerprint")));
        check(!Arrays.equals(root, VoiceCrypto.pair(shared, text("session_id"), bytes("android_pub"),
                bytes("ios_pub"), text("device_id"), text("agent_id"))));

        JSONObject hello = new JSONObject().put("call_id", text("call_id")).put("call_uuid", text("call_uuid"))
                .put("generation", 1).put("action", "voice_hello").put("voice_i", text("voice_i"));
        JSONObject answer = new JSONObject(hello.toString()).put("action", "answer")
                .put("voice_a", text("voice_a")).put("voice_mac", text("answer"));
        VoiceSession session = session("root", text("call_id"), FIXED);
        byte[] pcm = bytes("pcm"), up = bytes("up0");
        reject(() -> session.verifyAnswer(answer));
        reject(() -> session.seal(pcm));
        reject(() -> session.open(up));
        check(session.challenge(hello).getString("voice_mac").equals(text("challenge")));
        reject(session::acknowledge);
        reject(() -> session.verifyAnswer(new JSONObject(answer.toString()).put("voice_mac", text("challenge"))));
        reject(() -> session.verifyAnswer(new JSONObject(answer.toString()).put("generation", 2)));
        session.verifyAnswer(answer);
        reject(() -> session.seal(pcm));
        check(session.acknowledge().getString("voice_mac").equals(text("ack")));
        check(Arrays.equals(session.seal(pcm), bytes("down0")));
        session.challenge(hello);
        session.verifyAnswer(answer);
        session.acknowledge();
        check(Arrays.equals(session.seal(pcm), bytes("down1")));
        reject(() -> session.seal(new byte[319]));
        reject(() -> session.open(pcm));
        reject(() -> session.open(new byte[340]));
        reject(() -> session.open(bytes("down0")));
        reject(() -> session.open(Arrays.copyOf(up, 348)));
        reject(() -> session.open(Arrays.copyOf(up, 350)));
        for (int index : new int[]{0, 4, 12, 13, 348}) {
            byte[] bad = up.clone();
            bad[index] ^= 1;
            reject(() -> session.open(bad));
        }
        check(Arrays.equals(session.open(up), pcm));
        reject(() -> session.open(up));
        long start = System.nanoTime();
        for (int i = 0; i < 5000; i++) check(session.seal(pcm).length == 349);
        long elapsed = (System.nanoTime() - start) / 1_000_000;
        check(elapsed < 5000 * 20);
        session.challenge(new JSONObject(hello.toString()).put("voice_i", text("voice_a")));
        reject(() -> session.seal(pcm));
        reject(() -> session.verifyAnswer(answer));
        session.close();
        reject(() -> session.challenge(hello));
        for (VoiceSession other : new VoiceSession[]{session("shared", text("call_id"), FIXED),
                session("root", text("call_id"), new SecureRandom())}) {
            other.challenge(hello);
            reject(() -> other.verifyAnswer(answer));
            reject(() -> other.open(up));
        }
        VoiceSession changed = session("root", "different", FIXED);
        changed.challenge(new JSONObject(hello.toString()).put("call_id", "different"));
        reject(() -> changed.verifyAnswer(new JSONObject(answer.toString()).put("call_id", "different")));

        VoiceSession.Binding binding = new VoiceSession.Binding(text("device_id"), text("agent_id"), root);
        JSONObject dial = new JSONObject(vector.toString()).put("type", "dial").put("call", vector);
        long now = vector.getLong("voice_time");
        binding.verifyDial(dial, now);
        reject(() -> binding.verifyDial(dial, now + 121));
        reject(() -> binding.verifyDial(dial, now - 121));
        for (String key : new String[]{"command_id", "number", "sim_account", "voice_time", "voice_dial", "type"})
            reject(() -> binding.verifyDial(new JSONObject(dial.toString()).put(key, "altered"), now));
        for (String key : new String[]{"call_id", "direction", "generation"}) {
            JSONObject wrong = new JSONObject(dial.toString());
            wrong.getJSONObject("call").put(key, "altered");
            reject(() -> binding.verifyDial(wrong, now));
        }
        System.out.println("VoiceTests passed, JVM seal 5000 frames in " + elapsed + " ms");
    }
}

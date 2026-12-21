package com.airsim.phonecontrol;

import org.json.JSONArray;
import org.json.JSONObject;
import java.security.GeneralSecurityException;
import java.security.SecureRandom;
import java.time.Instant;
import java.util.Arrays;
import java.util.Iterator;
import java.util.UUID;
import javax.crypto.Cipher;
import javax.crypto.spec.GCMParameterSpec;
import javax.crypto.spec.SecretKeySpec;

import static com.airsim.phonecontrol.VoiceCrypto.*;
import static com.airsim.phonecontrol.PairingCrypto.base64URL;
import static com.airsim.phonecontrol.SMSJournal.Outcome;
import static java.nio.charset.StandardCharsets.UTF_8;

/** Personal only. Envelopes have a fresh HKDF salt and GCM nonce on every seal.
 * The verified pairing root is never sent to the Relay or used as an AES key. */
final class SealedSMS {
    private static final SecureRandom RANDOM = new SecureRandom();
    private final VoiceSession.Binding binding;

    SealedSMS(VoiceSession.Binding binding) { this.binding = binding; }

    private static void require(boolean ok) throws GeneralSecurityException {
        if (!ok) throw new GeneralSecurityException("sms_rejected");
    }

    private byte[] crypt(int mode, String purpose, String id, byte[] salt, byte[] nonce, byte[] input)
            throws Exception {
        byte[] aad = join("AirSIM/SMS-Out/v1".getBytes(UTF_8), field(purpose),
                field(binding.device()), field(binding.agent()), field(id));
        byte[] key = derive(binding.root(), salt, aad);
        try {
            Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
            cipher.init(mode, new SecretKeySpec(key, "AES"), new GCMParameterSpec(128, nonce));
            cipher.updateAAD(aad);
            return cipher.doFinal(input);
        } finally { Arrays.fill(key, (byte) 0); }
    }

    private String seal(String purpose, String id, String text) throws Exception {
        byte[] salt = new byte[32], nonce = new byte[12];
        RANDOM.nextBytes(salt);
        RANDOM.nextBytes(nonce);
        return base64URL(join(salt, nonce, crypt(Cipher.ENCRYPT_MODE, purpose, id, salt, nonce, text.getBytes(UTF_8))));
    }

    String roster(JSONArray slots) throws Exception {
        return seal("roster", "", new JSONObject().put("time", Instant.now().getEpochSecond())
                .put("slots", slots).toString());
    }

    record Line(String account, int slot, int subscription) {
        boolean matches(JSONArray slots) {
            try {
                int matches = 0;
                if (account.isBlank() || slot < 0 || slot >= 8 || subscription < 0 ||
                        subscription == Integer.MAX_VALUE || slots.length() > 8) return false;
                for (int i = 0; i < slots.length(); i++) {
                    JSONObject s = slots.getJSONObject(i);
                    boolean a = account.equals(s.getString("id"));
                    boolean b = slot == s.getInt("slot_index");
                    boolean c = subscription == s.getInt("sub_id");
                    if (a && b && c) matches++;
                    else if (a || b || c) return false;
                }
                return matches == 1;
            } catch (Exception invalid) { return false; }
        }
    }

    interface Endpoint {
        boolean current();
        JSONArray slots();
        Outcome send(AgentCommand command, Line line, long issued);
    }

    JSONObject execute(JSONObject command, SMSJournal journal, Endpoint phone) throws Exception {
        String id = command.getString("command_id");
        require(phone.current() && UUID.fromString(id).toString().equals(id)
                && binding.agent().equals(command.getString("target_agent_id"))
                && "sms_out_v1".equals(command.getString("type")));
        for (Iterator<String> it = command.keys(); it.hasNext();) {
            require(switch (it.next()) {
                case "command_id", "target_agent_id", "type", "issued_at", "expires_at", "box" -> true;
                default -> false;
            });
        }
        String box = command.getString("box");
        require(box.length() <= 24576);
        byte[] wire = PairingCrypto.decodeBase64URL(box);
        require(wire.length > 60 && box.equals(base64URL(wire)));
        byte[] plain = crypt(Cipher.DECRYPT_MODE, "send", id, Arrays.copyOf(wire, 32),
                Arrays.copyOfRange(wire, 32, 44), Arrays.copyOfRange(wire, 44, wire.length));
        JSONObject request = new JSONObject(new String(plain, UTF_8));
        long issued = request.getLong("time");
        String number = request.getString("number"), body = request.getString("body");
        require(number.matches("\\+?[0-9]{1,80}") && SMSPayloadPolicy.validBody(body));
        Line line = new Line(request.getString("account"), request.getInt("slot"), request.getInt("subscription"));
        String digest = base64URL(hash(wire));
        Outcome result = journal.once(id, digest, issued, () -> {
            if (!phone.current() || !line.matches(phone.slots())) return new Outcome("line", 0);
            return phone.send(new AgentCommand(id, "send_sms", "", number, body, line.account()), line, issued);
        });
        // Identical outer status and fixed receipt size for all authenticated outcomes.
        JSONObject receipt = new JSONObject().put("code", result.code()).put("segments", result.segments())
                .put("digest", digest);
        String padded = String.format(java.util.Locale.ROOT, "%-160s", receipt.toString());
        return new JSONObject().put("command_id", id).put("status", "completed")
                .put("result", new JSONObject().put("box", seal("receipt", id, padded)));
    }
}

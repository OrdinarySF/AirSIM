package com.airsim.phonecontrol;

import org.json.JSONObject;
import javax.crypto.Cipher;
import javax.crypto.spec.GCMParameterSpec;
import javax.crypto.spec.SecretKeySpec;
import java.security.GeneralSecurityException;
import java.security.SecureRandom;
import java.time.Instant;
import java.util.Arrays;
import java.util.Base64;
import static java.nio.charset.StandardCharsets.UTF_8;
import static com.airsim.phonecontrol.VoiceCrypto.*;

/** Personal cloud protocol. A fresh subkey and random GCM nonce for each envelope.
 * Never use the relay credential here. The two peers must agree on both identities. */
final class CloudBox {
    private static final SecureRandom RANDOM = new SecureRandom();
    private final byte[] root;
    private final byte[] context;

    CloudBox(byte[] root, String device, String agent) throws GeneralSecurityException {
        if (root.length != 32 || device.isBlank() || agent.isBlank()) throw new GeneralSecurityException();
        this.root = root;
        context = join("AirSIM/Cloud/v1".getBytes(UTF_8), field(device), field(agent));
    }

    CloudBox(VoiceSession.Binding key) throws GeneralSecurityException {
        this(key.root(), key.device(), key.agent());
    }

    static String encode(byte[] data) { return Base64.getUrlEncoder().withoutPadding().encodeToString(data); }
    static String digest(String value) throws Exception { return encode(hash(value.getBytes(UTF_8))); }

    String alias(String purpose, String id) throws Exception {
        return encode(mac(root, "AirSIM/Alias/v1", join(context, field(purpose), field(id))));
    }

    private Cipher cipher(int mode, String purpose, String id, byte[] salt, byte[] nonce) throws Exception {
        byte[] info = join(context, field(purpose), field(id));
        byte[] key = derive(root, salt, info);
        try {
            Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
            cipher.init(mode, new SecretKeySpec(key, "AES"), new GCMParameterSpec(128, nonce));
            cipher.updateAAD(info);
            return cipher;
        } finally { Arrays.fill(key, (byte)0); }
    }

    String seal(String purpose, String id, JSONObject value) throws Exception {
        byte[] salt = new byte[32], nonce = new byte[12];
        RANDOM.nextBytes(salt);
        RANDOM.nextBytes(nonce);
        byte[] json = new JSONObject().put("t", Instant.now().getEpochSecond())
                .put("v", value).toString().getBytes(UTF_8);
        int block = purpose.equals("inbox") ? 32 : 512;
        int length = ((json.length + block - 1) / block) * block;
        if (length > 32768) throw new GeneralSecurityException();
        byte[] padded = Arrays.copyOf(json, length);
        Arrays.fill(padded, json.length, length, (byte)32);
        return encode(join(salt, nonce, cipher(Cipher.ENCRYPT_MODE, purpose, id, salt, nonce).doFinal(padded)));
    }

    JSONObject open(String purpose, String id, String box, long age) throws Exception {
        if (box.length() > 44000) throw new GeneralSecurityException();
        byte[] raw = Base64.getUrlDecoder().decode(box);
        if (raw.length <= 60 || !encode(raw).equals(box)) throw new GeneralSecurityException();
        Cipher cipher = cipher(Cipher.DECRYPT_MODE, purpose, id,
                Arrays.copyOf(raw, 32), Arrays.copyOfRange(raw, 32, 44));
        JSONObject message = new JSONObject(new String(cipher.doFinal(raw, 44, raw.length-44), UTF_8));
        long t = message.getLong("t"), now = Instant.now().getEpochSecond();
        if (t < now-age || t > now+30) throw new GeneralSecurityException();
        return message.getJSONObject("v");
    }
}

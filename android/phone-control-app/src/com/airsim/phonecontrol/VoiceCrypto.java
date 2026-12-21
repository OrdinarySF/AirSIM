package com.airsim.phonecontrol;

import org.bouncycastle.crypto.digests.SHA256Digest;
import org.bouncycastle.crypto.generators.HKDFBytesGenerator;
import org.bouncycastle.crypto.params.HKDFParameters;

import java.nio.ByteBuffer;
import java.security.GeneralSecurityException;
import java.security.MessageDigest;
import java.util.Arrays;
import java.util.Locale;
import javax.crypto.Cipher;
import javax.crypto.Mac;
import javax.crypto.spec.GCMParameterSpec;
import javax.crypto.spec.SecretKeySpec;

import static java.nio.charset.StandardCharsets.UTF_8;

/** ASV1. Only fixed-width binary fields and length-prefixed UTF-8 enter the transcript. */
final class VoiceCrypto {
    private VoiceCrypto() {}

    static byte[] pair(byte[] shared, String sessionID, byte[] iosPublic, byte[] androidPublic,
                       String device, String agent) {
        return derive(shared, sessionID.getBytes(UTF_8), join("AirSIMVoicePair/v1".getBytes(UTF_8),
                iosPublic, androidPublic, field(device), field(agent)));
    }

    static String fingerprint(byte[] root) throws GeneralSecurityException {
        byte[] hash = hash(join("AirSIMVoiceVerify/v1".getBytes(UTF_8), root));
        StringBuilder out = new StringBuilder();
        for (int i = 0; i < 16; i++) {
            if (i > 0 && i % 2 == 0) out.append(' ');
            out.append(String.format(Locale.ROOT, "%02X", hash[i]));
        }
        return out.toString();
    }

    static byte[] field(String text) {
        byte[] bytes = text.getBytes(UTF_8);
        return ByteBuffer.allocate(4 + bytes.length).putInt(bytes.length).put(bytes).array();
    }

    static byte[] number(long value) { return ByteBuffer.allocate(8).putLong(value).array(); }

    static byte[] join(byte[]... parts) {
        int size = 0;
        for (byte[] part : parts) size += part.length;
        ByteBuffer out = ByteBuffer.allocate(size);
        for (byte[] part : parts) out.put(part);
        return out.array();
    }

    static byte[] hash(byte[] data) throws GeneralSecurityException {
        return MessageDigest.getInstance("SHA-256").digest(data);
    }

    static byte[] mac(byte[] root, String label, byte[] transcript) throws GeneralSecurityException {
        Mac mac = Mac.getInstance("HmacSHA256");
        mac.init(new SecretKeySpec(root, "HmacSHA256"));
        mac.update(label.getBytes(UTF_8));
        return mac.doFinal(transcript);
    }

    static byte[] derive(byte[] root, byte[] salt, byte[] info) {
        HKDFBytesGenerator hkdf = new HKDFBytesGenerator(new SHA256Digest());
        hkdf.init(new HKDFParameters(root, salt, info));
        byte[] output = new byte[32];
        hkdf.generateBytes(output, 0, output.length);
        return output;
    }

    static final class Frames {
        private static final int MAGIC = 0x41535631; // ASV1
        private static final int HEADER = 13;
        private static final int PCM = 320;
        private final SecretKeySpec rx, tx;
        private long received = -1;
        private long next;

        Frames(byte[] root, byte[] transcript) throws GeneralSecurityException {
            byte[] salt = hash(transcript);
            rx = key(root, salt, (byte) 1);
            tx = key(root, salt, (byte) 2);
        }

        private static SecretKeySpec key(byte[] root, byte[] salt, byte direction) {
            byte[] key = derive(root, salt, join("AirSIMVoiceKey/v1".getBytes(UTF_8), new byte[]{direction}));
            try { return new SecretKeySpec(key, "AES"); }
            finally { Arrays.fill(key, (byte) 0); }
        }

        private static Cipher cipher(int mode, SecretKeySpec key, long sequence, byte[] header)
                throws GeneralSecurityException {
            Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
            byte[] nonce = ByteBuffer.allocate(12).putInt(0).putLong(sequence).array();
            cipher.init(mode, key, new GCMParameterSpec(128, nonce));
            cipher.updateAAD(header, 0, HEADER);
            return cipher;
        }

        synchronized byte[] seal(byte[] pcm) throws GeneralSecurityException {
            if (pcm.length != PCM || next < 0) throw new GeneralSecurityException();
            long seq = next++;
            byte[] header = ByteBuffer.allocate(HEADER).putInt(MAGIC).put((byte) 2).putLong(seq).array();
            return join(header, cipher(Cipher.ENCRYPT_MODE, tx, seq, header).doFinal(pcm));
        }

        synchronized byte[] open(byte[] wire) throws GeneralSecurityException {
            if (wire.length != HEADER + PCM + 16) throw new GeneralSecurityException();
            ByteBuffer header = ByteBuffer.wrap(wire);
            if (header.getInt() != MAGIC || header.get() != 1) throw new GeneralSecurityException();
            long seq = header.getLong();
            if (seq <= received) throw new GeneralSecurityException();
            byte[] pcm = cipher(Cipher.DECRYPT_MODE, rx, seq, wire).doFinal(wire, HEADER, PCM + 16);
            received = seq;
            return pcm;
        }
    }
}

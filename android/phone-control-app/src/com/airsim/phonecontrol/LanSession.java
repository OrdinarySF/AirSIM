package com.airsim.phonecontrol;

import com.airsim.bridge.SealedRecords;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.security.GeneralSecurityException;
import java.security.MessageDigest;
import java.util.Arrays;
import java.util.HashMap;
import java.util.Map;
import java.util.function.BooleanSupplier;

/** Personal LAN v1. One client ephemeral key per exchange. Never look up a peer by
 * address, agent name or a reusable wire identifier. Only derive from local pairings. */
final class LanSession {
    static final String CONTROL = "control", MEDIA = "pcm", WATCH = "watch", GRANT = "watch-pcm";
    static final int HELLO = 64;
    final String owner, purpose;
    String companionCall;
    final byte[] reply;
    final SealedRecords records;
    private final BooleanSupplier paired;
    private final long created = System.nanoTime();

    private LanSession(String owner, String purpose, byte[] reply, SealedRecords records, BooleanSupplier paired) {
        this.owner = owner;
        this.purpose = purpose;
        this.reply = reply;
        this.records = records;
        this.paired = paired;
    }

    static LanSession accept(byte[] hello, byte[] root, String owner, String purpose, BooleanSupplier paired)
            throws IOException, GeneralSecurityException {
        if (hello.length != HELLO || root.length < 32) throw new IOException("bad LAN hello");
        byte[] label = ("AirSIM/lan/1/" + purpose + "/").getBytes(StandardCharsets.US_ASCII);
        byte[] client = Arrays.copyOf(hello, 32);
        byte[] expected = SealedRecords.mac(root, label, client);
        if (!MessageDigest.isEqual(expected, Arrays.copyOfRange(hello, 32, HELLO))) return null;
        if (!paired.getAsBoolean()) throw new IOException("pairing revoked");
        PairingCrypto.KeyMaterial keys = PairingCrypto.generateKeyMaterial();
        byte[] shared;
        try { shared = PairingCrypto.sharedSecret(keys.privateRaw, client); }
        finally { Arrays.fill(keys.privateRaw, (byte)0); }
        byte[] context = ByteBuffer.allocate(label.length + 64).put(label).put(client).put(keys.publicRaw).array();
        // HKDF-Extract(salt = PSK, IKM = X25519), Expand bound to both public keys and purpose.
        byte[] prk;
        try { prk = SealedRecords.mac(root, shared); }
        finally { Arrays.fill(shared, (byte)0); }
        try {
            byte[] reply = ByteBuffer.allocate(64).put(keys.publicRaw)
                    .put(SealedRecords.expand(prk, context, "server")).array();
            return new LanSession(owner, purpose, reply, new SealedRecords(prk, context, true), paired);
        } finally { Arrays.fill(prk, (byte)0); }
    }

    void requireCurrent() throws IOException {
        if (!paired.getAsBoolean()) throw new IOException("pairing revoked");
    }

    /** HTTP proxies may open a fresh TCP socket. Consume the server challenge exactly once,
     * even on failure. A restart loses every challenge, so captured POSTs remain unusable. */
    static final class Challenges {
        private final Map<String, LanSession> pending = new HashMap<>();
        private static boolean expired(LanSession session) {
            return System.nanoTime() - session.created > 10_000_000_000L;
        }
        synchronized void add(LanSession session) throws IOException {
            pending.values().removeIf(Challenges::expired);
            if (pending.size() >= 128) throw new IOException("LAN queue full");
            pending.put(PairingCrypto.base64URL(Arrays.copyOf(session.reply, 32)), session);
        }
        synchronized LanSession take(byte[] id) throws IOException {
            LanSession session = pending.remove(PairingCrypto.base64URL(id));
            if (session == null || expired(session)) throw new IOException("stale LAN request");
            session.requireCurrent();
            return session;
        }
    }
}

package com.airsim.phonecontrol;

import java.security.GeneralSecurityException;
import java.security.SecureRandom;
import java.util.Locale;
import java.util.UUID;

public final class PairingSession {
    public static final long LIFETIME_MILLIS = 120_000L;

    private final String id;
    private final String code;
    private final long expiresAtMillis;
    private final byte[] privateKey;
    private final byte[] publicKey;
    private boolean used;
    private int attempts;
    private byte[] claimedPublicKey;
    private byte[] receiptKey;

    private PairingSession(String id, String code, long expiresAtMillis, byte[] privateKey, byte[] publicKey) {
        this.id = id;
        this.code = code;
        this.expiresAtMillis = expiresAtMillis;
        this.privateKey = privateKey;
        this.publicKey = publicKey;
    }

    public static PairingSession create(long nowMillis) throws GeneralSecurityException {
        SecureRandom random = new SecureRandom();
        PairingCrypto.KeyMaterial keys = PairingCrypto.generateKeyMaterial();
        String code = String.format(Locale.ROOT, "%06d", random.nextInt(1_000_000));
        return new PairingSession(UUID.randomUUID().toString(), code, nowMillis + LIFETIME_MILLIS,
                keys.privateRaw, keys.publicRaw);
    }

    static PairingSession personal(long nowMillis) throws GeneralSecurityException {
        SecureRandom random = new SecureRandom();
        PairingCrypto.KeyMaterial keys = PairingCrypto.generateKeyMaterial();
        StringBuilder code = new StringBuilder();
        for (int j = 0; j < 26; ++j) code.append(PairingCrypto.ALPHABET.charAt(random.nextInt(32)));
        return new PairingSession(UUID.randomUUID().toString(), code.toString(), nowMillis + LIFETIME_MILLIS,
                keys.privateRaw, keys.publicRaw);
    }

    String proof() throws GeneralSecurityException {
        return PairingCrypto.helloProof(code, id, publicKey, expiresAtMillis);
    }

    public String id() { return id; }
    public String code() { return code; }
    public long expiresAtMillis() { return expiresAtMillis; }
    public byte[] publicKey() { return publicKey.clone(); }

    public synchronized byte[] claim(byte[] clientPublicKey, byte[] sealedRegistration, long nowMillis)
            throws GeneralSecurityException {
        if (used) throw new GeneralSecurityException("pairing session already used");
        if (nowMillis > expiresAtMillis) throw new GeneralSecurityException("pairing session expired");
        if (code.length() == 26 && ++attempts > 5) throw new GeneralSecurityException("pairing attempts exhausted");
        byte[] shared = PairingCrypto.sharedSecret(privateKey, clientPublicKey);
        try {
            boolean secure = code.length() == 26;
            byte[] key = secure ? PairingCrypto.pairingKey(shared, code, id, publicKey, clientPublicKey, "claim")
                    : PairingCrypto.deriveKey(shared, id, code);
            try {
                byte[] plaintext = PairingCrypto.open(sealedRegistration, key, id);
                if (secure) receiptKey = PairingCrypto.pairingKey(shared, code, id, publicKey, clientPublicKey, "receipt");
                used = true;
                claimedPublicKey = clientPublicKey.clone();
                return plaintext;
            } finally { java.util.Arrays.fill(key, (byte) 0); }
        } finally { java.util.Arrays.fill(shared, (byte) 0); }
    }

    synchronized byte[] receipt(byte[] body) throws GeneralSecurityException {
        if (receiptKey == null) throw new GeneralSecurityException("pairing not authenticated");
        try { return PairingCrypto.seal(body, receiptKey, id); }
        finally {
            java.util.Arrays.fill(receiptKey, (byte)0);
            receiptKey = null;
        }
    }

    synchronized byte[] voiceRoot(String device, String agent) throws GeneralSecurityException {
        if (claimedPublicKey == null) throw new GeneralSecurityException();
        byte[] shared = PairingCrypto.sharedSecret(privateKey, claimedPublicKey);
        try { return VoiceCrypto.pair(shared, id, claimedPublicKey, publicKey, device, agent); }
        finally { java.util.Arrays.fill(shared, (byte) 0); }
    }

    synchronized void destroy() {
        claimedPublicKey = null;
        if (receiptKey != null) java.util.Arrays.fill(receiptKey, (byte)0);
        receiptKey = null;
        java.util.Arrays.fill(privateKey, (byte) 0);
        used = true;
    }
}

package com.airsim.phonecontrol;

import javax.crypto.KeyGenerator;
import javax.crypto.SecretKey;

/** Substitute only the OS keystore. Exercise actual AES-GCM record wrapping and trust decisions. */
final class VoiceWrappingKey {
    private static SecretKey key;
    static SecretKey create() throws Exception {
        KeyGenerator generator = KeyGenerator.getInstance("AES");
        generator.init(256);
        return key = generator.generateKey();
    }
    static SecretKey load() { return key; }
    static void delete() { key = null; }
}

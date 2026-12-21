package com.airsim.phonecontrol;

import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyProperties;
import java.security.KeyStore;
import javax.crypto.KeyGenerator;
import javax.crypto.SecretKey;

/** The wrapper never leaves AndroidKeyStore. Credential-encrypted app storage is
 * available after first unlock. Incoming calls must work with the screen locked. */
final class VoiceWrappingKey {
    private static final String ALIAS = "airsim.voice.v1";
    private static final String PROVIDER = "AndroidKeyStore";

    private static KeyStore store() throws Exception {
        KeyStore store = KeyStore.getInstance(PROVIDER);
        store.load(null);
        return store;
    }

    static SecretKey create() throws Exception {
        KeyGenerator generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, PROVIDER);
        generator.init(new KeyGenParameterSpec.Builder(ALIAS,
                KeyProperties.PURPOSE_ENCRYPT | KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256).setUserAuthenticationRequired(false).build());
        return generator.generateKey();
    }

    static SecretKey load() throws Exception { return (SecretKey) store().getKey(ALIAS, null); }
    static void delete() throws Exception {
        KeyStore store = store();
        if (store.containsAlias(ALIAS)) store.deleteEntry(ALIAS);
    }
}

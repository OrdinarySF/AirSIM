package com.airsim.phonecontrol;

import java.io.*;
import java.nio.file.*;
import java.security.GeneralSecurityException;
import java.util.*;
import javax.crypto.Cipher;
import javax.crypto.SecretKey;
import javax.crypto.spec.GCMParameterSpec;
import static java.nio.charset.StandardCharsets.UTF_8;

/** One independently authenticated file per store. A write never exposes a plaintext temp file. */
final class PrivateVault {
    interface Platform {
        SecretKey key(int version, boolean create) throws Exception;
        void sync(File directory) throws Exception;
    }
    interface Operation<T> { T run() throws Exception; }
    private static final byte[] MAGIC = {'A','S','L',1};
    private static final int CURRENT = 1;
    private final File directory;
    private final String account;
    private final Platform platform;

    PrivateVault(File directory, String account, Platform platform) {
        this.directory = directory;
        this.account = account;
        this.platform = platform;
    }

    <T> T locked(Operation<T> operation) {
        synchronized (PrivateVault.class) {
            try (RandomAccessFile file = new RandomAccessFile(new File(directory, "storage.lock"), "rw");
                 var held = file.getChannel().lock()) {
                return operation.run();
            } catch (Exception failure) {
                // Parser errors can contain the complete original SMS or key.
                throw new IllegalStateException("Protected local storage unavailable");
            }
        }
    }

    private byte[] aad(File file, int version) {
        return ("AirSIM/Android/Local/v1\0" + account + "\0" + file.getName() + "\0" + version).getBytes(UTF_8);
    }

    static boolean sealed(byte[] bytes) {
        return Arrays.equals(MAGIC, Arrays.copyOf(bytes, MAGIC.length));
    }

    byte[] read(File file) throws Exception {
        return open(Files.readAllBytes(file.toPath()), file);
    }

    byte[] open(byte[] data, File file) throws Exception {
        if (data.length < 33 || !sealed(data)) throw new IOException();
        int version = data[4] & 255;
        if (version < 1 || version > CURRENT) throw new IOException();
        Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
        cipher.init(Cipher.DECRYPT_MODE, platform.key(version, false), new GCMParameterSpec(128, data, 5, 12));
        cipher.updateAAD(aad(file, version));
        return cipher.doFinal(data, 17, data.length - 17);
    }

    byte[] seal(File file, byte[] bytes) throws Exception {
        Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
        cipher.init(Cipher.ENCRYPT_MODE, platform.key(CURRENT, false));
        cipher.updateAAD(aad(file, CURRENT));
        if (cipher.getIV().length != 12) throw new GeneralSecurityException();
        return java.nio.ByteBuffer.allocate(33 + bytes.length)
                .put(MAGIC).put((byte) CURRENT).put(cipher.getIV()).put(cipher.doFinal(bytes)).array();
    }

    void replace(File file, byte[] bytes) throws Exception {
        File temp = new File(file.getParentFile(), file.getName() + ".sealed-new");
        try (FileOutputStream output = new FileOutputStream(temp)) {
            Files.setPosixFilePermissions(temp.toPath(), java.nio.file.attribute.PosixFilePermissions.fromString("rw-------"));
            output.write(seal(file, bytes));
            output.getFD().sync();
        }
        // Bind to the final filename and verify the staged bytes before replacing even a legacy file.
        if (!Arrays.equals(bytes, open(Files.readAllBytes(temp.toPath()), file))) throw new IOException();
        Files.move(temp.toPath(), file.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING);
        platform.sync(file.getParentFile());
        if (!Arrays.equals(bytes, read(file))) throw new IOException();
    }

    // A prior install is distinguished by both a Keystore alias and the authenticated marker.
    // The pending file is created before the first key. No managed state can be used until ready.
    void bootstrap(Operation<Void> migrate, Operation<Void> check) throws Exception {
        File ready = new File(directory, "storage.ready");
        File pending = new File(directory, "storage.pending");
        if (Files.notExists(ready.toPath())) {
            if (Files.notExists(pending.toPath())) {
                if (platform.key(CURRENT, false) != null) throw new IOException();
                if (!pending.createNewFile()) throw new IOException();
                platform.sync(directory);
            }
            if (platform.key(CURRENT, false) == null) {
                for (File candidate : Objects.requireNonNull(directory.listFiles())) {
                    if (candidate.getName().endsWith(".local")) throw new IOException();
                }
                platform.key(CURRENT, true);
            }
            migrate.run();
            replace(ready, MAGIC);
        }
        if (!Arrays.equals(read(ready), MAGIC)) throw new IOException();
        Files.deleteIfExists(pending.toPath());
        check.run();
    }
}

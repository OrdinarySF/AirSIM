package com.airsim.phonecontrol;

import java.io.File;
import java.nio.file.Files;

/** Instrumentable JVM fixture only. The existing tests edit journal fields to simulate clock skew. */
final class JournalStorage {
    static byte[] read(File file) throws Exception {
        if (!file.exists()) return "{\"clock\":0,\"entries\":{}}".getBytes(java.nio.charset.StandardCharsets.UTF_8);
        return Files.readAllBytes(file.toPath());
    }
    static void write(File file, byte[] data) throws Exception { Files.write(file.toPath(), data); }
}

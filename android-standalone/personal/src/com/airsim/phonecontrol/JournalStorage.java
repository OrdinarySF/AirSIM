package com.airsim.phonecontrol;

import java.io.File;

/** sms-out.lock surrounds the entire reservation, modem handoff and final receipt. */
final class JournalStorage {
    static byte[] read(File file) throws Exception {
        return HostPreferences.vault().read(file);
    }
    static void write(File file, byte[] data) throws Exception {
        HostPreferences.vault().replace(file, data);
    }
}

package com.airsim.phonecontrol;

import android.content.Context;
import android.os.ParcelFileDescriptor;
import java.io.*;
import java.nio.file.Files;

final class HostMMS {
    static void write(File file, byte[] data) throws IOException { Files.write(file.toPath(), data); }
    static byte[] read(File file) throws IOException { return LocalMMS.bytes(new FileInputStream(file)); }
    static long size(File file) { return file.length(); }
    static ParcelFileDescriptor open(Context c, File file, String mode) throws FileNotFoundException {
        return ParcelFileDescriptor.open(file, ParcelFileDescriptor.parseMode(mode));
    }
}

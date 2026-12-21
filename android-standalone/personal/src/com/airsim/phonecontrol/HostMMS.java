package com.airsim.phonecontrol;

import android.content.Context;
import android.os.*;
import android.os.storage.StorageManager;
import android.system.*;
import java.io.*;
import java.util.Arrays;

/** Give the carrier a seekable descriptor without a second plaintext PDU on disk. */
final class HostMMS {
    private static final HandlerThread thread = new HandlerThread("MMS-storage");
    static { thread.start(); }
    static void write(File file, byte[] data) {
        var vault = HostPreferences.vault();
        vault.locked(() -> { vault.replace(file, data); return null; });
    }
    static byte[] read(File file) {
        var vault = HostPreferences.vault();
        return vault.locked(() -> vault.read(file));
    }
    static long size(File file) { return read(file).length; }

    static ParcelFileDescriptor open(Context context, File file, String mode) throws FileNotFoundException {
        try {
            byte[] original = read(file);
            if (mode.equals("w")) write(file, new byte[0]);
            var callback = new ProxyFileDescriptorCallback() {
                private byte[] bytes = mode.equals("w") ? new byte[0] : original;
                public long onGetSize() { return bytes.length; }
                public int onRead(long at, int length, byte[] target) {
                    if (at < 0 || at >= bytes.length) return 0;
                    int count = Math.min(length, bytes.length - (int) at);
                    System.arraycopy(bytes, (int) at, target, 0, count);
                    return count;
                }
                public int onWrite(long at, int length, byte[] source) throws ErrnoException {
                    if (at < 0 || at > LocalMMS.LIMIT - length) throw new ErrnoException("write", OsConstants.EFBIG);
                    byte[] next = Arrays.copyOf(bytes, Math.max(bytes.length, (int) at + length));
                    System.arraycopy(source, 0, next, (int) at, length);
                    try { write(file, next); }
                    catch (RuntimeException error) { throw new ErrnoException("write", OsConstants.EIO); }
                    bytes = next;
                    return length;
                }
                public void onRelease() { Arrays.fill(bytes, (byte) 0); }
            };
            int flags = mode.equals("r") ? ParcelFileDescriptor.MODE_READ_ONLY :
                    mode.equals("w") ? ParcelFileDescriptor.MODE_WRITE_ONLY : ParcelFileDescriptor.MODE_READ_WRITE;
            return context.getSystemService(StorageManager.class).openProxyFileDescriptor(
                    flags, callback, new Handler(thread.getLooper()));
        } catch (Exception error) { throw new FileNotFoundException("MMS unavailable"); }
    }
}

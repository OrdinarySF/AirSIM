package com.airsim.bridge;

import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.SocketTimeoutException;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.security.GeneralSecurityException;
import java.util.Arrays;
import javax.crypto.Cipher;
import javax.crypto.Mac;
import javax.crypto.spec.GCMParameterSpec;
import javax.crypto.spec.SecretKeySpec;

/** One writer and one reader per connection. Separate keys, implicit ordered counters.
 * Any framing/tag error terminates the stream. No scanning for the next record. */
public final class SealedRecords {
    private static final int MAX = 16384;
    private final Direction outbound;
    private final Direction inbound;

    public SealedRecords(byte[] prk, byte[] context, boolean server) throws IOException {
        Direction up = new Direction(expand(prk, context, "up"));
        Direction down = new Direction(expand(prk, context, "down"));
        outbound = server ? down : up;
        inbound = server ? up : down;
    }

    public static byte[] mac(byte[] key, byte[]... parts) throws IOException {
        try {
            Mac mac = Mac.getInstance("HmacSHA256");
            mac.init(new SecretKeySpec(key, "HmacSHA256"));
            for (byte[] part : parts) mac.update(part);
            return mac.doFinal();
        } catch (GeneralSecurityException failure) { throw new IOException(failure); }
    }

    /** RFC 5869 Expand for exactly 32 bytes, after Extract with HMAC-SHA256. */
    public static byte[] expand(byte[] prk, byte[] context, String label) throws IOException {
        return mac(prk, context, label.getBytes(StandardCharsets.US_ASCII), new byte[]{1});
    }

    private static final class Direction {
        private final SecretKeySpec key;
        private int next;
        Direction(byte[] secret) {
            key = new SecretKeySpec(secret, "AES");
            Arrays.fill(secret, (byte) 0);
        }
        byte[] process(int mode, byte[] input, int offset, int count, int size) throws IOException {
            if (next < 0 || size <= 0) throw new IOException("invalid record");
            byte[] nonce = ByteBuffer.allocate(12).putLong(0).putInt(next++).array();
            try {
                Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
                cipher.init(mode, key, new GCMParameterSpec(128, nonce));
                cipher.updateAAD(ByteBuffer.allocate(4).putInt(size).array());
                return cipher.doFinal(input, offset, count);
            } catch (GeneralSecurityException failure) {
                next = -1;
                throw new IOException("record rejected");
            }
        }
    }

    public byte[] seal(byte[] value) throws IOException {
        return outbound.process(Cipher.ENCRYPT_MODE, value, 0, value.length, value.length);
    }
    public byte[] open(byte[] value) throws IOException {
        return inbound.process(Cipher.DECRYPT_MODE, value, 0, value.length, value.length - 16);
    }

    public OutputStream output(OutputStream network) {
        return new OutputStream() {
            @Override public void write(int b) throws IOException { write(new byte[]{(byte)b}); }
            @Override public void write(byte[] value, int start, int length) throws IOException {
                while (length > 0) {
                    int n = Math.min(MAX, length);
                    byte[] body = outbound.process(Cipher.ENCRYPT_MODE, value, start, n, n);
                    network.write(ByteBuffer.allocate(2 + body.length).putShort((short)n).put(body).array());
                    start += n;
                    length -= n;
                }
            }
            @Override public void flush() throws IOException { network.flush(); }
        };
    }

    public InputStream input(InputStream network) {
        return new InputStream() {
            private byte[] block = new byte[0];
            private int position;
            @Override public int read() throws IOException {
                byte[] b = new byte[1];
                return read(b, 0, 1) < 0 ? -1 : b[0] & 255;
            }
            @Override public int read(byte[] dst, int offset, int length) throws IOException {
                if (length == 0) return 0;
                if (position == block.length) {
                    int high = network.read();
                    if (high < 0) return -1;
                    try {
                        int low = network.read();
                        int n = high * 256 + low;
                        if (low < 0 || n <= 0 || n > MAX) throw new IOException("bad record length");
                        byte[] body = new byte[n + 16];
                        new java.io.DataInputStream(network).readFully(body);
                        block = open(body);
                        position = 0;
                    } catch (SocketTimeoutException truncated) {
                        // The audio pump may retry idle reads, never a partially consumed record.
                        throw new IOException("truncated record", truncated);
                    }
                }
                int n = Math.min(length, block.length - position);
                System.arraycopy(block, position, dst, offset, n);
                position += n;
                return n;
            }
        };
    }
}

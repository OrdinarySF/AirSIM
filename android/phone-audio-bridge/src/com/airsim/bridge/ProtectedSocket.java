package com.airsim.bridge;

import java.io.DataInputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.InetAddress;
import java.net.Socket;
import java.net.SocketException;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.SecureRandom;
import java.util.Arrays;

/** Connected stream adapter. Callers retain ownership of the underlying socket. */
public final class ProtectedSocket extends Socket {
    private final Socket raw;
    private final InputStream input;
    private final OutputStream output;

    public ProtectedSocket(Socket socket, SealedRecords session) throws IOException {
        raw = socket;
        input = session.input(socket.getInputStream());
        output = session.output(socket.getOutputStream());
    }

    /** Local IPC only. Authentication key comes from a UID-checked Binder call or a private
     * process lease. Authenticate the listener before sending any command or PCM. */
    public static Socket local(Socket socket, byte[] key, String purpose, boolean server) throws IOException {
        if (key.length < 32 || !socket.getInetAddress().isLoopbackAddress()) throw new IOException("IPC denied");
        byte[] label = ("AirSIM/ipc/1/" + purpose).getBytes(StandardCharsets.US_ASCII);
        byte[] client = new byte[32], host = new byte[32], proof = new byte[32];
        DataInputStream input = new DataInputStream(socket.getInputStream());
        OutputStream output = socket.getOutputStream();
        new SecureRandom().nextBytes(server ? host : client);
        if (server) {
            input.readFully(client);
        } else {
            output.write(client);
            input.readFully(host);
        }
        byte[] context = ByteBuffer.allocate(label.length + 64).put(label).put(client).put(host).array();
        byte[] prk = SealedRecords.mac(context, key);
        try {
            byte[] ack = SealedRecords.expand(prk, context, "server");
            if (server) {
                output.write(ByteBuffer.allocate(64).put(host).put(ack).array());
            } else {
                input.readFully(proof);
                if (!MessageDigest.isEqual(ack, proof)) throw new IOException("IPC listener rejected");
            }
            // First authenticated record is mandatory before dispatch.
            return new ProtectedSocket(socket, new SealedRecords(prk, context, server));
        } finally { Arrays.fill(prk, (byte)0); }
    }

    @Override public InputStream getInputStream() { return input; }
    @Override public OutputStream getOutputStream() { return output; }
    @Override public InetAddress getLocalAddress() { return raw.getLocalAddress(); }
    @Override public InetAddress getInetAddress() { return raw.getInetAddress(); }
    @Override public int getPort() { return raw.getPort(); }
    @Override public int getLocalPort() { return raw.getLocalPort(); }
    @Override public void setSoTimeout(int ms) throws SocketException { raw.setSoTimeout(ms); }
    @Override public void setTcpNoDelay(boolean value) throws SocketException { raw.setTcpNoDelay(value); }
    @Override public boolean isClosed() { return raw.isClosed(); }
    @Override public void close() throws IOException { raw.close(); }
}

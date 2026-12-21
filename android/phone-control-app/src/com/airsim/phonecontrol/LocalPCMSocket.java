package com.airsim.phonecontrol;

import com.airsim.bridge.ProtectedSocket;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.InetAddress;
import java.net.Socket;
import java.net.SocketAddress;
import java.net.SocketException;
import java.util.Arrays;
import java.util.Base64;

/** The app receives only a port-specific key from the private supervisor.
 * Closing during connect or authentication must cancel the underlying socket. */
final class LocalPCMSocket extends Socket {
    interface Issuer { String key(int port) throws Exception; }
    private static volatile Issuer issuer;
    private final Socket raw = new Socket();
    private Socket channel;
    static void install(Issuer value) { issuer = value; }
    static Socket create() { return HostProfile.PERSONAL ? new LocalPCMSocket() : new Socket(); }

    @Override public void connect(SocketAddress address, int timeout) throws IOException {
        raw.connect(address, timeout);
        if (!getInetAddress().isLoopbackAddress()) throw new IOException("invalid PCM host");
        raw.setSoTimeout(timeout);
        raw.setTcpNoDelay(true);
        try {
            byte[] key = Base64.getDecoder().decode(issuer.key(raw.getLocalPort()));
            try { channel = ProtectedSocket.local(raw, key, "audio", false); }
            finally { Arrays.fill(key, (byte)0); }
        } catch (Exception failed) {
            raw.close();
            throw new IOException("audio bridge authentication failed");
        }
    }
    @Override public InputStream getInputStream() throws IOException { return channel.getInputStream(); }
    @Override public OutputStream getOutputStream() throws IOException { return channel.getOutputStream(); }
    @Override public InetAddress getInetAddress() { return raw.getInetAddress(); }
    @Override public int getPort() { return raw.getPort(); }
    @Override public int getLocalPort() { return raw.getLocalPort(); }
    @Override public void setSoTimeout(int ms) throws SocketException { raw.setSoTimeout(ms); }
    @Override public void setTcpNoDelay(boolean value) throws SocketException { raw.setTcpNoDelay(value); }
    @Override public boolean isClosed() { return raw.isClosed(); }
    @Override public void close() throws IOException { raw.close(); }
}

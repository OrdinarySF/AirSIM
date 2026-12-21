package com.airsim.phonecontrol;

import android.content.Context;
import com.airsim.bridge.HandsfreePermit;
import com.airsim.bridge.ProtectedSocket;
import java.io.*;
import java.net.*;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.Base64;
import java.util.Set;
import java.util.concurrent.atomic.AtomicInteger;
import org.json.JSONArray;
import org.json.JSONObject;

/** Actual Personal HTTP gateway and PCM relay. No Android runtime, account, call, or SMS API. */
public class Gateway {
    static final byte[] root = new byte[32]; // deterministic JVM pairing-store fixture
    static final AtomicInteger dispatch = new AtomicInteger();
    static final String marker = "secret-response";
    static final HandsfreePermit permits = new HandsfreePermit(new java.security.SecureRandom().generateSeed(32));
    static final Context app = new Context();
    static final String instance = "secret-instance";

    static void audio(ServerSocket shell) {
        while (!shell.isClosed()) {
            try (Socket raw = shell.accept()) {
                raw.setSoTimeout(3000);
                raw.setTcpNoDelay(true);
                Socket peer = ProtectedSocket.local(raw, permits.audioKey(raw.getPort()), "audio", true);
                String hello = new String(peer.getInputStream().readNBytes(11), StandardCharsets.US_ASCII);
                if (!hello.equals("AIRSIMPCM1\n") && !hello.equals("AIRSIMRX01\n")) throw new AssertionError();
                peer.getOutputStream().write("AIRSIMREADY".getBytes(StandardCharsets.US_ASCII));
                if (hello.equals("AIRSIMRX01\n")) {
                    peer.getOutputStream().write("secret-early".getBytes(StandardCharsets.US_ASCII));
                    if (peer.getInputStream().read() != -1) throw new AssertionError("unexpected early uplink");
                } else {
                    byte[] chunk = new byte[320];
                    int n;
                    while ((n = peer.getInputStream().read(chunk)) > 0) peer.getOutputStream().write(chunk, 0, n);
                }
            } catch (Exception disconnected) { /* peer closed or failed authentication */ }
        }
    }

    private static void checkIPC(Inet4Address local, String purpose, boolean wrongKey) throws Exception {
        byte[] key = new java.security.SecureRandom().generateSeed(32);
        try (ServerSocket listener = new ServerSocket(0, 2, local);
             Socket client = new Socket(local, listener.getLocalPort());
             Socket accepted = listener.accept()) {
            client.setSoTimeout(3000);
            accepted.setSoTimeout(3000);
            var ready = java.util.concurrent.CompletableFuture.supplyAsync(() -> {
                try { return ProtectedSocket.local(accepted, key, purpose, true); }
                catch (IOException e) { throw new java.io.UncheckedIOException(e); }
            });
            if (wrongKey) {
                try {
                    ProtectedSocket.local(client, new byte[32], purpose, false);
                    throw new AssertionError("false IPC listener");
                } catch (IOException expected) { ready.get(); }
                return;
            }
            Socket sender = ProtectedSocket.local(client, key, purpose, false);
            Socket receiver = ready.get();
            byte[] clear = marker.getBytes(StandardCharsets.UTF_8);
            sender.getOutputStream().write(clear);
            if (!Arrays.equals(clear, receiver.getInputStream().readNBytes(clear.length))) throw new AssertionError();
            receiver.getOutputStream().write(clear);
            if (!Arrays.equals(clear, sender.getInputStream().readNBytes(clear.length))) throw new AssertionError();
            client.getOutputStream().write("AIRSIMPCM1\n".getBytes(StandardCharsets.US_ASCII));
            try {
                receiver.getInputStream().read();
                throw new AssertionError("raw IPC payload accepted");
            } catch (IOException expected) { /* invalid frame */ }
        }
    }

    public static void main(String[] args) throws Exception {
        if (!HostProfile.PERSONAL) throw new AssertionError("wrong source set");
        // Real credential migration with an isolated, in-memory Android preferences fixture.
        app.getSharedPreferences("vowlan_pairing", 0).edit()
                .putString("secret_v1", PairingCrypto.base64URL(root)).commit();
        String owner = VoWLANPairingStore.records(app).get(0).id();
        if (!Arrays.equals(root, VoWLANPairingStore.load(app))) throw new AssertionError("migration");
        byte[] other = root.clone();
        other[1] = 4;
        VoWLANPairingStore.saveEncoded(app, PairingCrypto.base64URL(other), "other-client");
        String revoked = VoWLANPairingStore.records(app).get(0).id();
        other[1] = 5;
        VoWLANPairingStore.saveEncoded(app, PairingCrypto.base64URL(other), "other-client");
        if (!VoWLANPairingStore.isPaired(app, owner) || VoWLANPairingStore.isPaired(app, revoked))
            throw new AssertionError("rotation changed another identity");
        Inet4Address local = (Inet4Address)InetAddress.getByName("127.0.0.1");
        for (String purpose : new String[]{"root", "audio"}) {
            checkIPC(local, purpose, true);
            checkIPC(local, purpose, false);
        }
        AgentClient.transport = (method, path, body) -> {
            if (path.equals("/api/sms/send")) dispatch.incrementAndGet();
            if (path.equals("/api/push/mode")) {
                JSONObject saved = new JSONObject(body).put("cloud_enabled", true);
                return new AgentClient.ForwardResponse(200, StandaloneAgentGateway.modeAcknowledgement(saved));
            }
            if (path.startsWith("/api/events?")) Thread.sleep(60);
            String result = marker + "|" + method + "|" + path + "|" + body;
            return new AgentClient.ForwardResponse(path.contains("fail") ? 409 : 200, result);
        };
        LocalPCMSocket.install(port -> Base64.getEncoder().encodeToString(permits.audioKey(port)));
        try (ServerSocket shell = new ServerSocket(0, 4, local);
             VoWLANControlGateway control = new VoWLANControlGateway(app);
             VoWLANPCMRelay pcm = new VoWLANPCMRelay(app)) {
            Thread bridge = new Thread(() -> audio(shell));
            bridge.setDaemon(true);
            bridge.start();
            int controlPort = control.start(local, 0);
            int pcmPort = pcm.start(local, 0, new InetSocketAddress(local, 7580));
            // Redirect before disclosing any ports. No connection ever goes to a real bridge.
            var field = VoWLANPCMRelay.class.getDeclaredField("shellPCM");
            field.setAccessible(true);
            field.set(pcm, new InetSocketAddress(local, shell.getLocalPort()));
            System.out.println(controlPort + " " + pcmPort);
            PairingSession registration = PairingSession.personal(System.currentTimeMillis());
            BufferedReader input = new BufferedReader(new InputStreamReader(System.in));
            for (String line; (line = input.readLine()) != null;) {
                String[] parts = line.split(" ");
                switch (parts[0]) {
                    case "pair" -> System.out.println(String.join(" ", registration.code(), registration.id(),
                            PairingCrypto.base64URL(registration.publicKey()), "" + registration.expiresAtMillis(), registration.proof()));
                    case "claim" -> {
                        try {
                            byte[] clear = registration.claim(PairingCrypto.decodeBase64URL(parts[1]),
                                    PairingCrypto.decodeBase64URL(parts[2]), System.currentTimeMillis());
                            if (!"secret-registration".equals(new String(clear, StandardCharsets.US_ASCII))) throw new AssertionError();
                            System.out.println(PairingCrypto.base64URL(registration.receipt(marker.getBytes(StandardCharsets.US_ASCII))));
                        } catch (java.security.GeneralSecurityException invalid) { System.out.println("denied"); }
                    }
                    case "discovery" -> System.out.println(LanDiscovery.announce(root, new VoWLANGatewaySet.Announcement(
                            new VoWLANGatewaySet.Endpoint(parts[1], controlPort, pcmPort), null,
                            new VoWLANGatewaySet.Endpoint("100.64.5.6", 20001, 20002))));
                    case "early" -> {
                        CallRepository.early = true;
                        AndroidEarlyMedia.LEASES.register(owner, "secret-agent", "secret-call", instance);
                        System.out.println(PairingCrypto.base64URL(AndroidEarlyMedia.LEASES.grant(
                                owner, "secret-call", System.currentTimeMillis()/1000).binding().getBytes(StandardCharsets.UTF_8)));
                    }
                    case "active" -> { CallRepository.early = false; System.out.println("ok"); }
                    case "idle" -> {
                        for (int i = 0; i < 200 && pcm.hasActiveSession(); ++i) Thread.sleep(10);
                        System.out.println(!pcm.hasActiveSession());
                    }
                    case "grant" -> {
                        var grant = new WatchMediaGrant(owner, "secret-agent", "secret-call",
                                java.util.UUID.randomUUID().toString(), 2, instance, System.currentTimeMillis()/1000);
                        WatchMediaSessions.register(grant, () -> true);
                        System.out.println(grant.encoded);
                    }
                    case "revoked" -> { VoWLANPairingStore.clear(app); System.out.println("ok"); }
                    case "count" -> System.out.println(dispatch.get());
                    default -> throw new AssertionError();
                }
            }
        }
    }
}

final class AndroidAgentIdentity {
    static String agentID(Context c) { return "secret-agent"; }
    static String deviceName() { return "secret-host"; }
    static String phoneNumber(Context c) { return "secret-number"; }
}
final class AndroidBatteryStatus {
    static JSONObject snapshot(Context c) { return new JSONObject().put("battery", "secret-battery"); }
}
final class SimSlotJson {
    static JSONArray slots(Context c) { return new JSONArray().put("secret-slot"); }
}
final class CallRepository {
    static boolean early;
    static final EarlyMediaLeases EARLY_MEDIA = new EarlyMediaLeases(() -> System.nanoTime()/1000000, id -> early);
    static Set<String> callIDs() { return Set.of(Gateway.instance); }
    static int state(String id) { return early ? 1 : 4; }
    static boolean permitsPCM(String id) { return !early && Gateway.instance.equals(id); }
}
final class RemoteCallHangupGuard {
    static void ownerBound(String id) {}
    static void ownerLost(String id) {}
    static void ownerLost(String id, long seconds) {}
}

package com.airsim.phonecontrol;

import android.app.Activity;
import android.app.Instrumentation;
import android.content.Context;
import android.content.Intent;
import android.os.Build;
import android.os.Bundle;
import com.airsim.bridge.SealedRecords;
import java.nio.ByteBuffer;
import java.io.DataInputStream;
import java.io.InputStream;
import java.io.BufferedReader;
import java.io.InputStreamReader;
import java.net.Inet4Address;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.security.KeyStore;
import java.security.cert.CertificateFactory;
import java.util.Arrays;
import java.util.Base64;
import java.util.List;
import java.util.UUID;
import javax.net.ssl.*;
import org.json.JSONObject;

/** Separate same-signer instrumentation, used only inside a disposable emulator. */
public final class UpgradeTest extends Instrumentation {
    static final String ORIGIN = "https://127.0.0.1:45763";
    static final String ID = "synthetic-upgrade-fixture";
    private static final String LEGACY_ID = "00000000-0000-4000-8000-000000000004";
    private String step;
    private Context app;
    private int checks;

    @Override public void onCreate(Bundle args) {
        super.onCreate(args);
        step = args.getString("step", "");
        if (("cloud".equals(step) || "missing".equals(step)) && Build.HARDWARE.equals("ranchu")) {
            try { installTestTrust(); } catch (Exception error) { throw new IllegalStateException(error); }
        }
        start();
    }

    private void check(boolean success, String name) {
        if (!success) throw new AssertionError(name);
        checks++;
    }

    @Override public void onStart() {
        Bundle result = new Bundle();
        try {
            check("ranchu".equals(Build.HARDWARE), "emulator only");
            app = getTargetContext();
            waitForIdleSync();
            long version = app.getPackageManager().getPackageInfo(app.getPackageName(), 0).getLongVersionCode();
            var store = new StandaloneAgentStore(app);
            if ("seed".equals(step)) {
                check((version >= 157 && version <= 160) && !store.configured() && !VoWLANPairingStore.configured(app),
                        "requires an empty build 157–160 emulator");
                seed(store);
                if (version == 160) HostSMS.journal(app).once(LEGACY_ID,"old-unknown",System.currentTimeMillis()/1000,
                        SMSJournal.Outcome::unknown);
            } else {
                check(version == 161 && ID.equals(store.registration().optString("device_id"))
                        && ORIGIN.equals(store.registration().optString("relay_url")), "fixture registration");
                switch (step) {
                    case "upgrade" -> upgrade(store);
                    case "from160" -> {
                        upgrade(store);
                        verifyQueue(false);
                    }
                    case "restart" -> verifyQueue(true);
                    case "cloud" -> relay(store);
                    case "revoke" -> revoke();
                    case "pair" -> pair(store);
                    case "missing" -> missingKey();
                    case "sample" -> Sample.draw(this, app);
                    default -> throw new AssertionError("unknown step");
                }
            }
            result.putString("result", step + " passed (" + checks + ")");
            finish(Activity.RESULT_OK, result);
        } catch (Throwable error) {
            var frame = error.getStackTrace();
            result.putString("result", step + " failed after " + checks + " " + error.getClass().getSimpleName()
                    + " " + (error instanceof AssertionError ? error.getMessage() : "")
                    + " " + (frame.length == 0 ? "" : frame[0].toString()));
            finish(Activity.RESULT_CANCELED, result);
        }
    }

    private byte[] sample(int value) {
        byte[] key = new byte[32];
        Arrays.fill(key, (byte)value);
        return key;
    }

    private void seed(StandaloneAgentStore store) throws Exception {
        String agent = AndroidAgentIdentity.agentID(app);
        var registration = new JSONObject().put("device_id", ID)
                .put("device_secret", "synthetic-upgrade-credential").put("bundle_id", "test.invalid")
                .put("environment", "sandbox").put("relay_url", ORIGIN)
                .put("alert_token", "aa".repeat(32)).put("voip_token", "bb".repeat(32))
                .put("cloud_enabled", true).put("android_agent_id", agent);
        store.saveRegistration(registration.toString());
        E2EKeyStore.save(app, ID, ORIGIN, sample(1));
        VoWLANPairingStore.saveEncoded(app, Base64.getUrlEncoder().withoutPadding().encodeToString(sample(2)));
        VoiceKeyStore.stage(app, ID, agent, sample(3));
        VoiceKeyStore.trust(app, VoiceKeyStore.state(app).fingerprint());
        AppConfig.setMode(app, AppConfig.MODE_LOCAL_AND_PUSH);
        NetworkSettings.setPorts(app, 17592, 17593, 17594);
        NetworkSettings.setRangesText(app, "10.20.0.0/16");
        DefaultCallAccount.select(app, new DefaultCallAccount.Account("removed-test-sim", "SIM 2", "", null));
        new StandaloneSMSStore(app).add(new JSONObject().put("delivery_id", "synthetic-delivery")
                .put("sender", "fixture").put("content", "fixture").put("sim_slot", "SIM 2"), true);
        check(VoiceKeyStore.state(app).trusted(), "old key trusted");
        check(app.getSharedPreferences("upgrade_test", 0).edit().putString("agent", agent).commit(), "sync");
        Thread.sleep(800);
    }

    private void upgrade(StandaloneAgentStore store) throws Exception {
        String agent = AndroidAgentIdentity.agentID(app);
        check(agent.equals(app.getSharedPreferences("upgrade_test", 0).getString("agent", ""))
                && agent.equals(store.registration().getString("android_agent_id")), "agent identity");
        check(VoiceKeyStore.state(app).trusted(), "ASV1 trust");
        check(Arrays.equals(sample(1), StandaloneAgentStore.currentE2EKey(app)), "SMS key");
        check(AppConfig.MODE_LOCAL_AND_PUSH.equals(AppConfig.mode(app)), "mode");
        check(NetworkSettings.controlPort(app) == 17592 && NetworkSettings.pcmPort(app) == 17593
                && NetworkSettings.pairingPort(app) == 17594 && NetworkSettings.rangesText(app).equals("10.20.0.0/16"), "network");
        check("removed-test-sim".equals(DefaultCallAccount.selectedKey(app)), "selection");
        check(new StandaloneSMSStore(app).pendingCount() == 1, "synthetic queue");
        check(VoWLANPairingStore.configured(app), "LAN pairing");
        try (var gateway = new VoWLANControlGateway(app)) {
            int port = gateway.start((Inet4Address)Inet4Address.getByName("127.0.0.1"), 0);
            String nonce = UUID.randomUUID().toString();
            check(request(port, nonce, sample(9)) == 401, "bad HMAC");
            check(request(port, nonce, sample(2)) == 200, "restored LAN authentication");
            check(request(port, nonce, sample(2)) == 401, "replay");
        }
        var command = new JSONObject().put("type", "send_sms").put("command_id", UUID.randomUUID().toString());
        var denied = StandaloneAgentGateway.get(app).executeCloudCommand(command);
        check("plaintext_sms_disabled".equals(denied.optString("error")), "cloud refusal");
        check(!StandaloneAgentService.link().heartbeat(), "no fake heartbeat");
        String request = UUID.randomUUID().toString();
        long now = System.currentTimeMillis() / 1000;
        var outcome = HostSMS.journal(app).once(request, "fixture-only", now, SMSJournal.Outcome::unknown);
        check(outcome.code().equals("unknown"), "durable claim");
        var replay = HostSMS.journal(app).once(request, "fixture-only", now, () -> {
            throw new AssertionError("repeated handoff");
        });
        check(replay.equals(outcome), "persistent result");
        var status = new JSONObject().put("agent_id", agent).put("sim_slots", new org.json.JSONArray())
                .put("phone_number", "fixture");
        HostProfile.smsRoster(app, store.registration(), status);
        check(status.has("sms_out_v1") && status.getString("phone_number").isEmpty(), "sealed SIM capability");
    }

    private void verifyQueue(boolean restart) throws Exception {
        String target = PrivateCloud.queueTarget(app);
        check(!target.isEmpty(), "verified pairing");
        var sms = new StandaloneSMSStore(app);
        check(sms.cloudPending(target).length() == (restart ? 1 : 0), "never reassign unbound rows");
        if (!restart) {
            sms.ingest(new JSONObject().put("delivery_id","fresh-bound")
                    .put("content","SYNTHETIC-BOUND-ROW").put("sender","fixture"),true,
                    System.currentTimeMillis(),target);
        }
        check(sms.localMessages().length() == 2, "legacy and active history");
        check(sms.cloudPending(target).length() == 1 &&
                sms.cloudPending(target).getJSONObject(0).getString("delivery_id").equals("fresh-bound"),"bound target");
        check(sms.cloudPending("different").length() == 0,"wrong target");
        check(HostSMS.journal(app).once(LEGACY_ID,"old-unknown",System.currentTimeMillis()/1000,()->{
            throw new AssertionError("legacy pending SMS dispatched again");
        }).code().equals("unknown"),"legacy result retained");
        JSONObject control = new JSONObject().put("type","dtmf").put("call",new JSONObject()
                .put("call_uuid","synthetic-call-uuid")).put("sequence",1);
        check(VoiceKeyStore.reserveControl(app,"synthetic-dtmf",control) != restart, "persisted replay state");
        if (restart) {
            E2EKeyStore.save(app,ID,ORIGIN,sample(8));
            check(sms.cloudPending(PrivateCloud.queueTarget(app)).length()==0, "changed inbox cannot inherit");
            E2EKeyStore.save(app,ID,ORIGIN,sample(1));
        }
    }

    private int request(int port, String nonce, byte[] key) throws Exception {
        long now = System.currentTimeMillis()/1000;
        var canonical = VoWLANAuth.canonicalRequest("GET", "/v1/health", new byte[0], now, nonce);
        String headers = "GET /v1/health HTTP/1.1\r\nHost: localhost\r\nX-AirSIM-VoWLAN-Version: 1"
                + "\r\nX-AirSIM-VoWLAN-Timestamp: " + now + "\r\nX-AirSIM-VoWLAN-Nonce: " + nonce
                + "\r\nX-AirSIM-VoWLAN-Signature: " + VoWLANAuth.sign(key, canonical) + "\r\n\r\n";
        byte[] root = sample(2);
        var ephemeral = PairingCrypto.generateKeyMaterial();
        byte[] client = ephemeral.publicRaw;
        byte[] label = "AirSIM/lan/1/control/".getBytes(StandardCharsets.US_ASCII);
        byte[] hello = ByteBuffer.allocate(64).put(client).put(SealedRecords.mac(root, label, client)).array();
        byte[] reply = post(port, hello);
        byte[] server = Arrays.copyOf(reply, 32);
        byte[] context = ByteBuffer.allocate(label.length + 64).put(label).put(client).put(server).array();
        byte[] prk = SealedRecords.mac(root, PairingCrypto.sharedSecret(ephemeral.privateRaw, server));
        check(reply.length == 64 && Arrays.equals(Arrays.copyOfRange(reply, 32, 64),
                SealedRecords.expand(prk, context, "server")), "LAN listener authenticated");
        var records = new SealedRecords(prk, context, false);
        byte[] wire = records.seal(headers.getBytes(StandardCharsets.US_ASCII));
        byte[] response = post(port, ByteBuffer.allocate(32 + wire.length).put(server).put(wire).array());
        return ByteBuffer.wrap(records.open(response)).getInt();
    }

    private byte[] post(int port, byte[] payload) throws Exception {
        try (Socket client = new Socket("127.0.0.1", port)) {
            client.setSoTimeout(5000);
            String headers = "POST /lan/v1 HTTP/1.1\r\nHost: localhost\r\nContent-Length: " + payload.length + "\r\n\r\n";
            client.getOutputStream().write(headers.getBytes(StandardCharsets.US_ASCII));
            client.getOutputStream().write(payload);
            var input = new DataInputStream(client.getInputStream());
            check(input.readLine().startsWith("HTTP/1.1 200"), "encrypted LAN response");
            int size = 0;
            for (String line; !(line = input.readLine()).isEmpty();) {
                if (line.startsWith("Content-Length: ")) size = Integer.parseInt(line.substring(16));
            }
            check(size > 0 && size < 65536, "LAN response length");
            byte[] body = new byte[size];
            input.readFully(body);
            return body;
        }
    }

    private void installTestTrust() throws Exception {
        // Trust exactly this temporary server in the fixture process. Production TLS is untouched.
        KeyStore roots = KeyStore.getInstance(KeyStore.getDefaultType());
        roots.load(null);
        try (InputStream cert = getContext().getAssets().open("loopback.crt")) {
            roots.setCertificateEntry("loopback", CertificateFactory.getInstance("X.509").generateCertificate(cert));
        }
        var trust = TrustManagerFactory.getInstance(TrustManagerFactory.getDefaultAlgorithm());
        trust.init(roots);
        var tls = SSLContext.getInstance("TLS");
        tls.init(null, trust.getTrustManagers(), null);
        SSLContext.setDefault(tls);
        HttpsURLConnection.setDefaultSSLSocketFactory(tls.getSocketFactory());
    }

    private void relay(StandaloneAgentStore store) throws Exception {
        waitForIdleSync();
        if (!store.cloudEnabled()) store.setCloudEnabled(true);
        Thread.sleep(1200);
        StandaloneAgentService.sendManualHeartbeat();
        check(StandaloneAgentService.link().heartbeat(), "live heartbeat");
        for (int i = 0; i < 60 && !StandaloneAgentService.link().commands(); i++) Thread.sleep(500);
        check(StandaloneAgentService.link().commands(), "WSS or HTTP poll");
        String target = PrivateCloud.queueTarget(app);
        check(!target.isEmpty(),"target required");
        var messages = new StandaloneSMSStore(app);
        messages.ingest(new JSONObject().put("delivery_id",UUID.randomUUID().toString())
                .put("sender","fixture").put("content","SYNTHETIC-BOUND-ROW"),true,
                System.currentTimeMillis(),target);
        for (int i = 0; i < 40 && messages.cloudPending(target).length() > 0; i++) Thread.sleep(500);
        check(messages.cloudPending(target).length() == 0, "encrypted upload");
        check(messages.cloudPending().length()==1, "unbound legacy retained locally");
        check(StandaloneAgentService.link().smsPush() == SMSPushStatus.ACCEPTED
                || StandaloneAgentService.link().smsPush() == SMSPushStatus.RECOVERED, "SMS receipt");
        Thread.sleep(8500);
        store.setCloudEnabled(false);
        check(!StandaloneAgentService.link().commands() && !StandaloneAgentService.link().heartbeat(), "epoch revoked");
        check(StandaloneAgentService.link().smsPush() == SMSPushStatus.UNKNOWN, "SMS receipt revoked");
        store.setCloudEnabled(true);
        check(store.cloudEnabled(), "cloud preference retained");
        StandaloneAgentService.sendManualHeartbeat();
        check(StandaloneAgentService.link().heartbeat(), "fresh heartbeat");
        check(StandaloneAgentService.link().smsPush() == SMSPushStatus.UNKNOWN, "heartbeat is not an SMS receipt");
        for (int i = 0; i < 40 && !StandaloneAgentService.link().commands(); i++) Thread.sleep(500);
        check(StandaloneAgentService.link().commands(), "reconnect");
    }

    private void missingKey() throws Exception {
        Thread.sleep(1000);
        StandaloneAgentService.sendManualHeartbeat();
        check(StandaloneAgentService.link().heartbeat(), "online");
        var messages = new StandaloneSMSStore(app);
        String previous = PrivateCloud.queueTarget(app);
        check(messages.cloudPending(previous).length()==0 && messages.cloudPending().length()==1,"legacy quarantine");
        messages.ingest(new JSONObject().put("delivery_id",UUID.randomUUID().toString())
                .put("sender","fixture").put("content","SYNTHETIC-BOUND-ROW"),true,
                System.currentTimeMillis(),previous);
        check(E2EKeyStore.remove(app, ID, ORIGIN), "removed fixture key");
        check(StandaloneAgentStore.currentE2EKey(app) == null, "no encryption key");
        messages.add(new JSONObject().put("delivery_id", UUID.randomUUID().toString())
                .put("sender", "fixture").put("content", "fixture"), true);
        Thread.sleep(5000);
        check(messages.cloudPending().length()==3 && PrivateCloud.queueTarget(app).isEmpty(),"deferred without key");
        E2EKeyStore.save(app, ID, ORIGIN, sample(7));
        check(messages.cloudPending(PrivateCloud.queueTarget(app)).length()==0,"do not redirect an old queue");
        E2EKeyStore.save(app, ID, ORIGIN, sample(1));
        for (int i = 0; i < 40 && messages.cloudPending(previous).length() > 0; i++) Thread.sleep(500);
        check(messages.cloudPending(previous).length()==0 && messages.cloudPending().length()==2,
                "only the original authenticated target recovers");
    }

    private void pair(StandaloneAgentStore store) throws Exception {
        // Simulate a new companion entirely in this disposable emulator after revocation.
        check(!VoWLANPairingStore.configured(app), "run revoke first");
        var code = new java.util.concurrent.CompletableFuture<String>();
        var saved = new java.util.concurrent.CompletableFuture<Boolean>();
        try (var server = new PairingServer(app, new PairingServer.Listener() {
            public void onStarted(String value, String address, long until) { code.complete(value); }
            public void onSaved(boolean local, boolean key, boolean ready) { saved.complete(!local && key); }
            public void onFailed(String ignored) { saved.complete(false); }
        })) {
            server.start();
            String pin = code.get(5, java.util.concurrent.TimeUnit.SECONDS);
            JSONObject info = exchange(null, 200);
            check(info.getInt("version") == 2, "Personal pairing v2");
            String session = info.getString("session_id");
            var client = PairingCrypto.generateKeyMaterial();
            byte[] shared = PairingCrypto.sharedSecret(client.privateRaw,
                    PairingCrypto.decodeBase64URL(info.getString("server_public_key")));
            Arrays.fill(client.privateRaw, (byte)0);
            byte[] payload = new JSONObject().put("device_id", ID).put("device_secret", "ar1."+PairingCrypto.base64URL(sample(11)))
                    .put("bundle_id", "test.invalid").put("environment", "sandbox").put("relay_url", ORIGIN)
                    .put("voip_ready", true).put("alert_ready", true)
                    .put("pairing_client_id", UUID.randomUUID().toString())
                    .put("vowlan_secret", PairingCrypto.base64URL(sample(6)))
                    .put("e2e_key", PairingCrypto.base64URL(sample(7))).toString().getBytes(StandardCharsets.UTF_8);
            var claim = new JSONObject().put("version", 2).put("session_id", session)
                    .put("client_public_key", PairingCrypto.base64URL(client.publicRaw));
            exchange(claim.put("sealed_registration", PairingCrypto.base64URL(
                    PairingCrypto.seal(payload, sample(0), session))), 0);
            check(!VoWLANPairingStore.configured(app), "bad claim has no effects");
            byte[] pub = PairingCrypto.decodeBase64URL(info.getString("server_public_key"));
            check(pin.length() == 26 && info.getString("server_proof").equals(
                    PairingCrypto.helloProof(pin, session, pub, info.getLong("expires_at"))), "server proof");
            byte[] key = PairingCrypto.pairingKey(shared, pin, session, pub, client.publicRaw, "claim");
            var wire = exchange(claim.put("sealed_registration", PairingCrypto.base64URL(
                    PairingCrypto.seal(payload, key, session))), 200);
            check(wire.length() == 1 && wire.has("sealed_receipt"), "private receipt");
            byte[] receipt = PairingCrypto.pairingKey(shared, pin, session, pub, client.publicRaw, "receipt");
            var reply = new JSONObject(new String(PairingCrypto.open(
                    PairingCrypto.decodeBase64URL(wire.getString("sealed_receipt")), receipt, session), StandardCharsets.UTF_8));
            check(saved.get(3, java.util.concurrent.TimeUnit.SECONDS), "pairing complete");
            check(reply.getString("registration_proof").equals(DirectGatewayRoutes.pairingAcknowledgement(
                    sample(6), session, claim.getString("client_public_key"), AndroidAgentIdentity.agentID(app), payload)),
                    "pairing proof");
            check(reply.getInt("voice_version") == 1 && !VoiceKeyStore.state(app).trusted(), "manual trust required");
            check(Arrays.equals(sample(7), StandaloneAgentStore.currentE2EKey(app)), "rotated encryption");
            check(VoWLANPairingStore.configured(app) && store.cloudEnabled(), "both transports paired");
            check(!store.registration().has("e2e_key") && !store.registration().has("vowlan_secret"), "local-only keys");
            try {
                VoiceKeyStore.trust(app, "not-the-fingerprint");
                throw new AssertionError("incorrect fingerprint accepted");
            } catch (java.security.GeneralSecurityException expected) {
                check(!VoiceKeyStore.state(app).trusted(), "incorrect fingerprint rejected");
            }
        }
    }

    private JSONObject exchange(JSONObject claim, int expected) throws Exception {
        try (Socket peer = new Socket("127.0.0.1", NetworkSettings.pairingPort(app))) {
            peer.setSoTimeout(8000);
            byte[] body = (claim == null ? "" : claim.toString()).getBytes(StandardCharsets.UTF_8);
            String request = (claim == null ? "GET /pair/v2/info" : "POST /pair/v2/claim")
                    + " HTTP/1.1\r\nHost: localhost\r\nContent-Length: " + body.length + "\r\n\r\n";
            peer.getOutputStream().write(request.getBytes(StandardCharsets.UTF_8));
            peer.getOutputStream().write(body);
            var input = new BufferedReader(new InputStreamReader(peer.getInputStream(), StandardCharsets.UTF_8));
            String status = input.readLine();
            if (expected == 0) { check(status == null, "silent rejection"); return null; }
            check(status.split(" ")[1].equals(Integer.toString(expected)), "pair response");
            while (!input.readLine().isEmpty()) { }
            return new JSONObject(input.readLine());
        }
    }

    private void revoke() throws Exception {
        VoiceKeyStore.forget(app);
        boolean denied = false;
        try { VoiceKeyStore.state(app); } catch (Exception expected) { denied = true; }
        check(denied, "removed voice key");
        check(Arrays.equals(sample(1), StandaloneAgentStore.currentE2EKey(app)), "independent SMS key");
        VoWLANPairingStore.clear(app);
        check(!VoWLANPairingStore.configured(app), "LAN revocation");
        // am instrument terminates the target immediately on finish, without a normal
        // Activity stop to drain queued SharedPreferences.apply writes.
        check(HostPreferences.open(app,"vowlan_pairing").edit().commit(), "drain fixture writes");
    }

    /** The UI fixture is never a production source or a launch flag. */
    private static class Sample {
        static void draw(Instrumentation test, Context app) throws Exception {
            var activity = test.startActivitySync(new Intent(app, MainActivity.class).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK));
            var data = HostStateTest.healthy();
            test.runOnMainSync(() -> {
                var ui = new HostView(activity, a -> {});
                ui.overview(data, () -> {}, () -> {});
                activity.setContentView(ui.scroll);
            });
            Thread.sleep(8000);
        }
    }
}

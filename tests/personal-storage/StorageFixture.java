package com.airsim.phonecontrol;

import android.app.Activity;
import android.os.Bundle;
import java.io.*;
import java.nio.file.Files;
import java.util.*;
import java.time.Instant;
import java.security.KeyStore;
import static java.nio.charset.StandardCharsets.UTF_8;

/** No privileges. Separate sandbox used only by the disposable emulator runner. */
public class StorageFixture extends Activity {
    public static class Peer extends StorageFixture {}
    private static final String MARK = "SYNTHETIC-STORAGE-DATA-947";
    private static final String ID = "00000000-0000-4000-8000-000000000007";
    private static void check(boolean ok) { if (!ok) throw new AssertionError(); }
    private static final String RELAY = "https://fixture.invalid";
    private static final byte[] KEY = new byte[32];
    static { Arrays.fill(KEY, (byte) 47); }
    private File ledger() { return new File(getNoBackupFilesDir(), "sms-out.json"); }

    private void seed() throws Exception {
        for (String name : List.of("control","vowlan_pairing","e2e_sms_keys","voice_v1","standalone_agent",
                "standalone_sms","local_phone_ui","local_sms_receipts","local_remote_sms_history","local_mms",
                "network_settings","default_call_account","pure_local_mode_v1","privilege_channel","sms_inbox_fallback")) {
            check(getSharedPreferences(name, MODE_PRIVATE).edit()
                .putString("draft:" + MARK, MARK + "\n汉字🔒&<>")
                .putString("records", "[{\"target\":\"" + MARK + "\",\"unknown\":42}]")
                .putLong("last_inbox_id", 1234567890123L).putInt("scanner_version", 3)
                .putBoolean("closed", true).commit());
        }
        E2EKeyStore.save(getSharedPreferences("e2e_sms_keys", MODE_PRIVATE), ID, RELAY, KEY);
        check(getSharedPreferences("standalone_agent", MODE_PRIVATE).edit()
                .putString("registration", new org.json.JSONObject().put("device_id", ID)
                        .put("device_secret", MARK).put("relay_url", RELAY).toString()).commit());
        long now = Instant.now().getEpochSecond();
        Files.write(ledger().toPath(), ("{\"clock\":" + now + ",\"entries\":{\"" + ID
            + "\":{\"time\":" + now + ",\"digest\":\"" + MARK + "\",\"code\":\"unknown\",\"segments\":0}}}").getBytes(UTF_8));
        Files.write(new File(getCacheDir(),"root-sms-" + ID + ".json").toPath(), MARK.getBytes(UTF_8));
        Files.write(new File(getFilesDir(),"airsim-debug.log").toPath(), MARK.getBytes(UTF_8));
        File mms = new File(getFilesDir(), "local-mms");
        check(mms.mkdir());
        Files.write(new File(mms, ID + ".pdu").toPath(), MARK.getBytes(UTF_8));
    }

    private void verify() throws Exception {
        HostPreferences.initialize(this);
        var registration = new org.json.JSONObject(HostPreferences.open(this,"standalone_agent")
                .getString("registration", ""));
        check(MARK.equals(registration.getString("device_secret")));
        var keys = HostPreferences.open(this, "e2e_sms_keys");
        if (!keys.getAll().isEmpty()) check(Arrays.equals(E2EKeyStore.forRegistration(this, registration), KEY));
        var prefs = HostPreferences.open(this,"standalone_sms");
        check(prefs.getString("draft:" + MARK, "").equals(MARK + "\n汉字🔒&<>"));
        check(prefs.getString("records","").equals("[{\"target\":\"" + MARK + "\",\"unknown\":42}]"));
        check(prefs.getBoolean("closed", false) && prefs.getInt("scanner_version",0)==3);
        check(prefs.getLong("last_inbox_id",0)==1234567890123L);
        var outcome = new SMSJournal(getNoBackupFilesDir(), dir -> {}).once(ID, MARK, Instant.now().getEpochSecond(),
                () -> { throw new AssertionError("second handoff"); });
        check(outcome.code().equals("unknown"));
        android.os.Bundle state = new android.os.Bundle(), saved = new android.os.Bundle();
        state.putString("body", MARK);
        HostScreen.save(state, saved, "sms-editor");
        check(!saved.containsKey("body") && HostScreen.restore(saved,"sms-editor").getString("body").equals(MARK));
        try { HostScreen.restore(saved,"call-screen"); throw new AssertionError(); }
        catch (IllegalStateException expected) {}
        BridgeLog.watchdog(MARK);
        BridgeLog.error(MARK, new RuntimeException(MARK));
        check(!BridgeLog.read().contains(MARK));
        check(Arrays.equals(HostMMS.read(new File(getFilesDir(), "local-mms/" + ID + ".pdu")), MARK.getBytes(UTF_8)));
    }
    private void run(String step) throws Exception {
        switch (step) {
            case "seed" -> seed();
            case "verify" -> verify();
            case "interrupt" -> {
                // Prevent the second store from publishing. First conversion must be resumable.
                File obstacle = new File(getNoBackupFilesDir(),"vowlan_pairing.local.sealed-new");
                check(obstacle.mkdir());
                try { HostPreferences.initialize(this); throw new AssertionError(); }
                catch (IllegalStateException expected) { check(obstacle.delete()); }
                check(new File(getDataDir(),"shared_prefs/vowlan_pairing.xml").isFile());
                check(new File(getNoBackupFilesDir(),"control.local").isFile());
            }
            case "legacy-damage" -> {
                var old = new File(getDataDir(), "shared_prefs/e2e_sms_keys.xml").toPath();
                byte[] before = Files.readAllBytes(old);
                byte[] broken = Arrays.copyOf(before, before.length / 2);
                Files.write(old, broken);
                try { HostPreferences.initialize(this); throw new AssertionError(); }
                catch (IllegalStateException expected) {
                    check(!HostPreferences.ready() && Arrays.equals(broken, Files.readAllBytes(old)));
                    check(new File(getDataDir(), "shared_prefs/standalone_agent.xml").isFile());
                }
                Files.write(old, before);
            }
            case "credentials" -> {
                verify();
                var keys = HostPreferences.open(this, "e2e_sms_keys");
                check(Arrays.equals(E2EKeyStore.key(keys, ID, RELAY), KEY));
                check(E2EKeyStore.key(keys, ID, "https://another.invalid") == null);
            }
            case "revoke" -> {
                HostPreferences.initialize(this);
                var prefs = HostPreferences.open(this, "e2e_sms_keys");
                check(prefs.edit().clear().commit());
                check(prefs.getAll().isEmpty());
            }
            case "revoked" -> { verify(); check(HostPreferences.open(this, "e2e_sms_keys").getAll().isEmpty()); }
            case "writer-one", "writer-two" -> {
                HostPreferences.initialize(this);
                var prefs = HostPreferences.open(this, "standalone_sms");
                for (int i = 0; i < 12; i++) check(prefs.edit().putInt(step + i, i).commit());
            }
            case "concurrent" -> {
                verify();
                var prefs = HostPreferences.open(this, "standalone_sms");
                for (int i = 0; i < 12; i++) {
                    check(prefs.getInt("writer-one" + i, -1) == i);
                    check(prefs.getInt("writer-two" + i, -1) == i);
                }
            }
            case "damage" -> {
                for (String file : List.of("standalone_agent.local", "e2e_sms_keys.local",
                        "standalone_sms.local", "sms-out.json")) {
                    var path = new File(getNoBackupFilesDir(), file).toPath();
                    byte[] before = Files.readAllBytes(path);
                    byte[] damaged = before.clone();
                    damaged[damaged.length - 1] ^= 1;
                    Files.write(path, damaged);
                    try { HostPreferences.initialize(this); throw new AssertionError(); }
                    catch (IllegalStateException expected) {
                        check(!HostPreferences.ready() && Arrays.equals(damaged, Files.readAllBytes(path)));
                    }
                    Files.write(path, before);
                }
                verify();
            }
            case "downgrade" -> {
                check(getSharedPreferences("standalone_sms", MODE_PRIVATE).edit().putString("records", "[]").commit());
                try { HostPreferences.initialize(this); throw new AssertionError(); }
                catch (IllegalStateException expected) { check(!HostPreferences.ready()); }
                check(deleteSharedPreferences("standalone_sms"));
            }
            case "keyloss" -> {
                KeyStore store = KeyStore.getInstance("AndroidKeyStore");
                store.load(null);
                store.deleteEntry("airsim.personal.storage.1");
                try { verify(); throw new AssertionError(); }
                catch (IllegalStateException expected) { check(!store.containsAlias("airsim.personal.storage.1")); }
            }
            default -> throw new AssertionError();
        }
    }

    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        String step = getIntent().getStringExtra("step");
        try { run(step); android.util.Log.i("StorageFixture", step + " passed"); }
        catch (Throwable e) { android.util.Log.e("StorageFixture", step + " failed " + e.getClass().getSimpleName()
                + " at " + e.getStackTrace()[0].getLineNumber()); }
        finish();
    }
}

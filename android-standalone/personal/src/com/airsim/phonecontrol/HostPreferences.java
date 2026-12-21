package com.airsim.phonecontrol;

import android.content.Context;
import android.content.SharedPreferences;
import android.os.*;
import android.security.keystore.*;
import android.system.*;
import android.util.Xml;
import org.xmlpull.v1.XmlPullParser;
import java.io.*;
import java.nio.file.Files;
import java.security.KeyStore;
import java.util.*;
import javax.crypto.*;
import static java.nio.charset.StandardCharsets.UTF_8;

/** Personal only. Entire preference namespaces are sealed, including dynamic keys such as draft:<peer>. */
final class HostPreferences implements SharedPreferences {
    static final boolean PRIVATE = true;
    private static final List<String> STORES = List.of("control", "vowlan_pairing", "e2e_sms_keys",
            "voice_v1", "standalone_agent", "standalone_sms", "sms_inbox_fallback", "default_call_account",
            "local_phone_ui", "local_sms_receipts", "local_remote_sms_history", "local_mms",
            "pure_local_mode_v1", "network_settings", "privilege_channel");
    private static final Map<String, HostPreferences> stores = new HashMap<>();
    private static PrivateVault vault;
    private final File file;
    private final Set<OnSharedPreferenceChangeListener> listeners = Collections.newSetFromMap(new WeakHashMap<>());
    // Compare read-modify-write fields against the last authenticated value.
    // Never retain plaintext snapshots on executor threads.
    private final ThreadLocal<Map<String, byte[]>> observed = ThreadLocal.withInitial(HashMap::new);
    private static final Set<String> GUARDED = Set.of("registration", "records", "revision",
            "notification_receipts_v1", "recent_delivery_ids", "records_v2", "secret_v1", "outgoing",
            "dials", "clock", "controls", "dtmfSession", "dtmfSequence", "wrapped", "transaction", "last_inbox_id");
    private byte[] lastPairings;
    private Map<String, Object> pairingCache;
    private long expiration;

    private HostPreferences(File directory, String name) { file = new File(directory, name + ".local"); }

    static synchronized void initialize(Context context) {
        if (vault != null) return;
        if (!context.getSystemService(UserManager.class).isUserUnlocked())
            throw new IllegalStateException("Unlock required");
        File dir = context.getNoBackupFilesDir();
        PrivateVault next = new PrivateVault(dir, context.getPackageName() + "/" + AndroidAgentIdentity.agentID(context),
                new PrivateVault.Platform() {
                    public SecretKey key(int version, boolean create) throws Exception {
                        String alias = "airsim.personal.storage." + version;
                        KeyStore store = KeyStore.getInstance("AndroidKeyStore");
                        store.load(null);
                        if (store.containsAlias(alias)) return (SecretKey) Objects.requireNonNull(store.getKey(alias, null));
                        if (!create) return null;
                        KeyGenerator generator = KeyGenerator.getInstance("AES", "AndroidKeyStore");
                        generator.init(new KeyGenParameterSpec.Builder(alias,
                                KeyProperties.PURPOSE_ENCRYPT | KeyProperties.PURPOSE_DECRYPT)
                                .setKeySize(256).setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                                .setRandomizedEncryptionRequired(true).build());
                        return generator.generateKey();
                    }
                    public void sync(File directory) throws Exception {
                        var fd = Os.open(directory.getPath(), OsConstants.O_RDONLY, 0);
                        try { Os.fsync(fd); } finally { Os.close(fd); }
                    }
                });
        for (String name : STORES) stores.put(name, new HostPreferences(dir, name));
        File xml = new File(context.getDataDir(), "shared_prefs");
        next.locked(() -> {
            next.bootstrap(() -> {
                for (String name : STORES) {
                    File old = new File(xml, name + ".xml");
                    File backup = new File(xml, name + ".xml.bak");
                    File target = stores.get(name).file;
                    // SharedPreferences restores .bak in preference to an unfinished write.
                    File source = Files.notExists(backup.toPath()) ? old : backup;
                    boolean present = !Files.notExists(source.toPath());
                    Map<String, Object> original = present ? legacy(source) : Map.of();
                    if (Files.notExists(target.toPath())) next.replace(target, encode(original));
                    Map<String, Object> saved = decode(next.read(target));
                    if (present && !saved.equals(original)) throw new IOException();
                    Files.deleteIfExists(old.toPath());
                    Files.deleteIfExists(backup.toPath());
                }
                File journal = new File(dir, "sms-out.json");
                if (Files.notExists(journal.toPath())) {
                    next.replace(journal, "{\"clock\":0,\"entries\":{}}".getBytes(UTF_8));
                } else {
                    migrateBlob(next, journal);
                }
                Files.deleteIfExists(new File(dir, "sms-out.tmp").toPath());
                File mms = new File(context.getFilesDir(), "local-mms");
                if (!Files.notExists(mms.toPath())) {
                    for (File blob : Objects.requireNonNull(mms.listFiles())) {
                        if (blob.getName().matches("[a-f0-9-]{36}\\.(pdu|bin)")) migrateBlob(next, blob);
                    }
                }
                discardDiagnostics(context);
                return null;
            }, () -> {
                for (String name : STORES) {
                    if (!Files.notExists(new File(xml, name + ".xml").toPath())
                            || !Files.notExists(new File(xml, name + ".xml.bak").toPath())) {
                        // A downgrade/restore wrote a divergent state. Never merge or replay it.
                        throw new IOException();
                    }
                    decode(next.read(stores.get(name).file));
                }
                next.read(new File(dir, "sms-out.json"));
                return null;
            });
            return null;
        });
        vault = next;
    }

    private static void discardDiagnostics(Context c) throws IOException {
        for (String name : List.of("airsim-debug.log", "airsim-debug.previous.log", "airsim-last-crash.txt",
                "airsim-last-crash.tmp", "call-flow-history.bin", "call-diagnostic-flow.txt")) {
            for (String suffix : List.of("", ".new", ".bak")) {
                Files.deleteIfExists(new File(c.getFilesDir(), name + suffix).toPath());
            }
        }
        for (File stale : Objects.requireNonNull(c.getCacheDir().listFiles())) {
            if (stale.getName().matches("root-sms-[0-9a-f-]{36}\\.json")) Files.deleteIfExists(stale.toPath());
        }
        for (File stale : Objects.requireNonNull(c.getNoBackupFilesDir().listFiles())) {
            if (stale.getName().matches("root-bridge-[0-9a-f-]{36}\\.token")) Files.deleteIfExists(stale.toPath());
        }
    }

    private static void migrateBlob(PrivateVault next, File blob) throws Exception {
        byte[] bytes = Files.readAllBytes(blob.toPath());
        if (PrivateVault.sealed(bytes)) next.read(blob);
        else next.replace(blob, bytes);
    }

    static synchronized boolean ready() { return vault != null; }

    static synchronized PrivateVault vault() { return Objects.requireNonNull(vault); }

    static synchronized SharedPreferences open(Context context, String name) {
        if (!ready()) throw new IllegalStateException("Storage unavailable");
        return Objects.requireNonNull(stores.get(name));
    }

    // Do not use getAll() on old XML. Framework parse failures can appear as an empty map.
    private static Map<String, Object> legacy(File file) throws Exception {
        Map<String, Object> result = new HashMap<>();
        try (FileInputStream stream = new FileInputStream(file)) {
            XmlPullParser xml = Xml.newPullParser();
            xml.setInput(stream, "UTF-8");
            if (xml.nextTag() != XmlPullParser.START_TAG || !"map".equals(xml.getName())) throw new IOException();
            while (xml.nextTag() == XmlPullParser.START_TAG) {
                String key = Objects.requireNonNull(xml.getAttributeValue(null, "name"));
                String value = xml.getAttributeValue(null, "value");
                String tag = xml.getName();
                Object item = switch (tag) {
                    case "string" -> xml.nextText();
                    case "int" -> Integer.valueOf(value);
                    case "long" -> Long.valueOf(value);
                    case "float" -> Float.valueOf(value);
                    case "boolean" -> {
                        if (!"true".equals(value) && !"false".equals(value)) throw new IOException();
                        yield Boolean.valueOf(value);
                    }
                    default -> throw new IOException();
                };
                if (!tag.equals("string") && xml.nextTag() != XmlPullParser.END_TAG) throw new IOException();
                if (result.put(key, item) != null) throw new IOException();
            }
            while (xml.next() != XmlPullParser.END_DOCUMENT) {
                if (xml.getEventType() != XmlPullParser.TEXT || !xml.isWhitespace()) throw new IOException();
            }
        }
        return result;
    }

    private static void string(DataOutputStream out, String s) throws IOException {
        out.writeInt(s.length());
        out.writeChars(s);
    }
    private static String string(DataInputStream in) throws IOException {
        int length = in.readInt();
        if (length < 0 || length > in.available() / 2) throw new IOException();
        char[] chars = new char[length];
        for (int i = 0; i < length; i++) chars[i] = in.readChar();
        return new String(chars);
    }
    static byte[] encode(Map<String, Object> map) throws IOException {
        ByteArrayOutputStream buffer = new ByteArrayOutputStream();
        DataOutputStream out = new DataOutputStream(buffer);
        for (var entry : map.entrySet()) {
            string(out, entry.getKey());
            Object value = entry.getValue();
            if (value instanceof String s) { out.writeByte(1); string(out, s); }
            else if (value instanceof Integer n) { out.writeByte(2); out.writeInt(n); }
            else if (value instanceof Long n) { out.writeByte(3); out.writeLong(n); }
            else if (value instanceof Float n) { out.writeByte(4); out.writeFloat(n); }
            else if (value instanceof Boolean b) { out.writeByte(5); out.writeBoolean(b); }
            else throw new IOException();
        }
        return buffer.toByteArray();
    }
    static Map<String, Object> decode(byte[] bytes) throws IOException {
        Map<String, Object> values = new HashMap<>();
        DataInputStream in = new DataInputStream(new ByteArrayInputStream(bytes));
        while (in.available() > 0) {
            String name = string(in);
            Object value = switch (in.readByte()) {
                case 1 -> string(in);
                case 2 -> in.readInt();
                case 3 -> in.readLong();
                case 4 -> in.readFloat();
                case 5 -> in.readBoolean();
                default -> throw new IOException();
            };
            if (values.put(name, value) != null) throw new IOException();
        }
        return values;
    }

    public Map<String, ?> getAll() {
        Map<String, Object> values = vault.locked(() -> {
            if (!file.getName().equals("vowlan_pairing.local")) return decode(vault.read(file));
            // The PCM loop checks revocation on every frame. A cache hit still
            // requires byte-for-byte identity with the last authenticated file.
            byte[] disk = Files.readAllBytes(file.toPath());
            long now = SystemClock.elapsedRealtime();
            if (now < expiration && Arrays.equals(lastPairings, disk)) return pairingCache;
            pairingCache = decode(vault.open(disk, file));
            lastPairings = disk;
            expiration = now + 500;
            return pairingCache;
        });
        return Collections.unmodifiableMap(values);
    }
    private static byte[] digest(Object value) {
        if (value == null) return new byte[0];
        try {
            return java.security.MessageDigest.getInstance("SHA-256")
                    .digest(value.toString().getBytes(UTF_8));
        } catch (java.security.NoSuchAlgorithmException e) { throw new IllegalStateException(); }
    }
    private Object get(String key, Object fallback) {
        Object value = getAll().get(key);
        if (GUARDED.contains(key)) observed.get().put(key, digest(value));
        return value == null ? fallback : value;
    }
    public boolean contains(String key) { return getAll().containsKey(key); }
    public String getString(String key, String fallback) { return (String) get(key, fallback); }
    public int getInt(String key, int fallback) { return (int) get(key, fallback); }
    public float getFloat(String key, float fallback) { return (float) get(key, fallback); }
    public long getLong(String key, long fallback) { return (long) get(key, fallback); }
    public boolean getBoolean(String key, boolean fallback) { return (boolean) get(key, fallback); }
    public Set<String> getStringSet(String key, Set<String> fallback) { throw new UnsupportedOperationException(); }
    public synchronized void registerOnSharedPreferenceChangeListener(OnSharedPreferenceChangeListener l) { listeners.add(l); }
    public synchronized void unregisterOnSharedPreferenceChangeListener(OnSharedPreferenceChangeListener l) { listeners.remove(l); }

    public Editor edit() {
        return new Editor() {
            final Map<String, Object> patch = new HashMap<>();
            boolean clear;
            public Editor putString(String key, String value) { patch.put(key, value); return this; }
            public Editor putInt(String key, int value) { patch.put(key, value); return this; }
            public Editor putFloat(String key, float value) { patch.put(key, value); return this; }
            public Editor putLong(String key, long value) { patch.put(key, value); return this; }
            public Editor putBoolean(String key, boolean value) { patch.put(key, value); return this; }
            public Editor putStringSet(String key, Set<String> value) { throw new UnsupportedOperationException(); }
            public Editor remove(String key) { patch.put(key, null); return this; }
            public Editor clear() { clear = true; return this; }
            public void apply() { commit(); }
            public boolean commit() {
                // Commit before publishing to readers or notifying command listeners.
                Map<String, byte[]> before = observed.get();
                observed.remove();
                Set<String> changed = vault.locked(() -> {
                    Map<String, Object> values = decode(vault.read(file));
                    Set<String> changes = new HashSet<>();
                    if (clear) { changes.addAll(values.keySet()); values.clear(); }
                    for (var entry : patch.entrySet()) {
                        String name = entry.getKey();
                        Object old = values.get(name);
                        if (Objects.equals(old, entry.getValue())) continue;
                        if (!clear && before.containsKey(name)
                                && !Arrays.equals(digest(old), before.get(name))) throw new IOException();
                        changes.add(name);
                        if (entry.getValue() == null) values.remove(name);
                        else values.put(name, entry.getValue());
                    }
                    if (!changes.isEmpty()) {
                        vault.replace(file, encode(values));
                        lastPairings = null;
                        pairingCache = null;
                    }
                    return changes;
                });
                synchronized (HostPreferences.this) {
                    if (!listeners.isEmpty()) {
                        var copy = new ArrayList<>(listeners);
                        new Handler(Looper.getMainLooper()).post(() -> {
                            for (String key : changed) for (var listener : copy)
                                listener.onSharedPreferenceChanged(HostPreferences.this, key);
                        });
                    }
                }
                return true;
            }
        };
    }
}

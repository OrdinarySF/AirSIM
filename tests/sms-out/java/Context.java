package android.content;
import android.telephony.*;
public class Context {
    private final java.io.File dir;
    public BroadcastReceiver receiver;
    public Context(java.io.File dir) { this.dir = dir; }
    public Context getApplicationContext() { return this; }
    public java.io.File getNoBackupFilesDir() { return dir; }
    public String getPackageName() { return "test"; }
    public int checkSelfPermission(String permission) { return "permission".equals(SmsManager.mode) ? -1 : 0; }
    public android.content.pm.PackageManager getPackageManager() { return new android.content.pm.PackageManager(); }
    public Object getSystemService(Class<?> type) {
        if (type == SmsManager.class) return new SmsManager(-1);
        if (type == SubscriptionManager.class) return new SubscriptionManager();
        throw new AssertionError();
    }
    public Intent registerReceiver(BroadcastReceiver r, IntentFilter filter, int flags) { receiver = r; return null; }
    public void unregisterReceiver(BroadcastReceiver r) { receiver = null; }
}

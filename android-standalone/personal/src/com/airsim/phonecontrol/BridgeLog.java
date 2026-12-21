package com.airsim.phonecontrol;

import android.content.Context;

/** No arbitrary text, exceptions, logcat, crash files or exported bridge dumps in Personal. */
public final class BridgeLog {
    private static final java.util.concurrent.atomic.AtomicInteger failures = new java.util.concurrent.atomic.AtomicInteger();
    public static void initialize(Context context) {}
    public static boolean isDebugEnabled() { return false; }
    public static void setDebugEnabled(Context context, boolean enabled) {}
    public static void debug(String message) {}
    public static void watchdog(String message) {}
    public static void info(String message) {}
    public static void error(String message, Throwable error) { failures.incrementAndGet(); }
    public static String read() { return "bridge_errors=" + failures.get(); }
    public static void clear() { failures.set(0); }
}

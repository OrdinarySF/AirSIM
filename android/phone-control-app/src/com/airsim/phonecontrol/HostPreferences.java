package com.airsim.phonecontrol;

import android.content.Context;
import android.content.SharedPreferences;

/** The Personal source set supplies an encrypted implementation. */
final class HostPreferences {
    static final boolean PRIVATE = false;

    static SharedPreferences open(Context context, String name) {
        return context.getSharedPreferences(name, Context.MODE_PRIVATE);
    }

    static void initialize(Context context) {}
    static boolean ready() { return true; }
}

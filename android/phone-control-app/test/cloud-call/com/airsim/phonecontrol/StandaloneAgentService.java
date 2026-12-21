package com.airsim.phonecontrol;

import android.content.Context;

/** The JVM call manager has neither an Android foreground service nor network egress. */
final class StandaloneAgentService {
    static void start(Context context) {}
    static void enqueueCallEvent(Context context,String json) {}
    static void clearPrivateEvents() {}
}

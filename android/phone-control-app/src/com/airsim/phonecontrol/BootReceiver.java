package com.airsim.phonecontrol;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;

public final class BootReceiver extends BroadcastReceiver {
    @Override public void onReceive(Context context, Intent intent) {
        if (!HostPreferences.ready()) return;
        BridgeLog.initialize(context);
        String action = intent == null ? "" : intent.getAction();
        boolean configured = AppConfig.configured(context);
        BridgeLog.info("boot_receiver action=" + action + " configured=" + configured);
        if (configured) HostProfile.start(context);
        HostProfile.startNearby(context);
    }
}

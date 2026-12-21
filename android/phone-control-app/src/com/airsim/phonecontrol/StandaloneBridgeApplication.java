package com.airsim.phonecontrol;

import android.app.Application;

/** Application entry point for the AVF-free APK variant. */
public final class StandaloneBridgeApplication extends Application {
    @Override public void onCreate() {
        super.onCreate();
        startWithStorage();
    }

    public synchronized void startWithStorage() {
        try { HostPreferences.initialize(this); }
        catch (IllegalStateException unavailable) {
            if (!HostPreferences.PRIVATE) throw unavailable;
            // Keep the system SMS_DELIVER entry point usable. Never start
            // the Relay/LAN services with default or partially migrated state.
            return;
        }
        SMSCommandExecutor.setSuccessObserver((command,sub,date)->LocalSMSProvider.agentSent(this,command,sub,date));
        BridgeLog.initialize(this);
        // Restore the persisted policy before any service can attempt Relay I/O.
        AndroidPureLocalModeStore.initializeEgress(this);
        if (!HostPreferences.PRIVATE) CrashReporter.install(this);
        BridgeLog.info("standalone_application_started sdk=" + android.os.Build.VERSION.SDK_INT);
        NetworkSettings.apply(this);
        ShizukuBridgeManager.initialize(this);
        RootSmsSender.install(this);
        StandaloneAgentService.start(this);
        HostProfile.startNearby(this);
    }
}

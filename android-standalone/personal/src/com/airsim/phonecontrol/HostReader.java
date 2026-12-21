package com.airsim.phonecontrol;

import android.Manifest.permission;
import android.app.NotificationManager;
import android.app.role.RoleManager;
import android.content.Context;
import android.content.pm.PackageManager;
import android.net.ConnectivityManager;
import android.net.NetworkCapabilities;
import android.os.Build;
import android.os.SystemClock;
import android.telephony.ServiceState;
import android.telephony.SmsManager;
import android.telephony.TelephonyManager;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Comparator;
import java.util.Collections;

import static com.airsim.phonecontrol.HostState.*;

/** All Binder and keystore reads happen off the main thread. No numbers or tokens enter the view. */
final class HostReader {
    private final Context context;

    HostReader(Context context) { this.context = context.getApplicationContext(); }

    HostState read() throws Exception {
        var store = new StandaloneAgentStore(context);
        var registration = store.registration();
        boolean cloud = registration != null && store.configured() && store.cloudEnabled();
        boolean paired = VoWLANPairingStore.configured(context);
        var last = VoWLANControlGateway.lastActivity();
        boolean recent = last != null && recent(SystemClock.elapsedRealtime(), last.elapsed())
                && VoWLANPairingStore.isPaired(context, last.client());
        var network = context.getSystemService(ConnectivityManager.class);
        var caps = network.getNetworkCapabilities(network.getActiveNetwork());
        var live = StandaloneAgentService.link();
        Link link = new Link(paired || store.configured(), cloud,
                caps != null && caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET),
                live.running(), live.heartbeat(), live.commands(),
                paired && VoWLANGatewayService.listening(), recent, live.smsPush());

        var bridge = ShizukuBridgeManager.get(context);
        bridge.refreshBridgeStatus();
        var role = context.getSystemService(RoleManager.class);
        var notices = context.getSystemService(NotificationManager.class);
        var calls = notices.getNotificationChannel(BridgeNotification.CALL_CHANNEL);
        var snapshot = DefaultCallAccount.snapshot(context);
        boolean canRead = granted(permission.READ_PHONE_STATE)
                && (snapshot.error().isEmpty() || granted(permission.READ_PHONE_NUMBERS));
        Access access = new Access(canRead,
                role != null && role.isRoleHeld(RoleManager.ROLE_DIALER), granted(permission.CALL_PHONE),
                granted(permission.RECEIVE_SMS), granted(permission.SEND_SMS), SMSCommandExecutor.supportsSystemSMS(context),
                granted(permission.READ_SMS), DefaultSMSRole.held(context),
                notices.areNotificationsEnabled() && (calls == null || calls.getImportance() != NotificationManager.IMPORTANCE_NONE),
                Build.VERSION.SDK_INT < 34 || notices.canUseFullScreenIntent(),
                bridge.privilegeConnected() && bridge.bridgeRunning());

        Voice voice = Voice.ABSENT;
        if (cloud) {
            try { voice = VoiceKeyStore.state(context).trusted() ? Voice.TRUSTED : Voice.PENDING; }
            catch (Exception unavailable) { /* Locked, missing or invalid. Never assume trust. */ }
        }
        byte[] sms = cloud ? StandaloneAgentStore.currentE2EKey(context) : null;
        Security security = new Security(cloud && (registration.optBoolean("voip_ready") || !registration.optString("voip_token").isBlank()),
                cloud && (registration.optBoolean("alert_ready") || !registration.optString("alert_token").isBlank()), sms != null, voice);
        if (sms != null) Arrays.fill(sms, (byte) 0);

        String selected = DefaultCallAccount.selectedKey(context);
        String label = selected.isEmpty() ? "跟随系统" : "所选卡不可用";
        var accounts = new ArrayList<>(snapshot.accounts());
        accounts.sort(Comparator.comparingInt(DefaultCallAccount.Account::slotIndex));
        var lines = new ArrayList<Line>();
        boolean found = selected.isEmpty();
        for (var account : accounts) {
            String name = name(account);
            boolean chosen = selected.equals(account.key());
            if (chosen) {
                label = name;
                found = true;
            }
            Service service = Service.UNKNOWN;
            int bars = -1;
            boolean smsDefault = false;
            if (account.subscriptionId() >= 0) {
                try {
                    var phone = context.getSystemService(TelephonyManager.class)
                            .createForSubscriptionId(account.subscriptionId());
                    ServiceState state = phone.getServiceState();
                    if (state != null) service = state.getState() == ServiceState.STATE_IN_SERVICE
                            ? Service.REGISTERED : Service.OUT;
                    var signal = phone.getSignalStrength();
                    if (signal != null) bars = signal.getLevel();
                    smsDefault = account.subscriptionId() == SmsManager.getDefaultSmsSubscriptionId();
                } catch (RuntimeException unavailable) { /* No default-subscription fallback. */ }
            }
            lines.add(new Line(name, account.carrierName(), service, bars,
                    selected.isEmpty() ? account.defaultVoice() : chosen, smsDefault));
        }
        return new HostState(link, access, security, Collections.unmodifiableList(lines),
                snapshot.error().isEmpty(), !found && snapshot.error().isEmpty(), label,
                bridge.privilegeConnected() ? bridge.activePrivilegeLabel() : "未连接");
    }

    static String name(DefaultCallAccount.Account account) {
        return (account.embedded() ? "eSIM" : "SIM")
                + (account.slotIndex() < 0 ? " · 卡槽未知" : " " + (account.slotIndex() + 1));
    }

    private boolean granted(String permission) {
        return context.checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED;
    }
}

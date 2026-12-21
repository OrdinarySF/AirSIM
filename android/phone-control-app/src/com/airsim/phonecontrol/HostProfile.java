package com.airsim.phonecontrol;

import android.content.Context;
import com.airsim.phonecontrol.voble.VoBLEGatewayService;
import org.json.JSONObject;

/** Build-time integration points. The Personal source set has no auxiliary transports. */
final class HostProfile {
    static final boolean PERSONAL = false;

    static void smsRoster(Context context, JSONObject registration, JSONObject heartbeat) throws Exception {
        // Not supported by this build.
    }
    static JSONObject sealedSMS(Context context, JSONObject command, java.util.function.BooleanSupplier current) throws Exception {
        throw new UnsupportedOperationException();
    }
    static AgentCommandDispatcher.Result localSMS(Context context, JSONObject input) {
        throw new UnsupportedOperationException();
    }

    static void addContacts(android.app.Activity activity, android.widget.LinearLayout tools) {
        var button = LocalPhoneUI.button(activity, "联系人", false);
        button.setOnClickListener(v -> activity.startActivityForResult(
                new android.content.Intent(activity, LocalContactsActivity.class).putExtra("pick", true), 178));
        tools.addView(button, new android.widget.LinearLayout.LayoutParams(0, -2, 1));
    }
    static void start(Context context) { AgentWatchdogService.start(context); }
    static void startNearby(Context context) { VoBLEGatewayService.start(context); }
    static void call(Context context, String id, String direction, String state, String number) {
        VoBLEGatewayService.publishCallState(context, id, direction, state, number);
    }
    static void registration(Context context, JSONObject registration) throws Exception {
        ForwardingConfigStore.saveFromRegistration(context, registration);
    }
    static void forward(Context context, JSONObject event) {
        NotificationForwarder.handle(context, event);
    }
    static void sms(Context context, JSONObject message) {
        VoBLEGatewayService.publishSMS(context, message);
    }
}

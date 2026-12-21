package com.airsim.phonecontrol;

import android.content.Context;
import org.json.JSONObject;

/** Only the embedded agent and authenticated LAN gateway run on the host. */
final class HostProfile {
    static final boolean PERSONAL = true;

    static void smsRoster(Context context, JSONObject registration, JSONObject heartbeat) throws Exception {
        HostSMS.heartbeat(context, registration, heartbeat);
    }
    static JSONObject sealedSMS(Context context, JSONObject command, java.util.function.BooleanSupplier current) throws Exception {
        return HostSMS.cloud(context, command, current);
    }
    static AgentCommandDispatcher.Result localSMS(Context context, JSONObject input) {
        return HostSMS.local(context, input);
    }

    static void addContacts(android.app.Activity activity, android.widget.LinearLayout tools) {}
    static void start(Context context) { StandaloneAgentService.start(context); }
    static void startNearby(Context context) {}
    static void call(Context context, String id, String direction, String state, String number) {}
    static void registration(Context context, JSONObject registration) {}
    static void forward(Context context, JSONObject event) {}
    static void sms(Context context, JSONObject message) {}
}

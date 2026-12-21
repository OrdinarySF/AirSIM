package com.airsim.phonecontrol;

final class HostProfile {
    static void start(android.content.Context context) { AgentWatchdogService.start(context); }
    static void call(android.content.Context context, String id, String direction, String state, String number) {
        com.airsim.phonecontrol.voble.VoBLEGatewayService.publishCallState(context, id, direction, state, number);
    }
}

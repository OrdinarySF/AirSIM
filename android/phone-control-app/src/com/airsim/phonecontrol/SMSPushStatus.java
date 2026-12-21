package com.airsim.phonecontrol;

/** The only SMS delivery information exposed to the host view. */
enum SMSPushStatus {
    UNKNOWN, PUSH_FAILED, RETRYING, REJECTED, ACCEPTED, RECOVERED, DUPLICATE
}

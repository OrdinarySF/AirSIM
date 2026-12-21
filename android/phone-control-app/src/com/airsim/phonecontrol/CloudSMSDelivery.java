package com.airsim.phonecontrol;

import java.io.IOException;
import java.util.HashMap;
import java.util.Map;
import java.util.Set;
import org.json.JSONObject;

import static com.airsim.phonecontrol.SMSPushStatus.*;

/** Personal SMS receipts for one connection. Only the SMS worker touches the pending IDs. */
final class CloudSMSDelivery {
    interface Request { StandaloneRelayClient.Response post(String id) throws Exception; }

    private final long epoch;
    private final RelayEgressGate.Generation generation;
    private final Map<String, SMSPushStatus> failures = new HashMap<>();
    private volatile SMSPushStatus state = UNKNOWN;
    private String receipt = "";

    CloudSMSDelivery(long epoch, RelayEgressGate.Generation generation) {
        this.epoch = epoch;
        this.generation = generation;
    }

    boolean current(long epoch) { return this.epoch == epoch && generation.isCurrent(); }
    SMSPushStatus status(long epoch) { return current(epoch) ? state : UNKNOWN; }
    String receipt() { return receipt; }

    private static boolean pushFailed(Exception error) {
        if (!(error instanceof RelayHTTPException http) || http.statusCode() != 502) return false;
        try {
            return "APNs delivery failed".equals(new JSONObject(http.detailBody()).opt("error"));
        } catch (Exception invalidBody) {
            return false;
        }
    }

    private void publish(SMSPushStatus result) {
        // New messages go first. Their success must not hide an older failed upload.
        state = failures.isEmpty() ? result : failures.containsValue(PUSH_FAILED) ? PUSH_FAILED : RETRYING;
    }

    CloudSMSUploader.Sender observe(Set<String> pending, Request request) {
        // Eviction or a cleared backlog is not a successful retry.
        if (failures.keySet().retainAll(pending)) publish(UNKNOWN);
        return id -> {
            receipt = "";
            try {
                var response = request.post(id);
                var body = response.json();
                boolean pushed = Boolean.TRUE.equals(body.opt("pushed"));
                boolean duplicate = Boolean.TRUE.equals(body.opt("duplicate"));
                if (response.status() != 202 || pushed == duplicate)
                    throw new IOException("unconfirmed_sms_receipt");
                receipt = duplicate ? "duplicate" : "pushed";
                boolean retried = failures.remove(id) != null;
                publish(duplicate ? DUPLICATE : retried ? RECOVERED : ACCEPTED);
            } catch (Exception error) {
                if (CloudSMSUploader.rejected(error, true)) {
                    failures.remove(id);
                    publish(REJECTED);
                } else {
                    failures.put(id, pushFailed(error) ? PUSH_FAILED : RETRYING);
                    publish(RETRYING);
                }
                throw error; // The existing uploader owns backoff, cancellation and settlement.
            }
        };
    }
}
